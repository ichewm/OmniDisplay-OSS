// Outputs AVCC bytes + keyframe flag + SPS/PPS (onConfig fires on keyframes).
// Each submission carries its sequence number, even if VideoToolbox drops a frame.

import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

final class VideoEncoder {

    struct EncodedFrame {
        let seq: UInt32
        let keyframe: Bool
        let data: Data        // AVCC (4B length-prefixed NAL sequence)
        let pts: CMTime
    }

    var onFrame: ((EncodedFrame) -> Void)?
    var onConfig: ((_ sps: [Data], _ pps: [Data]) -> Void)?

    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var drainAfterSubmit = false
    private var seq: UInt32 = 0
    private var forceKeyNext = false
    /// Last frame (SCK delivers no new frames on a static screen; re-submitting it produces an immediate keyframe when re-entering a stream).
    private var lastBuffer: CVPixelBuffer?
    private var lastPts: CMTime = .invalid
    private(set) var outputBytes: Int = 0

    final class Ctx { let encoder: VideoEncoder; init(_ e: VideoEncoder) { encoder = e } }
    private var ctx: Ctx?

    func start(width: Int, height: Int, fps: Int, bitrate: Int, allowHardware: Bool = true) throws {
        let ctx = Ctx(self)
        self.ctx = ctx
        lock.lock(); defer { lock.unlock() }
        var s: VTCompressionSession? = nil
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: allowHardware] as CFDictionary,
            imageBufferAttributes: attrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: { refCon, frameID, status, _, sampleBuffer in
                guard status == noErr, let sb = sampleBuffer, let refCon = refCon else { return }
                let encoder = Unmanaged<VideoEncoder.Ctx>.fromOpaque(refCon).takeUnretainedValue().encoder
                encoder.handleOutput(sb, seq: UInt32(truncatingIfNeeded: UInt(bitPattern: frameID)))
            },
            refcon: Unmanaged.passUnretained(ctx).toOpaque(),
            compressionSessionOut: &s)
        guard status == noErr, let session = s else {
            throw NSError(domain: "VideoEncoder", code: Int(status))
        }
        self.session = session
        let props: [String: Any] = [
            kVTCompressionPropertyKey_RealTime as String: true,
            kVTCompressionPropertyKey_AllowFrameReordering as String: false,
            kVTCompressionPropertyKey_ProfileLevel as String: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate as String: bitrate,
            kVTCompressionPropertyKey_MaxKeyFrameInterval as String: fps * 2,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration as String: 2.0,
            kVTCompressionPropertyKey_ExpectedFrameRate as String: fps,
        ]
        VTSessionSetProperties(session, propertyDictionary: props as CFDictionary)
        VTCompressionSessionPrepareToEncodeFrames(session)

        // Software H.264 may keep a whole burst until another frame arrives.
        // A static desktop may never produce one. Some software encoders also
        // omit the hardware flag, so only confirmed hardware stays pipelined.
        var hardware: CFTypeRef?
        let result = withUnsafeMutablePointer(to: &hardware) { value in
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: nil, valueOut: value)
        }
        drainAfterSubmit = result != noErr || (hardware as? Bool) != true
        AgentLog.shared.info("enc", "H.264 drainAfterSubmit=\(drainAfterSubmit) hardwareQuery=\(result)")
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        lastBuffer = nil
        lastPts = .invalid
        forceKeyNext = false
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: CMTime.invalid)
            VTCompressionSessionInvalidate(s)
        }
        session = nil
        ctx = nil
    }

    func forceKeyframe() {
        lock.lock(); forceKeyNext = true; lock.unlock()
    }

    /// Produce a keyframe immediately: re-submit the last frame. forceKeyframe() is only a flag that takes effect on the next
    /// encode — on a static screen SCK (change-driven) delivers no new frame, so the flag would wait forever. After a client
    /// transport switch the decoder joins mid-GOP; without a keyframe it stays black until the next periodic keyframe
    /// (measured 14s on a static desktop, 2026-11-03 17:46). Re-encoding the last frame yields a keyframe right away.
    func forceKeyframeNow() {
        lock.lock()
        defer { lock.unlock() }
        guard let buf = lastBuffer else { forceKeyNext = true; return }
        let base = lastPts.isValid ? lastPts : .zero
        submitLocked(buf, pts: CMTimeAdd(base, CMTime(value: 1, timescale: 600)), force: true)
    }

    func updateBitrate(_ bitrate: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let s = session else { return }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bitrate))
    }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        lock.lock(); defer { lock.unlock() }
        submitLocked(pixelBuffer, pts: pts, force: false)
    }

    private func submitLocked(_ pixelBuffer: CVPixelBuffer, pts: CMTime, force: Bool) {
        guard let session else { return }
        lastBuffer = pixelBuffer
        lastPts = pts
        seq &+= 1
        let currentSeq = seq
        let wantKey = force || forceKeyNext
        forceKeyNext = false

        var props: CFDictionary? = nil
        if wantKey {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: 60),
            frameProperties: props,
            sourceFrameRefcon: UnsafeMutableRawPointer(bitPattern: UInt(currentSeq)),
            infoFlagsOut: nil)
        if status != noErr {
            forceKeyNext = true
            Metrics.shared.bump("enc_submit_failed")
            AgentLog.shared.warn("enc", "submission failed seq=\(currentSeq) status=\(status)")
            return
        }
        guard drainAfterSubmit else { return }
        let completion = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        if completion != noErr {
            forceKeyNext = true
            Metrics.shared.bump("enc_drain_failed")
            AgentLog.shared.warn("enc", "frame completion failed seq=\(currentSeq) status=\(completion)")
        }
    }

    // MARK: - Callbacks (VideoToolbox thread)

    private func handleOutput(_ sb: CMSampleBuffer, seq: UInt32) {
        guard let bl = CMSampleBufferGetDataBuffer(sb) else {
            Metrics.shared.bump("enc_nodata")
            return
        }
        let length = CMBlockBufferGetDataLength(bl)
        var data = Data(capacity: length)
        if length > 0 {
            var ptr: UnsafeMutablePointer<CChar>? = nil
            var returned = 0
            guard CMBlockBufferGetDataPointer(bl, atOffset: 0, lengthAtOffsetOut: nil,
                                              totalLengthOut: &returned, dataPointerOut: &ptr) == noErr,
                  returned == length, let p = ptr else { return }
            p.withMemoryRebound(to: UInt8.self, capacity: length) {
                data.append($0, count: length)
            }
        }

        // keyframe: check the first NAL only when the DependsOnOthers attachment is false/missing.
        var keyframe = false
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first {
            let depends = first[kCMSampleAttachmentKey_DependsOnOthers as CFString] as? Bool
            keyframe = (depends != true)
        }
        if !keyframe { keyframe = Self.firstNALIsIDR(data) }

        outputBytes += length
        if keyframe, let fd = CMSampleBufferGetFormatDescription(sb) {
            var spsSet = [Data](), ppsSet = [Data]()
            for idx in 0..<9 {
                var p: UnsafePointer<UInt8>? = nil, size: Int = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fd, parameterSetIndex: idx, parameterSetPointerOut: &p,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil) == noErr,
                    let pp = p, size > 0 else { break }
                let nalType = pp[0] & 0x1F
                if nalType == 7 { spsSet.append(Data(bytes: pp, count: size)) }
                if nalType == 8 { ppsSet.append(Data(bytes: pp, count: size)) }
            }
            if !spsSet.isEmpty && !ppsSet.isEmpty { onConfig?(spsSet, ppsSet) }
        }
        onFrame?(EncodedFrame(seq: seq, keyframe: keyframe, data: data, pts: CMSampleBufferGetPresentationTimeStamp(sb)))
    }

    private static func firstNALIsIDR(_ avcc: Data) -> Bool {
        var off = avcc.startIndex
        var scans = 0
        while off < avcc.endIndex, avcc.distance(from: off, to: avcc.endIndex) > 4, scans < 4 {
            let len = avcc[off..<(off + 4)].reduce(0) { ($0 << 8) | Int($1) }
            guard len > 0, avcc.distance(from: off, to: avcc.endIndex) >= 4 + len else { return false }
            let nalType = avcc[avcc.index(off, offsetBy: 4)] & 0x1F
            if nalType == 5 { return true }
            if nalType == 1 { return false }
            off = avcc.index(off, offsetBy: 4 + len)
            scans += 1
        }
        return false
    }
}
