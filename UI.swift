import AppKit
import AVFoundation
import QuartzCore
import Darwin

enum MirrorAction: Equatable {
    case connect(String), disconnect
    case tap(Int, Int), touchDown(Int, Int), touchMove(Int, Int), touchUp(Int, Int), cancelTouch
    case back, home, recents, wake, text(String), quit

    var isNavigation: Bool {
        switch self {
        case .back, .home, .recents: return true
        default: return false
        }
    }
}

// Coordinates are measured from the top left of the full, unrotated pixel buffer.
// View points and source pixels are independent of the Mac's backing scale.
struct MirrorGeometry: Equatable {
    struct Pixel: Equatable {
        let x: Int
        let y: Int
    }

    let width: Int
    let height: Int
    let rect: CGRect

    init?(width: Int, height: Int, viewport: CGSize) {
        guard width > 0, height > 0, viewport.width > 0, viewport.height > 0,
              viewport.width.isFinite, viewport.height.isFinite else { return nil }
        self.width = width
        self.height = height
        let scale = min(viewport.width / CGFloat(width), viewport.height / CGFloat(height))
        let w = min(viewport.width, CGFloat(width) * scale)
        let h = min(viewport.height, CGFloat(height) * scale)
        rect = CGRect(x: (viewport.width - w) / 2, y: (viewport.height - h) / 2, width: w, height: h)
    }

    func pixel(at point: CGPoint) -> Pixel? {
        guard point.x >= rect.minX, point.x < rect.maxX, point.y >= rect.minY, point.y < rect.maxY else {
            return nil
        }
        let x = Int((point.x - rect.minX) * CGFloat(width) / rect.width)
        let y = Int((point.y - rect.minY) * CGFloat(height) / rect.height)
        return Pixel(x: min(width - 1, x), y: min(height - 1, y))
    }

}

// AppKit supplies input faster than the phone needs. Keep just the newest
// destination between moves, but never delay a down, final move, up or cancel.
struct MirrorGesture {
    private struct Contact {
        private static let interval: TimeInterval = 1.0 / 120
        // AppKit's event and timer callbacks may straddle the same frame boundary.
        private static let earlyAllowance: TimeInterval = 0.00075
        let geometry: MirrorGeometry
        let wheel: Bool
        let origin: CGPoint
        let first: MirrorGeometry.Pixel
        var point: CGPoint
        var destination: MirrorGeometry.Pixel
        var sent: MirrorGeometry.Pixel?
        var nextMove: TimeInterval = -.infinity
        var expires: TimeInterval = .infinity

        init?(_ point: CGPoint, in geometry: MirrorGeometry, wheel: Bool) {
            guard let pixel = geometry.pixel(at: point) else { return nil }
            self.geometry = geometry
            self.wheel = wheel
            self.origin = point
            self.first = pixel
            self.point = point
            self.destination = pixel
        }

        mutating func move(to point: CGPoint, at now: TimeInterval, final: Bool = false) -> [MirrorAction] {
            self.point = point
            guard let pixel = geometry.pixel(at: point) else { return [] }
            destination = pixel
            var actions: [MirrorAction] = []
            if sent == nil, pixel != first, hypot(point.x - origin.x, point.y - origin.y) >= 3 {
                actions.append(.touchDown(first.x, first.y))
                sent = first
            }
            if let sent, sent != pixel, final || now + Self.earlyAllowance >= nextMove {
                actions.append(.touchMove(pixel.x, pixel.y))
                self.sent = pixel
                // Advance the previous deadline instead of adding callback jitter
                // to every interval. Restart after a stall without replaying a backlog.
                let interval = Self.interval
                nextMove = now - nextMove >= 2 * interval
                    ? now + interval : max(nextMove + interval, now + interval / 2)
            }
            if final {
                if sent != nil { actions.append(.touchUp(pixel.x, pixel.y)) }
                else if !wheel { actions.append(.tap(first.x, first.y)) }
            }
            return actions
        }
    }

    private var contact: Contact?
    var scrolling: Bool { contact?.wheel == true && contact?.sent != nil }
    var deadline: TimeInterval? {
        guard let c = contact else { return nil }
        if let sent = c.sent, sent != c.destination { return min(c.nextMove, c.expires) }
        return c.expires.isFinite ? c.expires : nil
    }

    mutating func cancel() -> [MirrorAction] {
        defer { contact = nil }
        return contact?.sent == nil ? [] : [.cancelTouch]
    }

    mutating func press(at point: CGPoint, in geometry: MirrorGeometry) -> [MirrorAction] {
        let actions = cancel()
        contact = Contact(point, in: geometry, wheel: false)
        return actions
    }

    mutating func drag(to point: CGPoint, in geometry: MirrorGeometry, at now: TimeInterval,
                       final: Bool = false) -> [MirrorAction] {
        guard var c = contact, !c.wheel else { return [] }
        guard c.geometry == geometry, geometry.pixel(at: point) != nil else { return cancel() }
        let actions = c.move(to: point, at: now, final: final)
        if c.sent != nil { c.expires = now + 5 }
        contact = final ? nil : c
        return actions
    }

    mutating func wheel(at point: CGPoint, in geometry: MirrorGeometry, delta: CGFloat,
                        precise: Bool, now: TimeInterval) -> [MirrorAction] {
        guard contact?.wheel != false, delta.isFinite, delta != 0 else { return [] }
        guard geometry.pixel(at: point) != nil, geometry.rect.height >= 20 else { return cancel() }
        let rect = geometry.rect
        if contact == nil {
            // Leave room to scroll even when the pointer is close to the edge.
            let y = min(rect.maxY - rect.height * 0.3, max(rect.minY + rect.height * 0.3, point.y))
            contact = Contact(CGPoint(x: point.x, y: y), in: geometry, wheel: true)
        }
        guard var c = contact, c.geometry == geometry else { return cancel() }
        let y = c.point.y + delta * (precise ? 1 : 24)
        let clamped = min(rect.maxY - rect.height * 0.05, max(rect.minY + rect.height * 0.05, y))
        let edge = clamped != y
        let actions = c.move(to: CGPoint(x: c.point.x, y: clamped), at: now, final: edge)
        // Trackpad phases normally end the contact explicitly. A notched wheel
        // has no end phase, so release it promptly after its last increment.
        c.expires = now + (precise ? 0.09 : 0.055)
        contact = edge ? nil : c
        return actions
    }

    mutating func endWheel(at now: TimeInterval, cancelled: Bool = false) -> [MirrorAction] {
        guard var c = contact, c.wheel else { return [] }
        if cancelled { return cancel() }
        contact = nil
        return c.move(to: c.point, at: now, final: true)
    }

    mutating func tick(in geometry: MirrorGeometry, at now: TimeInterval) -> [MirrorAction] {
        guard var c = contact else { return [] }
        guard geometry == c.geometry else { return cancel() }
        if now >= c.expires { return c.wheel ? endWheel(at: now) : cancel() }
        let actions = c.move(to: c.point, at: now)
        contact = c
        return actions
    }
}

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

enum MirrorText {
    // Match Stream.validText, including its UTF-8 byte limit.
    static func valid(_ text: String) -> Bool {
        guard text.utf8.count <= 1200, text.contains(where: { !$0.isWhitespace }) else { return false }
        let allowed = " .,!?-_/@:()+=，。！、？：；（）【】《》“”‘’…".unicodeScalars
        return text.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber:
                return true
            default:
                return allowed.contains(scalar)
            }
        }
    }
}

private final class MirrorCanvas: NSView {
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

private func tint(_ rgb:Int, _ opacity: CGFloat=1) -> NSColor {
    NSColor(srgbRed:CGFloat(rgb>>16&255)/255,green:CGFloat(rgb>>8&255)/255,
            blue:CGFloat(rgb&255)/255,alpha:opacity)
}
private enum MirrorColor {
    static let ink = tint(0x141621)
    static let secondary = tint(0x636775)
    static let blue = tint(0x3359E7)
    static let edge = tint(0xDDE1EC)
    static let paper = tint(0xFAFAFD)
}

private final class ConnectButton: NSButton {
    private var hovering=false
    init() {
        super.init(frame:.zero)
        isBordered=false
        title="连接手机"
        setButtonType(.momentaryPushIn)
        focusRingType = .none
        font = .systemFont(ofSize:15,weight:.semibold)
        addTrackingArea(NSTrackingArea(rect:.zero,options:[.activeInKeyWindow,.inVisibleRect,.mouseEnteredAndExited],owner:self,userInfo:nil))
    }
    required init?(coder:NSCoder) {nil}
    override func mouseEntered(with event:NSEvent){hovering=true;needsDisplay=true}
    override func mouseExited(with event:NSEvent){hovering=false;needsDisplay=true}
    override func resetCursorRects(){if isEnabled {addCursorRect(bounds,cursor:.pointingHand)}}
    override func draw(_ dirtyRect:NSRect) {
        let path=NSBezierPath(roundedRect:bounds.insetBy(dx:0.5,dy:0.5),xRadius:14,yRadius:14)
        let colors:[NSColor]
        if !isEnabled {colors=[tint(0xADB7CE),tint(0xA4AFC6)]}
        else if title=="取消连接" { colors=[tint(0x55647E),tint(0x46546D)] }
        else if isHighlighted {colors=[tint(0x223FB4),tint(0x293EC0)]}
        else if hovering {colors=[tint(0x2354F3),tint(0x5242EE)]}
        else { colors=[tint(0x3267FA),tint(0x464DE8)] }
        NSGradient(colors:colors)?.draw(in:path,angle:15)
        let text=NSAttributedString(string:title,attributes:[.font:font!,.foregroundColor:NSColor.white])
        let d=text.size()
        text.draw(at:NSPoint(x:round(bounds.midX-d.width/2),y:round(bounds.midY-d.height/2)))
    }
}

// A small glass handset, drawn at the display's own scale.
private final class DeviceIllustration: NSView {
    override var isFlipped:Bool {true}
    override func draw(_ dirtyRect:NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let transform=NSAffineTransform()
        transform.translateX(by:bounds.midX, yBy:bounds.midY)
        transform.concat()
        func rect(_ r:NSRect,_ radius:CGFloat) -> NSBezierPath {
            NSBezierPath(roundedRect:r,xRadius:radius,yRadius:radius)
        }
        func glow(_ x:CGFloat,_ y:CGFloat,_ radius:CGFloat,_ color:NSColor) {
            let p=NSPoint(x:x,y:y)
            NSGradient(starting:color,ending:color.withAlphaComponent(0))?.draw(
                fromCenter:p,radius:0,toCenter:p,radius:radius,options:[])
        }
        // Receding glass outlines suggest a second screen.
        for side:CGFloat in [-1,1] {
            for index in (1...3).reversed() {
                let i=CGFloat(index)
                NSGraphicsContext.saveGraphicsState()
                let offset=NSAffineTransform()
                offset.translateX(by:side*i*22,yBy:3*i)
                offset.rotate(byDegrees:side*i*6)
                offset.concat()
                let glass=rect(NSRect(x:-44,y:-78+4*i,width:88,height:156-8*i),18)
                let ink=side<0 ? 0x69C5FF : 0x8466FF
                NSGradient(colors:[.white.withAlphaComponent(0.81-i*0.14),tint(ink,0.38-i*0.099),.white.withAlphaComponent(0.9)])?.draw(in:glass,angle:78)
                NSColor.white.withAlphaComponent(0.95-i*0.18).setStroke()
                glass.lineWidth=1
                glass.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        let shell=NSRect(x:-49.5,y:-85,width:99,height:169)
        let outside=rect(shell,19)
        NSGraphicsContext.saveGraphicsState()
        let shadow=NSShadow()
        shadow.shadowOffset=NSSize(width:0,height:6)
        shadow.shadowBlurRadius=13
        shadow.shadowColor=tint(0x122786,0.23)
        shadow.set()
        tint(0x1E2245).setFill()
        outside.fill()
        NSGraphicsContext.restoreGraphicsState()
        for (x,y,h) in [(49.0,-49.0,24.0),(49.0,-18.0,12.0)] {
            NSGradient(colors:[tint(0xE7EEFF),tint(0x434653)])?.draw(in:rect(NSRect(x:x,y:y,width:2,height:h),1),angle:0)
        }
        NSGradient(colors:[tint(0x5B6074),.white,tint(0x717486),tint(0x292C36),tint(0xE0E6FC),tint(0x696E7D)])?.draw(in:outside,angle:28)
        tint(0x0A0A13).setFill()
        rect(shell.insetBy(dx:1.25,dy:1.25),18).fill()
        let display=rect(shell.insetBy(dx:3.3,dy:3.3),16)
        display.addClip()
        NSGradient(colors:[tint(0x5869FE),tint(0x82B3FF),tint(0xE5DDFF),tint(0xE3F4FF)])?.draw(in:display,angle:75)
        glow(31,-69,83,tint(0xA5FBFF))
        glow(-47,-45,74,tint(0xAB85FF))
        // Five curved ribbons form a single continuous abstract wallpaper.
        func ribbon(_ a:CGPoint,_ b:CGPoint,_ c:CGPoint,_ d:CGPoint,_ colors:[Int],_ angle:CGFloat) {
            let path=NSBezierPath()
            path.move(to:a)
            path.curve(to:d,controlPoint1:b,controlPoint2:c)
            path.line(to:NSPoint(x:d.x,y:98))
            path.line(to:NSPoint(x:a.x,y:98))
            path.close()
            NSGradient(colors:colors.map{tint($0)})?.draw(in:path,angle:angle)
        }
        ribbon(.init(x:-56,y:13),.init(x:25,y:12),.init(x:-5,y:-52),.init(x:55,y:-69),[0xF2FAFF,0xCCEDFF,0x6BABFF,0x3960ED],55)
        ribbon(.init(x:-55,y:38),.init(x:32,y:6),.init(x:-31,y:-25),.init(x:54,y:-60),[0xA4FFFF,0x60B9FF,0x2957EB,0x16176A],78)
        glow(25,-30,41,tint(0x3329ED,0.65))
        ribbon(.init(x:-53,y:-48),.init(x:-15,y:17),.init(x:36,y:-31),.init(x:56,y:14),[0xFDFDFF,0x97C1FF,0x6261F6,0x221BC0,0x180F6A],67)
        ribbon(.init(x:-56,y:-21),.init(x:-21,y:45),.init(x:5,y:3),.init(x:58,y:53),[0xC7F6FF,0x5692FF,0x1632B7,0x110D61],76)
        ribbon(.init(x:-54,y:60),.init(x:-6,y:17),.init(x:19,y:44),.init(x:51,y:-23),[0x8DFAFF,0x609AFF,0x272BCC,0x251382],70)
        glow(-29,83,80,tint(0x5DBFFF,0.88))
        tint(0x090D1E).setFill()
        NSBezierPath(ovalIn:NSRect(x:-2,y:-77.5,width:4,height:4)).fill()
        NSColor.white.withAlphaComponent(0.87).setFill()
        rect(NSRect(x:-14,y:75,width:28,height:1.6),0.8).fill()
    }
}

// Keep these controls in AppKit's title bar, outside the phone's hit-test area.
private final class MirrorTitleTools: NSView {
    let more = icon("ellipsis.circle", "窗口与投屏选项")
    let keyboard = icon("keyboard", "显示或收起文字输入  ⌘1")
    var live = false { didSet { keyboard.isHidden = !live } }
    var compact = true { didSet {
        keyboard.contentTintColor = compact ? MirrorColor.ink : MirrorColor.blue
    }}

    private static func icon(_ name:String, _ title:String) -> NSButton {
        let b=NSButton(title:title,target:nil,action:nil)
        b.isBordered=false
        b.image=NSImage(systemSymbolName:name,accessibilityDescription:title)?
            .withSymbolConfiguration(.init(pointSize:14,weight:.medium))
        b.imagePosition = .imageOnly
        b.contentTintColor=MirrorColor.ink
        b.toolTip=title
        return b
    }
    init() {
        super.init(frame:NSRect(x:0,y:0,width:66,height:28))
        for (index,b) in [keyboard,more].enumerated() {
            addSubview(b)
            b.frame=NSRect(x:CGFloat(index)*30,y:0,width:29,height:28)
        }
    }
    required init?(coder:NSCoder) {nil}
}

private final class NavigationButton: NSButton {
    private var hovering = false

    init(_ label: String, symbol: String, help: String) {
        super.init(frame: .zero)
        title = label
        isBordered = false
        imagePosition = .imageOnly
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
        contentTintColor = MirrorColor.ink
        toolTip = help
        setAccessibilityLabel(label)
        setAccessibilityHelp(help)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovering || isHighlighted) {
            MirrorColor.blue.withAlphaComponent(isHighlighted ? 0.16 : 0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 9, yRadius: 9).fill()
        }
        super.draw(dirtyRect)
    }
}

// All layout values are in the flipped content view. The navigation row is
// never placed over the display layer, including while the text field is open.
struct MirrorLayout {
    private static let header: CGFloat = 34
    private static let navigation: CGFloat = 42
    static func chromeHeight(compact: Bool) -> CGFloat { header + navigation + (compact ? 0 : 74) }
    let canvas: CGRect
    let row: CGRect

    init(size: CGSize, compact: Bool) {
        let height = max(0, size.height - Self.chromeHeight(compact: compact))
        canvas = CGRect(x: 0, y: Self.header, width: size.width, height: height)
        row = CGRect(x: 0, y: size.height - Self.navigation, width: size.width, height: Self.navigation)
    }

    func button(_ index: Int) -> CGRect {
        let stride = min(106, floor(row.width / 3))
        return CGRect(x: round(row.midX + CGFloat(index - 1) * stride - 31),
                      y: row.minY + 4, width: 62, height: 34)
    }
}

// Brief feedback belongs near the action, away from the device title.
// It must not steal taps or scroll events from the phone underneath.
private final class MirrorNotice: NSView {
    var text = "" { didSet { isHidden = text.isEmpty; needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = .center
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white, .paragraphStyle: style
        ]
        let width = min(bounds.width, ceil((text as NSString).size(withAttributes:attr).width) + 24)
        let bubble = NSRect(x:round((bounds.width-width)/2), y:0, width:width, height:bounds.height)
        NSColor.black.withAlphaComponent(0.76).setFill()
        NSBezierPath(roundedRect:bubble, xRadius:14, yRadius:14).fill()
        (text as NSString).draw(in:bubble.insetBy(dx:10,dy:6), withAttributes:attr)
    }
}

private final class MirrorPane: NSView, NSTextFieldDelegate {
    enum Phase { case idle, pending, checking, locked, resuming, live }
    var onAction: ((MirrorAction) -> Void)?
    private(set) var phase: Phase = .idle
    var showsStatusPage: Bool { phase == .checking || phase == .locked || phase == .resuming }
    var canWake: Bool { phase == .locked || phase == .live }
    private(set) var isCompact = true
    var chromeHeight: CGFloat { MirrorLayout.chromeHeight(compact: isCompact) }
    var liveMinimum: NSSize {
        isCompact ? NSSize(width: 248, height: 260) : NSSize(width: 352, height: 370)
    }
    private var latestDetail = ""
    private var noticeTimer: Timer?

    private static func label(_ text: String, _ size: CGFloat, _ color: NSColor = MirrorColor.ink,
                              _ weight: NSFont.Weight = .regular) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    private static func button(_ title: String, _ symbol: String? = nil) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.bezelStyle = .rounded
        b.controlSize = .large
        b.font = .systemFont(ofSize: 13, weight: .medium)
        if let symbol {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            b.imagePosition = .imageLeading
            b.imageScaling = .scaleProportionallyDown
        }
        return b
    }

    private let deviceTitle = label("", 13, MirrorColor.ink, .semibold)
    private let liveNotice = MirrorNotice(frame:.zero)
    private var marketName = ""
    let titleTools = MirrorTitleTools()
    private let art = DeviceIllustration()
    private let heading = label("鸿映", 29, MirrorColor.ink, .bold)
    private let lead = label("通过同一 Wi-Fi 在 Mac 上操作鸿蒙手机", 13, MirrorColor.secondary)
    private let wifi = NSImageView()
    private let address = NSTextField()
    private let connect = ConnectButton()
    private let help = NSButton(title:"如何查看无线调试地址",target:nil,action:nil)
    private let helpPopover = NSPopover()
    private let progress=NSProgressIndicator()
    private let edit=NSButton(title:"编辑地址", target:nil, action:nil)
    private let message = NSTextField(wrappingLabelWithString: "")
    private let statusIcon = NSImageView()
    private let statusTitle = label("", 22, MirrorColor.ink, .semibold)
    private let statusHint = NSTextField(wrappingLabelWithString: "")
    private let wake = ConnectButton()
    private let leave = button("断开连接")
    let canvas = MirrorCanvas(frame: .zero)
    private var dimensions = ""
    private let back = NavigationButton("返回", symbol: "arrowtriangle.left", help: "返回上一页  ⌘[")
    private let home = NavigationButton("桌面", symbol: "circle", help: "回到手机桌面  ⌘D")
    private let recents = NavigationButton("最近任务", symbol: "square", help: "查看手机最近任务  ⌘3")
    private var navigation: [NavigationButton] { [back, home, recents] }
    private let input = NSTextField()
    private let send = button("发送")
    private let warning = label("发送文字会改写手机剪贴板，不会自动按回车。", 11, MirrorColor.secondary)

    private var setupViews: [NSView] {
        [art, heading, lead, address, wifi, edit, connect, help]
    }
    private var statusViews: [NSView] {
        [statusIcon, statusTitle, statusHint, wake, leave]
    }
    private var controls: [NSView] {
        [input, send, warning]
    }

    override var isFlipped: Bool { true }

    init(address saved: String) {
        super.init(frame: .zero)
        for control in [deviceTitle, canvas, message,progress, liveNotice] + setupViews + statusViews + controls { addSubview(control) }
        for button in navigation {
            addSubview(button)
            button.target = self
        }
        heading.alignment = .center
        lead.alignment = .center
        deviceTitle.alignment = .center
        liveNotice.isHidden = true
        wifi.image=NSImage(systemSymbolName:"wifi",accessibilityDescription:"Wi-Fi")
        wifi.contentTintColor=MirrorColor.secondary
        wifi.symbolConfiguration = .init(pointSize:16, weight:.medium)
        edit.image=NSImage(systemSymbolName:"pencil",accessibilityDescription:"编辑无线调试地址")
        edit.imagePosition = .imageOnly
        edit.toolTip="修改 IP 和端口"
        edit.isBordered=false
        edit.target=self
        edit.action = #selector(editAddress)
        edit.contentTintColor=MirrorColor.secondary
        help.isBordered=false
        help.contentTintColor=MirrorColor.secondary
        help.font = .systemFont(ofSize:12,weight:.medium)
        help.target=self
        help.action = #selector(showHelp)
        help.image=NSImage(systemSymbolName:"questionmark.circle",accessibilityDescription:nil)
        help.imagePosition = .imageLeading
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped=false
        progress.stopAnimation(nil)
        message.textColor = MirrorColor.blue
        statusIcon.contentTintColor = MirrorColor.blue
        statusIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 54, weight: .medium)
        statusTitle.alignment = .center
        statusHint.alignment = .center
        statusHint.textColor = MirrorColor.secondary
        statusHint.font = .systemFont(ofSize: 13)
        wake.title="唤醒手机"
        leave.isBordered=false
        leave.font = .systemFont(ofSize:13,weight:.regular)
        wake.toolTip = "点亮手机屏幕，仍需在手机上验证身份"
        wake.target = self
        wake.action = #selector(wakePhone)
        message.font = .systemFont(ofSize: 12)
        message.lineBreakMode = .byCharWrapping
        for field in [address, input] {
            field.bezelStyle = .roundedBezel
            field.controlSize = .large
            field.font = .systemFont(ofSize: 14)
            field.usesSingleLineMode = true
            field.cell?.sendsActionOnEndEditing = false
            field.delegate = self
        }
        address.isBordered=false
        address.isBezeled=false
        address.drawsBackground=false
        address.focusRingType = .none
        address.textColor = MirrorColor.ink
        address.alignment = .center
        address.stringValue = saved
        address.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        address.placeholderString = "IP 地址和端口"
        address.setAccessibilityLabel("手机无线调试 IP 地址和端口")
        address.target = self
        address.action = #selector(beginConnection)
        input.placeholderString = "向手机输入文字"
        input.setAccessibilityLabel("待发送至手机的文字")
        input.target = self
        input.action = #selector(sendText)
        connect.target = self
        connect.action = #selector(connectOrCancel)
        leave.target=self
        leave.action = #selector(endConnection)
        leave.contentTintColor = MirrorColor.secondary
        back.action = #selector(goBack)
        home.action = #selector(goHome)
        recents.action = #selector(goRecents)
        send.target = self
        send.action = #selector(sendText)
        send.bezelColor = MirrorColor.blue
        send.toolTip = "仅输入文字，不按手机回车键"
        canvas.onAction = { [weak self] event in
            guard let self else { return }
            // Release an existing contact even if its layer was just cleared.
            switch event {
            case .cancelTouch, .touchUp: break
            default: guard self.canControl else { return }
            }
            self.onAction?(event)
        }
        canvas.onReadinessChange = { [weak self] in self?.refreshButtons() }
        setPhase(.idle, message: "")
    }

    required init?(coder: NSCoder) { nil }

    @objc private func editAddress() {
        guard phase == .idle else {return}
        address.selectText(nil)
    }

    @objc private func showHelp() {
        if helpPopover.isShown { helpPopover.close(); return }
        let vc=NSViewController()
        let view=NSView(frame:NSRect(x:0,y:0,width:304,height:142))
        let title=Self.label("连接前的准备",14,MirrorColor.ink,.semibold)
        title.frame=NSRect(x:18,y:102,width:266,height:22)
        let body=NSTextField(wrappingLabelWithString:"1. 手机与 Mac 连入同一可信 Wi-Fi。\n2. 在手机设置中打开「系统 → 开发者选项 → 无线调试」。\n3. 填入页面显示的 IP 和端口，连接后在手机上确认这台 Mac。")
        body.frame=NSRect(x:18,y:10,width:268,height:86)
        body.font = .systemFont(ofSize:12)
        body.textColor=MirrorColor.secondary
        view.addSubview(title)
        view.addSubview(body)
        vc.view=view
        helpPopover.contentViewController=vc
        helpPopover.behavior = .transient
        helpPopover.show(relativeTo:help.bounds,of:help,preferredEdge:.maxY)
    }

    private var endpoint: String? {
        let value = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = UInt16(parts[1]), port > 0 else { return nil }
        var ip = in_addr()
        guard inet_pton(AF_INET, String(parts[0]), &ip) == 1 else { return nil }
        return value
    }

    func toggleCompact() {
        isCompact.toggle()
        guard phase == .live else { return }
        window?.makeFirstResponder(nil)
        canvas.cancelGesture()
        updateControls()
    }

    private func updateControls() {
        let live = phase == .live
        for control in controls { control.isHidden = !live || isCompact }
        for button in navigation { button.isHidden = !live }
        input.isEnabled = live && !isCompact
        titleTools.live=live
        titleTools.compact = isCompact
        refreshButtons()
        needsLayout = true
        needsDisplay = true
    }

    func setPhase(_ next: Phase, message text: String) {
        if next != .live { canvas.cancelGesture() }
        phase = next
        if next == .idle { marketName = "" }
        updateDeviceTitle()
        liveNotice.text = ""
        noticeTimer?.invalidate()
        noticeTimer = nil
        window?.makeFirstResponder(nil)
        let live = next == .live
        for control in setupViews { control.isHidden = live || showsStatusPage }
        for control in statusViews { control.isHidden = !showsStatusPage }
        message.isHidden = live
        message.alignment = .center
        helpPopover.close()
        edit.isEnabled = next == .idle
        if next == .pending || next == .checking || next == .resuming {
            progress.startAnimation(nil)
        } else {
            progress.stopAnimation(nil)
        }
        if next == .idle || next == .pending {
            help.isHidden = !text.isEmpty
            message.isHidden = text.isEmpty
        }
        canvas.isHidden = !live
        if !live {
            canvas.clear()
            input.stringValue = ""
            dimensions = ""
            latestDetail = ""
            titleTools.more.toolTip = "窗口与投屏选项"
        }
        switch next {
        case .checking:
            statusIcon.image = NSImage(systemSymbolName: "wifi", accessibilityDescription: nil)
            statusTitle.stringValue = "正在检查连接"
            statusHint.stringValue = "正在自动重试，无需重复解锁手机。"
        case .locked:
            statusIcon.image = NSImage(systemSymbolName: "lock.circle.fill", accessibilityDescription: nil)
            statusTitle.stringValue = "等待手机解锁"
            statusHint.stringValue = "请在手机上验证身份，解锁后自动恢复投屏。"
        case .resuming:
            statusIcon.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
            statusTitle.stringValue = "正在恢复投屏"
            statusHint.stringValue = "已确认手机状态，正在等待新画面。"
        case .idle, .pending, .live: break
        }
        wake.isHidden = next != .locked
        wake.isEnabled = next == .locked
        leave.isEnabled = showsStatusPage
        address.isEnabled = next == .idle
        connect.title = next == .pending ? "取消连接" : "连接手机"
        connect.needsDisplay=true
        message.stringValue = text
        message.toolTip = text
        updateControls()
    }

    @discardableResult
    func displayPixel(_ frame: CVPixelBuffer, detail text: String) -> Bool {
        // A queued frame must never end a lock or connection check.
        guard phase == .pending || phase == .resuming || phase == .live else { return false }
        let previousSize = canvas.frameSize
        guard canvas.present(frame) else {
            if previousSize != .zero && canvas.frameSize == .zero {
                dimensions = ""
                notice("正在等待新画面")
            }
            return false
        }
        if previousSize != canvas.frameSize {
            dimensions = "\(CVPixelBufferGetWidth(frame)) × \(CVPixelBufferGetHeight(frame))"
        }
        if text != latestDetail {
            latestDetail = text
            if noticeTimer == nil { showDetail(text) }
        }
        return true
    }

    private func showDetail(_ text: String) {
        titleTools.more.toolTip = text
    }

    func notice(_ text: String) {
        guard phase == .live else {
            if !showsStatusPage {help.isHidden=true}
            message.isHidden=false
            message.stringValue = text
            message.toolTip = text
            return
        }
        noticeTimer?.invalidate()
        liveNotice.text = text
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 3.5, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.noticeTimer = nil
            self.liveNotice.text = ""
            self.showDetail(self.latestDetail)
        }
        showDetail(text)
    }

    func controlTextDidChange(_ obj: Notification) {
        refreshButtons()
        if phase == .idle {message.isHidden=true;help.isHidden=false;connect.needsDisplay=true}
    }
    func controlTextDidBeginEditing(_ obj: Notification) { needsDisplay=true }
    func controlTextDidEndEditing(_ obj: Notification) { needsDisplay=true }
    var stats:String { dimensions + "  ·  " + latestDetail }

    // System keys address the phone, not a location on the current video frame.
    var canNavigate: Bool { phase == .live }
    var canControl: Bool { canNavigate && canvas.readyForInput }

    private func refreshButtons() {
        connect.isEnabled = phase == .pending || (phase == .idle && endpoint != nil)
        let enabled = canControl
        if !enabled { canvas.cancelGesture() }
        titleTools.keyboard.isEnabled = enabled
        for button in navigation where button.isEnabled != canNavigate {
            button.isEnabled = canNavigate
            window?.invalidateCursorRects(for: button)
        }
        send.isEnabled = !isCompact && enabled && !input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc private func beginConnection() {
        guard phase == .idle, let endpoint else { return }
        address.stringValue = endpoint
        setPhase(.pending, message: "正在连接，请在手机上确认调试授权。")
        onAction?(.connect(endpoint))
    }

    @objc private func connectOrCancel() {
        if phase == .pending { endConnection() } else { beginConnection() }
    }

    @objc func endConnection() {
        guard phase != .idle else { return }
        canvas.cancelGesture()
        onAction?(.disconnect)
    }

    @objc func wakePhone() {
        guard canWake else { return }
        canvas.cancelGesture()
        window?.makeFirstResponder(nil)
        onAction?(.wake)
    }

    private func navigate(_ action: MirrorAction) {
        canvas.cancelGesture()
        guard canNavigate else { return }
        window?.makeFirstResponder(nil)
        onAction?(action)
    }

    @objc func goBack() { navigate(.back) }
    @objc func goHome() { navigate(.home) }
    @objc func goRecents() { navigate(.recents) }

    @objc private func sendText() {
        guard canControl, send.isEnabled, (input.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        let text = input.stringValue
        guard MirrorText.valid(text) else {
            notice("限中英文、数字和常用标点，最多 1200 字节")
            return
        }
        input.stringValue = ""
        refreshButtons()
        onAction?(.text(text))
    }

    func setMarketName(_ name: String) {
        guard phase != .idle else { return }
        marketName = name
        updateDeviceTitle()
    }

    private func updateDeviceTitle() {
        let title = phase == .live ? marketName : ""
        deviceTitle.stringValue = title
        deviceTitle.toolTip = title.isEmpty ? nil : title
        deviceTitle.isHidden = title.isEmpty || bounds.width < 228
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let pad:CGFloat = 76
        deviceTitle.isHidden = deviceTitle.stringValue.isEmpty || w < 2*pad+76
        deviceTitle.frame = NSRect(x:pad,y:7,width:max(0,w-2*pad),height:20)
        if showsStatusPage {
            let width = min(350, w - 40)
            let x = round((w - width) / 2)
            let top = max(38, round((h - 258) / 2))
            statusIcon.frame = NSRect(x: x, y: top, width: width, height: 66)
            statusTitle.frame = NSRect(x: x, y: top + 80, width: width, height: 32)
            statusHint.frame = NSRect(x: x, y: top + 122, width: width, height: 42)
            wake.frame = NSRect(x:w/2-102,y:top+169,width:204,height:42)
            progress.frame = NSRect(x: round(w / 2) - 8, y: top + 175, width: 16, height: 16)
            leave.frame = NSRect(x:w/2-65,y:top+220,width:130,height:26)
            message.frame = NSRect(x:x,y:top+248,width:width,height:44)
        } else if phase == .live {
            let layout = MirrorLayout(size: bounds.size, compact: isCompact)
            canvas.frame = layout.canvas
            liveNotice.frame = NSRect(x:10, y:layout.canvas.maxY-44, width:max(0,w-20), height:29)
            for (index, button) in navigation.enumerated() { button.frame = layout.button(index) }
            if isCompact { return }
            let bottom = layout.row.minY
            input.frame = NSRect(x: 12, y: bottom - 65, width: w - 98, height: 32)
            send.frame = NSRect(x: w - 84, y: bottom - 67, width: 78, height: 36)
            warning.frame = NSRect(x: 16, y: bottom - 24, width: w - 32, height: 18)
        } else {
            let width = min(w-72,308)
            let x = round((w-width)/2)
            let top = max(28,round((h-438)/2))
            art.frame = NSRect(x:0,y:top-1,width:w,height:208)
            heading.frame = NSRect(x:x,y:top+212,width:width,height:38)
            lead.frame = NSRect(x:12,y:top+257,width:w-24,height:21)
            wifi.frame = NSRect(x:x+14,y:top+316,width:23,height:22)
            address.frame = NSRect(x:x+40,y:top+316,width:width-80,height:23)
            edit.frame = NSRect(x:x+width-42,y:top+311,width:32,height:32)
            connect.frame = NSRect(x:x,y:top+362,width:width,height:46)
            help.frame = NSRect(x:w/2-70,y:top+421,width:140,height:22)
            progress.frame = NSRect(x:w/2-8,y:top+285,width:16,height:16)
            message.frame = NSRect(x:18,y:top+425,width:w-36,height:39)
        }
    }

    override func draw(_ dirtyRect:NSRect) {
        MirrorColor.paper.setFill()
        bounds.fill()
        if phase == .live {
            let row = MirrorLayout(size: bounds.size, compact: isCompact).row
            MirrorColor.edge.setFill()
            NSRect(x: 0, y: row.minY, width: row.width, height: 0.5).fill()
            return
        }
        let center=NSPoint(x:bounds.midX,y:showsStatusPage ? bounds.height/2-80 : art.frame.midY)
        for (offset,color) in [(-60.0,0x83E1FF),(70.0,0xAC98FF)] {
            let p=NSPoint(x:center.x+offset,y:center.y)
            NSGradient(starting:tint(color,0.35),ending:tint(color,0))?.draw(fromCenter:p,radius:0,toCenter:p,radius:216,options:[])
        }
        guard !showsStatusPage else{return}
        let frame=NSRect(x:connect.frame.minX+0.5,y:connect.frame.minY-57.5,width:connect.frame.width-1,height:45)
        let field=NSBezierPath(roundedRect:frame,xRadius:14,yRadius:14)
        NSColor.white.withAlphaComponent(0.9).setFill()
        field.fill()
        (address.currentEditor() != nil ? MirrorColor.blue.withAlphaComponent(0.64) : MirrorColor.edge).setStroke()
        field.lineWidth=1
        field.stroke()
    }
}

enum MirrorFrameRate: Int, CaseIterable {
    case standard = 50
    case high = 120
}

final class MirrorUI: NSObject, NSWindowDelegate {
    var onAction: ((MirrorAction) -> Void)?
    private let panel: MirrorPane
    private let window: NSWindow
    private let landingSize = NSSize(width: 410, height: 528)
    private var didChooseScreen = false
    private var refitOnExit = false
    private(set) var frameRate: MirrorFrameRate = .standard

    var maximumFPS: Int { window.screen?.maximumFramesPerSecond ?? 0 }
    var canControl: Bool { panel.canControl }
    var canNavigate: Bool { panel.canNavigate }
    var canWake: Bool { panel.canWake }
    var isCompact: Bool { panel.isCompact }
    var isPinned: Bool { window.level == .floating }

    init(address: String) {
        panel = MirrorPane(address: address)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: landingSize),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: true)
        super.init()
        window.delegate = self
        window.title = ""
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = MirrorColor.paper
        window.contentView = panel
        window.contentMinSize = NSSize(width: 366, height: 506)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        accessory.view = panel.titleTools
        panel.titleTools.keyboard.target=self
        panel.titleTools.keyboard.action = #selector(toggleCompact)
        panel.titleTools.more.target = self
        panel.titleTools.more.action = #selector(showOptions)
        window.addTitlebarAccessoryViewController(accessory)
        window.isMovableByWindowBackground=true
        panel.onAction = { [weak self] event in
            guard let self else { return }
            self.onAction?(event)
        }
    }

    @objc private func selectFrameRate(_ sender: NSMenuItem) {
        guard panel.phase == .idle, let rate = MirrorFrameRate(rawValue: sender.tag) else { return }
        frameRate = rate
    }

    private func optionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ target: AnyObject, _ action: Selector,
                  enabled: Bool = true, checked: Bool = false) {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = target
            entry.state = checked ? .on : .off
            entry.isEnabled = enabled
            menu.addItem(entry)
        }
        item("简洁窗口", self, #selector(toggleCompact), enabled:panel.phase == .live, checked:isCompact)
        item("窗口置顶", self, #selector(togglePinned), checked: isPinned)
        item("还原手机画幅", self, #selector(fitPhone),
             enabled: panel.canvas.frameSize != .zero && !window.styleMask.contains(.fullScreen))
        if panel.phase == .idle {
            menu.addItem(.separator())
            menu.addItem(withTitle: "投屏目标帧率", action: nil, keyEquivalent: "").isEnabled = false
            for rate in MirrorFrameRate.allCases {
                let entry = menu.addItem(withTitle: "\(rate.rawValue) fps", action: #selector(selectFrameRate), keyEquivalent: "")
                entry.target = self
                entry.tag = rate.rawValue
                entry.state = rate == frameRate ? .on : .off
            }
        }
        if panel.phase == .live {
            menu.addItem(.separator())
            menu.addItem(withTitle:panel.stats,action:nil,keyEquivalent:"").isEnabled=false
            menu.addItem(.separator())
            item("返回", panel, #selector(MirrorPane.goBack), enabled: panel.canNavigate)
            item("桌面", panel, #selector(MirrorPane.goHome), enabled: panel.canNavigate)
            item("最近任务", panel, #selector(MirrorPane.goRecents), enabled: panel.canNavigate)
        }
        if panel.phase == .live || panel.showsStatusPage {
            menu.addItem(.separator())
            if panel.canWake { item("唤醒手机", panel, #selector(MirrorPane.wakePhone)) }
            item("断开连接", panel, #selector(MirrorPane.endConnection))
        }
        return menu
    }

    @objc private func showOptions(_ sender: NSButton) {
        panel.canvas.cancelGesture()
        optionsMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: -2), in: sender)
    }

    @objc func togglePinned() {
        window.level = isPinned ? .normal : .floating
        panel.titleTools.more.contentTintColor = isPinned ? MirrorColor.blue : MirrorColor.ink
    }

    @objc func toggleCompact() {
        panel.toggleCompact()
        guard panel.phase == .live else { return }
        window.contentMinSize = panel.liveMinimum
        fitPhone()
    }

    @objc func fitPhone() {
        guard panel.phase == .live, let screen = window.screen ?? NSScreen.main else { return }
        if window.styleMask.contains(.fullScreen) {
            refitOnExit = true
            return
        }
        let available = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let source = panel.canvas.frameSize
        guard source.width > 0, source.height > 0 else { return }
        let scale = min(available.width / source.width, (available.height - panel.chromeHeight) / source.height)
        let minimum = panel.liveMinimum
        let width = max(minimum.width, round(source.width * scale))
        let height = max(minimum.height, round(source.height * scale) + panel.chromeHeight)
        panel.canvas.cancelGesture()
        resize(to: NSSize(width: width, height: height))
    }

    func show() {
        if !didChooseScreen,
           let fastest = NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }) {
            let area = fastest.visibleFrame
            let origin = NSPoint(x: round(area.midX - window.frame.width / 2),
                                 y: round(area.midY - window.frame.height / 2))
            window.setFrameOrigin(origin)
            didChooseScreen = true
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func locked(_ message: String) {
        showStatus(.locked, message: message)
    }

    func checking(_ message: String) {
        showStatus(.checking, message: message)
    }

    private func showStatus(_ phase: MirrorPane.Phase, message: String) {
        if panel.phase == phase { panel.notice(message); return }
        panel.setPhase(phase, message: message)
        // Leave the existing window in place unless the compact view is too small.
        let minimum = NSSize(width: 316, height: 366)
        window.contentMinSize = minimum
        let current = panel.bounds.size
        if current.width < minimum.width || current.height < minimum.height {
            resize(to: NSSize(width: max(current.width, minimum.width), height: max(current.height, minimum.height)))
        }
    }

    func pending(_ message: String) {
        // Late progress from the same stream must not reopen the address form.
        guard panel.phase != .live else { return }
        panel.setPhase(panel.showsStatusPage ? .resuming : .pending, message: message)
    }

    func disconnected(_ message: String) {
        let shouldReset = panel.phase == .live || panel.showsStatusPage
        panel.setPhase(.idle, message: message)
        if shouldReset { resetSize() }
    }

    func setMarketName(_ name: String) { panel.setMarketName(name) }
    func notice(_ text: String) { panel.notice(text) }
    func cancelGesture() { panel.canvas.cancelGesture() }

    func metrics(_ handler: @escaping (Int, Int) -> Void) {
        panel.canvas.metrics(handler)
    }

    @discardableResult
    func displayPixel(_ frame: CVPixelBuffer, detail: String) -> Bool {
        guard panel.displayPixel(frame, detail: detail) else { return false }
        if panel.phase != .live {
            panel.setPhase(.live, message: "")
            window.contentMinSize = panel.liveMinimum
            fitPhone()
        }
        return true
    }

    private func resetSize() {
        window.contentMinSize = NSSize(width: 366, height: 506)
        refitOnExit = window.styleMask.contains(.fullScreen)
        resize(to: landingSize)
    }

    private func resize(to size: NSSize) {
        guard !window.styleMask.contains(.fullScreen), let screen = window.screen ?? NSScreen.main else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        let area = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        frame.origin.x = round(max(area.minX, min(area.maxX - frame.width, window.frame.midX - frame.width / 2)))
        frame.origin.y = round(max(area.minY, min(area.maxY - frame.height, window.frame.midY - frame.height / 2)))
        window.setFrame(frame, display: true)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard refitOnExit else { return }
        refitOnExit = false
        if panel.phase == .live { fitPhone() } else { resetSize() }
    }

    func windowDidResignKey(_ notification: Notification) {
        panel.canvas.cancelGesture()
    }

    func windowWillClose(_ notification: Notification) {
        panel.setPhase(.idle, message: "")
        onAction?(.quit)
    }
}
