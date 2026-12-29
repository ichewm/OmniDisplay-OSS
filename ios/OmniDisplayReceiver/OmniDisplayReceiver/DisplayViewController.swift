// DisplayViewController.swift — AVSampleBufferDisplayLayer rendering + touch input
import UIKit
import AVFoundation
import CoreMedia
import CoreVideo

final class DisplayViewController: UIViewController {

    var session: Session? {
        didSet { bindSession() }
    }

    private let layerView = UIView()
    private var displayLayer: AVSampleBufferDisplayLayer!
    private var formatDescription: CMVideoFormatDescription?
    private var lastPTS: CMTime = .invalid
    private var generation: UUID?
    private var waitingSince: Date?
    private var ready = false
    private var framesEnqueued = 0
    private var fpsCounter = 0
    private var lastFpsTick = Date()
    private let statsLabel = UILabel()

    private var touch: TouchController?
    private var statsTimer: Timer?
    override var prefersStatusBarHidden: Bool { true }     // hide the iOS status bar in fullscreen
    override var prefersHomeIndicatorAutoHidden: Bool { true } // hide the bottom home indicator
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all } // edge gestures don't steal the top pull-down

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(cancelContacts),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        view.backgroundColor = .black

        replaceLayer()
        view.addSubview(layerView)

        statsLabel.textColor = UIColor(white: 1, alpha: 0.85)
        statsLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        statsLabel.numberOfLines = 2
        statsLabel.textAlignment = .right
        statsLabel.backgroundColor = UIColor(white: 0, alpha: 0.35)
        statsLabel.layer.cornerRadius = 6
        statsLabel.layer.masksToBounds = true
        statsLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statsLabel)
        NSLayoutConstraint.activate([
            // Safe-area constraints: Dynamic Island/notch/rounded corners avoided automatically
            // (iPhone compatible, 2026-11-03); shifted 40pt down to avoid the Mac menu-bar area
            statsLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 40),
            statsLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -10),
            statsLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 200),
        ])

    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickStats() }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        statsTimer?.invalidate()
        statsTimer = nil
        cancelContacts()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layerView.frame = view.bounds
        displayLayer.frame = view.bounds
        updateContentFrame()
    }

    // MARK: - The video's actual display rect (letterbox mode: video doesn't fill the screen; touches must normalize against it)

    private var videoAspect: CGFloat = 4.0 / 3.0

    /// The video's aspect-fit rect within the view (the area outside the black bars); touch
    /// coordinates normalize against it. All render state belongs to the main actor.
    private func updateContentFrame() {
        assert(Thread.isMainThread, "updateContentFrame must run on main thread")
        let b = view.bounds
        guard b.width > 0, b.height > 0, touch != nil else { return }
        let screenAspect = b.width / b.height
        var r = CGRect()
        if videoAspect > screenAspect {
            r.size = CGSize(width: b.width, height: b.width / videoAspect)
        } else {
            r.size = CGSize(width: b.height * videoAspect, height: b.height)
        }
        r.origin = CGPoint(x: (b.width - r.width) / 2, y: (b.height - r.height) / 2)
        touch?.contentFrame = r
    }

    @objc private func cancelContacts() {
        touch?.cancelled()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        cancelContacts()
        super.viewWillTransition(to: size, with: coordinator)
        session?.renegotiateAspect(newSize: size)
    }

    private func bindSession() {
        guard let s = session else { return }
        touch = TouchController(session: s, view: view)
        s.bindRenderer { [weak self, weak s] id, event in
            guard let self, let s, self.session === s else { return }
            switch event {
            case .reset:
                self.cancelContacts()
                self.generation = id
                self.replaceLayer()
            case .config(let sps, let pps):
                guard id == self.generation else { return }
                self.installFormat(sps: sps, pps: pps)
            case .frame(let data, let keyframe):
                guard id == self.generation else { return }
                self.enqueue(data: data, keyframe: keyframe)
            }
        }
    }

    // A layer can retain its last image through a flush. Never use its
    // readiness to acknowledge the first frame of a different connection.
    private func replaceLayer() {
        displayLayer?.removeFromSuperlayer()
        displayLayer = AVSampleBufferDisplayLayer()
        displayLayer.frame = view.bounds
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        layerView.layer.addSublayer(displayLayer)
        formatDescription = nil
        lastPTS = .invalid
        ready = false
        waitingSince = nil
    }

    private func failRender() {
        guard let id = generation else { return }
        generation = nil
        RM.bump("avsb_flush")
        RLog.warn("render", "display unavailable, resetting decoder and requesting keyframe")
        session?.reportRenderState(id, ready: false)
        cancelContacts()
    }

    // A static desktop might send only one frame. Poll until it appears
    // without relying on subsequent video callbacks.
    private func checkDisplay() {
        guard let id = generation else { return }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            failRender()
            return
        }
        let visible: Bool
        if #available(iOS 17.4, *) {
            visible = displayLayer.isReadyForDisplay
        } else {
            visible = renderer.status == .rendering
        }
        if ready && !visible { return failRender() }
        guard let since = waitingSince else { return }
        if visible {
            waitingSince = nil
            ready = true
            session?.reportRenderState(id, ready: true)
        } else if Date().timeIntervalSince(since) > 1.5 {
            failRender()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                guard let self, self.generation == id else { return }
                self.checkDisplay()
            }
        }
    }

    // MARK: - Video data

    private func installFormat(sps: [Data], pps: [Data]) {
        // Pointer lifetime safety: all parameter sets are copied into one contiguous blob and pointers taken within a single withUnsafeBufferPointer
        var blob = Data()
        var ranges: [Range<Int>] = []
        for s in sps { ranges.append(blob.count..<(blob.count + s.count)); blob.append(s) }
        for p in pps { ranges.append(blob.count..<(blob.count + p.count)); blob.append(p) }
        guard !sps.isEmpty, !pps.isEmpty, ranges.allSatisfy({ !$0.isEmpty }) else { return failRender() }

        var fdOut: CMVideoFormatDescription? = nil
        var status: OSStatus = -1
        blob.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var ptrs: [UnsafePointer<UInt8>] = ranges.map {
                base.advanced(by: $0.lowerBound).assumingMemoryBound(to: UInt8.self)
            }
            let sizes = ranges.map { $0.count }
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil,
                parameterSetCount: ptrs.count,
                parameterSetPointers: &ptrs,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &fdOut)
        }
        guard status == noErr, let f = fdOut else {
            RLog.error("render", "formatDescription FAILED status=\(status) sps=\(sps.count) pps=\(pps.count)")
            return failRender()
        }
        if formatDescription == nil {
            RLog.info("render", "video format installed: \(CMVideoFormatDescriptionGetDimensions(f))")
        }
        formatDescription = f
        // Letterbox mode: the touch-normalization rect updates with the video aspect.
        let dims = CMVideoFormatDescriptionGetDimensions(f)
        if dims.width > 0, dims.height > 0 {
            videoAspect = CGFloat(dims.width) / CGFloat(dims.height)
            updateContentFrame()
        }
    }

    private func enqueue(data: Data, keyframe: Bool) {
        guard let fd = formatDescription, ready || waitingSince != nil || keyframe else {
            if let generation { session?.requestKeyframe(for: generation) }
            return
        }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return failRender() }
            var block: CMBlockBuffer? = nil
            let status = CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: data.count,
                blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: data.count,
                flags: 0,
                blockBufferOut: &block)
            guard status == noErr, let bl = block,
                  CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bl, offsetIntoDestination: 0,
                                                dataLength: data.count) == noErr else { return failRender() }

            var pts = lastPTS
            if pts.isValid {
                pts = CMTimeAdd(pts, CMTime(value: 1, timescale: 60))
            } else {
                pts = CMTime(value: 0, timescale: 60)
            }
            lastPTS = pts
            var sb: CMSampleBuffer? = nil
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
                                            presentationTimeStamp: pts,
                                            decodeTimeStamp: .invalid)
            let sbStatus = CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: bl, formatDescription: fd,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb)
            guard sbStatus == noErr, let buffer = sb else {
                RLog.error("render", "CMSampleBuffer create FAILED status=\(sbStatus) len=\(data.count)")
                return failRender()
            }
            fpsCounter += 1
            framesEnqueued += 1
            displayLayer.sampleBufferRenderer.enqueue(buffer)
            if !ready && waitingSince == nil {
                waitingSince = Date()
                checkDisplay()
            } else if ready {
                checkDisplay()
            }
        }
    }

    private func tickStats() {
        let now = Date()
        let dt = now.timeIntervalSince(lastFpsTick)
        guard dt > 0.5 else { return }
        lastFpsTick = now
        let fps = Int(Double(fpsCounter) / dt)
        fpsCounter = 0
        if ready { checkDisplay() }
        statsLabel.text = "\(fps) fps · \(framesEnqueued) frames"
    }

    // MARK: - Touch -> input

    // TouchController owns all finger recognizers and raw contact tracking.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        touch?.began(touches, all: event?.allTouches ?? touches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        touch?.moved(touches, all: event?.allTouches ?? touches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        touch?.ended(touches, all: event?.allTouches ?? touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        touch?.cancelled()
    }
}
