// Outputs CVPixelBuffer (420v) → VideoEncoder zero-copy.

import Foundation
import os
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import CoreGraphics

final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {

    // Each capture attempt owns its stream. No callback is replaced after
    // startup, and a late stop can only detach that attempt's stream.
    // SCStream has no Sendable conformance. Only inspect identity or move
    // ownership under the lock. Start and stop remain outside the lock.
    private let current = OSAllocatedUnfairLock(uncheckedState: SCStream?.none)
    var isRunning: Bool { current.withLockUnchecked { $0 != nil } }
    private let outputQueue = DispatchQueue(label: "omnidisplay.capture.out")
    private let onFrame: @Sendable (CVPixelBuffer, CMTime) -> Void
    private let onFailure: @Sendable (CaptureEngine) -> Void

    init(onFrame: @escaping @Sendable (CVPixelBuffer, CMTime) -> Void,
         onFailure: @escaping @Sendable (CaptureEngine) -> Void) {
        self.onFrame = onFrame
        self.onFailure = onFailure
    }

    func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, sourceRect: CGRect? = nil) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(domain: "CaptureEngine", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "display \(displayID) not visible to ScreenCaptureKit (TCC?)"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        // Center-crop (aspect adaptation): sourceRect is display-local logical coordinates,
        // the VD is 1x (points = pixels); a centered rect naturally avoids y-axis direction ambiguity.
        if let r = sourceRect {
            cfg.sourceRect = r
            // Output size = crop size; aspects already match, no preservesAspectRatio needed (and it requires macOS 14).
        }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.queueDepth = 3
        cfg.showsCursor = true
        cfg.pixelFormat = OSType(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) // 420v, passed through to the encoder

        try Task.checkCancellation()
        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
        current.withLockUnchecked { $0 = stream }
        do {
            try await stream.startCapture()
            try Task.checkCancellation()
            guard current.withLockUnchecked({ $0 === stream }) else { throw CancellationError() }
        } catch {
            current.withLockUnchecked { if $0 === stream { $0 = nil } }
            try? await stream.stopCapture()
            throw error
        }
    }

    /// Detach synchronously. A delayed stop must never take the next stream.
    func detach() -> SCStream? {
        current.withLockUnchecked { stream in
            defer { stream = nil }
            return stream
        }
    }

    // SCStreamOutput
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard current.withLockUnchecked({ $0 === stream }) else { return }
        guard type == .screen, sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            if type == .screen {
                Metrics.shared.bump("cap_invalid")
            }
            return
        }
        Metrics.shared.bump("cap_frame")
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onFrame(pixelBuffer, pts)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard current.withLockUnchecked({ $0 === stream }) else { return }
        onFailure(self)
        AgentLog.shared.error("cap", "stream STOPPED: \(error)")
    }
}
