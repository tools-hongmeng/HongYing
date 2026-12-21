import AppKit
import AVFoundation
import QuartzCore

struct MirrorSamples {
    private var format: CMVideoFormatDescription?

    mutating func sample(for frame: CVPixelBuffer) throws -> CMSampleBuffer {
        let description: CMVideoFormatDescription
        if let format, format.matchesImageBuffer(frame) {
            description = format
        } else {
            description = try CMVideoFormatDescription(imageBuffer: frame)
            format = description
        }
        let timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(imageBuffer: frame, formatDescription: description, sampleTiming: timing)
        // kCMSampleAttachmentKey_DisplayImmediately. The sample retains the original pixel buffer.
        sample.sampleAttachments[0][.displayImmediately] = true
        return sample
    }
}

final class MirrorCanvas: NSView {
    var onAction: ((MirrorAction) -> Void)?
    var onReadinessChange: (() -> Void)?
    private let surface = AVSampleBufferDisplayLayer()
    private var samples = MirrorSamples()
    private(set) var frameSize: CGSize = .zero
    private var gesture = MirrorGesture()
    private var timer: Timer?
    private var nextTick = TimeInterval.infinity
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var geometry: MirrorGeometry? {
        MirrorGeometry(width: Int(frameSize.width), height: Int(frameSize.height), viewport: bounds.size)
    }

    var readyForInput: Bool {
        frameSize != .zero && surface.isReadyForDisplay && surface.sampleBufferRenderer.status != .failed
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1).cgColor
        layer?.masksToBounds = true
        surface.videoGravity = .resizeAspect
        layer?.addSublayer(surface)
        NotificationCenter.default.addObserver(self, selector: #selector(readinessChanged),
            name: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: surface)
        setAccessibilityLabel("手机实时画面")
    }

    required init?(coder: NSCoder) { nil }

    @objc private func readinessChanged(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !self.readyForInput { self.cancelGesture() }
            self.window?.invalidateCursorRects(for: self)
            self.onReadinessChange?()
        }
    }

    func clear() {
        guard frameSize != .zero || surface.sampleBufferRenderer.status == .failed else { return }
        surface.flushAndRemoveImage()
        samples = MirrorSamples()
        frameSize = .zero
        placeFrame()
        onReadinessChange?()
    }

    @discardableResult
    func present(_ frame: CVPixelBuffer) -> Bool {
        let renderer = surface.sampleBufferRenderer
        let size = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        guard renderer.status != .failed else { clear(); return false }
        if frameSize != size { clear() }
        guard renderer.isReadyForMoreMediaData else { return false }
        guard let sample = try? samples.sample(for: frame) else { clear(); return false }
        renderer.enqueue(sample)
        guard renderer.status != .failed else { clear(); return false }
        // Commit new touch bounds only after this exact size was accepted.
        if size != frameSize {
            frameSize = size
            placeFrame()
            onReadinessChange?()
        }
        return true
    }

    func metrics(_ handler: @escaping (Int, Int) -> Void) {
        guard frameSize != .zero else { handler(-1, -1); return }
        surface.sampleBufferRenderer.loadVideoPerformanceMetrics { metrics in
            let count = metrics?.totalNumberOfFrames ?? -1
            let dropped = metrics?.numberOfDroppedFrames ?? -1
            DispatchQueue.main.async { handler(count, dropped) }
        }
    }

    func cancelGesture() {
        deliver(gesture.cancel())
    }

    private func deliver(_ actions: [MirrorAction]) {
        if let deadline = gesture.deadline {
            if deadline < nextTick {
                timer?.invalidate()
                nextTick = deadline
                let timer = Timer(timeInterval: max(0, deadline - now), repeats: false) { [weak self] _ in
                    guard let self else { return }
                    self.nextTick = .infinity
                    self.timer = nil
                    guard self.readyForInput, !self.inLiveResize, let geometry = self.geometry else {
                        self.cancelGesture()
                        return
                    }
                    self.deliver(self.gesture.tick(in: geometry, at: self.now))
                }
                self.timer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        } else {
            timer?.invalidate()
            timer = nil
            nextTick = .infinity
        }
        for action in actions { onAction?(action) }
    }

    override func viewWillStartLiveResize() {
        cancelGesture()
        super.viewWillStartLiveResize()
    }

    private func placeFrame() {
        cancelGesture()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.frame = geometry?.rect ?? .zero
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
    }

    override func layout() {
        super.layout()
        if surface.frame != (geometry?.rect ?? .zero) { placeFrame() }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if readyForInput, let geometry { addCursorRect(geometry.rect, cursor: .pointingHand) }
    }

    // CALayer is centered in an unflipped AppKit view. Convert the Y axis only once.
    private func location(_ event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: local.x, y: bounds.height - local.y)
    }

    override var mouseDownCanMoveWindow: Bool {false}
    override func mouseDown(with event: NSEvent) {
        guard readyForInput, !inLiveResize, let geometry else { cancelGesture(); return }
        window?.makeFirstResponder(nil)
        deliver(gesture.press(at: location(event), in: geometry))
    }

    override func mouseDragged(with event: NSEvent) {
        guard readyForInput, !inLiveResize, let geometry else { cancelGesture(); return }
        deliver(gesture.drag(to: location(event), in: geometry, at: now))
    }

    override func mouseUp(with event: NSEvent) {
        guard readyForInput, !inLiveResize, let geometry else { cancelGesture(); return }
        deliver(gesture.drag(to: location(event), in: geometry, at: now, final: true))
    }

    override func scrollWheel(with event: NSEvent) {
        guard readyForInput, !inLiveResize, let geometry else { cancelGesture(); return }
        let time = now
        // The phone supplies its own momentum after touch-up. Replaying Mac inertia
        // as further touches would brake that fling and may hit the next page.
        if event.phase.contains(.cancelled) || !event.momentumPhase.isEmpty {
            deliver(gesture.endWheel(at: time, cancelled: event.phase.contains(.cancelled)))
            return
        }
        if event.phase.contains(.began) { deliver(gesture.endWheel(at: time)) }
        // Once vertical scrolling has begun, retain the vertical part of
        // diagonal samples rather than skipping them as the fingers wander.
        if gesture.scrolling || abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
            deliver(gesture.wheel(at: location(event), in: geometry, delta: event.scrollingDeltaY,
                                  precise: event.hasPreciseScrollingDeltas, now: time))
        }
        if event.phase.contains(.ended) { deliver(gesture.endWheel(at: time)) }
    }
}
