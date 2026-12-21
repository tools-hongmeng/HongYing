import AppKit
import CoreVideo
import QuartzCore

// This process never shows a window, posts a system event, or starts the stream.
private func spin(_ timeout: TimeInterval, until ready: () -> Bool = { false }) {
    let stop = ProcessInfo.processInfo.systemUptime + timeout
    repeat {
        CATransaction.flush()
        if ready() { return }
        _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.004))
    } while ProcessInfo.processInfo.systemUptime < stop
}

private func check(_ ok: @autoclosure () -> Bool, _ what: String, line: UInt = #line) {
    if !ok() { print("FAIL gestures/main.swift \(line): \(what)"); exit(1) }
}

private func image(_ width: Int = 640, _ height: Int = 960) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
    let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                   kCVPixelFormatType_32BGRA, attributes, &buffer)
    check(status == kCVReturnSuccess, "synthetic pixel buffer")
    let pixels = buffer!
    CVPixelBufferLockBaseAddress(pixels, [])
    memset(CVPixelBufferGetBaseAddress(pixels)!, 0x6C, CVPixelBufferGetDataSize(pixels))
    CVPixelBufferUnlockBaseAddress(pixels, [])
    return pixels
}

private extension MirrorPane {
    func checkStatus(_ expected: Phase, title: String, detail: String) {
        layoutSubtreeIfNeeded()
        let status = statusForTesting
        let groups = groupsForTesting
        check(phase == expected && showsStatusPage, title)
        check(!status.title.isHidden && status.title.stringValue == title && status.icon.image != nil, "status heading")
        check(!status.detail.isHidden && status.detail.stringValue == detail, "current connection detail")
        check(groups.setup.allSatisfy { $0.isHidden }, "no address form during recovery")
        check(canvas.isHidden && canvas.frameSize == .zero && !canControl && !canNavigate, "old image cleared")
        check(groups.navigation.allSatisfy { $0.isHidden && !$0.isEnabled }, "no navigation during recovery")
        check(groups.text.allSatisfy { $0.isHidden }, "no text controls during recovery")
        check(!status.leave.isHidden && status.leave.isEnabled && bounds.contains(status.leave.frame), "disconnect remains available")
        check(status.wake.isHidden == (expected != .locked) && status.wake.isEnabled == (expected == .locked), "only locked can wake")
        if expected == .checking {
            check(status.hint.stringValue.contains("自动重试") && status.hint.stringValue.contains("无需重复解锁"), "checking guidance")
        }
    }

    func testDisconnect() { statusForTesting.leave.performClick(nil) }

    func checkDeviceTitle(_ title: String) {
        layoutSubtreeIfNeeded()
        let deviceTitle = liveForTesting.title
        check(deviceTitle.stringValue == title, "only the session market name is shown")
        check(deviceTitle.isHidden == title.isEmpty, "empty device title is hidden")
        check(liveForTesting.notice.hitTest(.zero) == nil, "feedback never steals phone input")
    }

    func testTextCleared() {
        if isCompact { toggleCompact() }
        let input = liveForTesting.input
        let send = liveForTesting.send
        input.stringValue = "文本测试"
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: input))
        check(send.isEnabled, "send enabled for valid input")
        send.sendAction(send.action, to: send.target)
        check(input.stringValue.isEmpty && !send.isEnabled, "sent text cleared")
        send.sendAction(send.action, to: send.target)
    }
}

private extension MirrorUI {
    func checkRecovery() {
        let panel = panelForTesting
        var observed: [MirrorAction] = []
        onAction = { observed.append($0) }
        func present() {
            check(displayPixel(image(), detail: "offline"), "accept frame after resume")
            spin(1.3) { self.canControl }
            check(panel.phase == .live && canControl && canNavigate && canWake, "live after recovery")
        }
        func verifyCheck(_ message: String) {
            checking(message)
            panel.checkStatus(.checking, title: "正在检查连接", detail: message)
            check(!canWake && menuForTesting().item(withTitle: "唤醒手机") == nil, "no wake during checks")
            check(menuForTesting().item(withTitle: "断开连接")?.isEnabled == true, "can disconnect through menu")
            check(!displayPixel(image(), detail: "late"), "reject queued frame while checking")
            panel.wakePhone()
            panel.goBack()
            panel.goHome()
            panel.goRecents()
            check(observed.isEmpty, "suppress actions while checking")
        }
        panel.checkDeviceTitle("")
        pending("start")
        panel.checkDeviceTitle("")
        verifyCheck("probing")
        verifyCheck("retry")
        locked("confirmed")
        panel.checkStatus(.locked, title: "等待手机解锁", detail: "confirmed")
        check(canWake && menuForTesting().item(withTitle: "唤醒手机")?.isEnabled == true, "wake on confirmed lock")
        panel.wakePhone()
        check(observed == [.wake], "manual wake only")
        observed.removeAll()
        verifyCheck("unknown")
        pending("returning")
        panel.checkStatus(.resuming, title: "正在恢复投屏", detail: "returning")
        present()
        panel.checkDeviceTitle("")
        notice("临时提示")
        panel.checkDeviceTitle("")
        setMarketName("Example Phone 3")
        panel.checkDeviceTitle("Example Phone 3")
        panel.testTextCleared()
        check(observed == [.text("文本测试")], "submitted once without retaining a duplicate")
        observed.removeAll()
        print("PASS text entry clears immediately after submission")
        pending("delayed")
        check(panel.phase == .live && canNavigate, "late progress cannot reopen setup")
        verifyCheck("rechecking")
        panel.checkDeviceTitle("")
        pending("waiting")
        pending("keyframe")
        panel.checkStatus(.resuming, title: "正在恢复投屏", detail: "keyframe")
        present()
        panel.checkDeviceTitle("Example Phone 3")
        panel.goBack()
        panel.goHome()
        panel.goRecents()
        check(observed == [.back, .home, .recents], "navigation restored")
        observed.removeAll()
        verifyCheck("offline")
        panel.testDisconnect()
        check(observed == [.disconnect], "disconnect during check")
        disconnected("done")
        panel.checkDeviceTitle("")
        setMarketName("Late Phone")
        pending("next")
        present()
        panel.checkDeviceTitle("")
        disconnected("done")
        print("PASS device name shown only when known and live, never reused for the next session")
        check(panel.window?.isVisible == false && panel.phase == .idle && !canNavigate, "hidden test session ended")
        print("PASS connection checks, confirmed lock, automatic recovery, stale frames and disconnect")
    }

    func checkFrameRates() {
        let menu = menuForTesting()
        let standard = menu.item(withTag: 50)!
        let high = menu.item(withTag: 120)!
        check(frameRate == .standard && standard.state == .on && high.state == .off, "default 50 fps")
        menu.performActionForItem(at: menu.index(of: high))
        check(frameRate == .high && menuForTesting().item(withTag: 120)?.state == .on, "120 fps selection")
        pending("offline")
        check(menuForTesting().item(withTag: 50) == nil, "no frame-rate change during capture")
        menu.performActionForItem(at: menu.index(of: standard))
        check(frameRate == .high, "stale menu cannot change active settings")
        disconnected("")
        menu.performActionForItem(at: menu.index(of: standard))
        check(frameRate == .standard && menuForTesting().item(withTag: 50)?.state == .on, "50 fps selection")
        print("PASS frame-rate menu defaults to 50 fps and selects 50/120 only while idle")
    }
}

private func runChecks() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    MirrorUI(address: "").checkFrameRates()
    MirrorUI(address: "").checkRecovery()
    let pane = MirrorPane(address: "")
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 480 + pane.chromeHeight),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = pane
    let canvas = pane.canvas
    var actions: [MirrorAction] = []
    pane.onAction = { actions.append($0) }
    var passes = 0
    func expect(_ expected: [MirrorAction], _ label: String) {
        check(actions == expected, "\(label) expected \(expected), got \(actions)")
        actions.removeAll()
        passes += 1
    }
    func display() {
        pane.setPhase(.pending, message: "")
        check(pane.displayPixel(image(), detail: ""), "synthetic pixel accepted")
        pane.setPhase(.live, message: "")
        pane.layoutSubtreeIfNeeded()
        spin(1.3) { canvas.readyForInput }
        spin(0.02)
        check(!window.isVisible && canvas.readyForInput, "display ready without showing window")
        check(canvas.bounds.size == CGSize(width: 400, height: 480), "test viewport")
    }
    func location(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        canvas.convert(CGPoint(x: x, y: canvas.bounds.height - y), to: nil)
    }
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) {
        let event = NSEvent.mouseEvent(with: type, location: location(x, y), modifierFlags: [],
                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                     context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        switch type {
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        case .leftMouseUp: canvas.mouseUp(with: event)
        default: check(false, "unexpected mouse event")
        }
    }
    func drag() {
        mouse(.leftMouseDown, 200, 240)
        mouse(.leftMouseDragged, 220, 190)
        expect([.touchDown(320,480), .touchMove(360,380)], "drag starts before button release")
    }
    // CGScrollPhase masks differ from NSEvent.Phase masks. Assert the bridge explicitly.
    func wheel(_ y: Int32, x: Int32 = 0, phase: CGScrollPhase? = nil, momentum: Int64 = 0,
               precise: Bool = true, at point: CGPoint = CGPoint(x: 200, y: 240)) {
        let raw = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 2,
                          wheel1: y, wheel2: x, wheel3: 0)!
        let p = location(point.x, point.y)
        raw.location = CGPoint(x: p.x, y: NSScreen.screens.first!.frame.height - p.y)
        raw.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        raw.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        let e = NSEvent(cgEvent: raw)!
        check(e.locationInWindow == p && e.hasPreciseScrollingDeltas == precise, "synthesized scroll metadata")
        if phase == .began { check(e.phase == .began, "trackpad begin") }
        if phase == .changed { check(e.phase == .changed, "trackpad move") }
        if phase == .ended { check(e.phase == .ended, "trackpad end") }
        if phase == .cancelled { check(e.phase == .cancelled, "trackpad cancellation") }
        if momentum != 0 { check(!e.momentumPhase.isEmpty, "momentum marker") }
        canvas.scrollWheel(with: e)
    }
    let buttons = ["返回", "桌面", "最近任务"].map { name -> NSButton in
        let matches = pane.subviews.compactMap { $0 as? NSButton }.filter { $0.title == name }
        check(matches.count == 1 && matches[0].accessibilityLabel() == name, "label \(name)")
        return matches[0]
    }
    pane.goBack()
    pane.goHome()
    pane.goRecents()
    expect([], "navigation gated without live frame")
    display()
    mouse(.leftMouseDown, 200, 240)
    mouse(.leftMouseDragged, 202, 242)
    expect([], "subthreshold drag")
    mouse(.leftMouseUp, 202, 242)
    expect([.tap(320,480)], "small jitter stays a tap")
    mouse(.leftMouseDown, 200, 240)
    mouse(.leftMouseDragged, 200, 237)
    expect([.touchDown(320,480), .touchMove(320,474)], "three-point drag starts immediately")
    mouse(.leftMouseUp, 200, 237)
    expect([.touchUp(320,474)], "short drag release")
    mouse(.leftMouseDown, 30, 160)
    mouse(.leftMouseUp, 60, 160)
    wheel(-25, at: CGPoint(x: 28, y: 160))
    expect([], "letterbox rejection")
    mouse(.leftMouseDown, 40, 0)
    mouse(.leftMouseUp, 40, 0)
    expect([.tap(0,0)], "top-left pixel")
    mouse(.leftMouseDown, 359.75, 479.75)
    mouse(.leftMouseUp, 359.75, 479.75)
    expect([.tap(639,959)], "bottom-right pixel")
    mouse(.leftMouseDown, 360, 480)
    mouse(.leftMouseUp, 360, 480)
    expect([], "exclusive max edge")
    drag()
    mouse(.leftMouseDragged, 230, 170)
    spin(0.05) { !actions.isEmpty }
    expect([.touchMove(380,340)], "latest move flushed before release")
    mouse(.leftMouseUp, 240, 160)
    expect([.touchMove(400,320), .touchUp(400,320)], "final move before up")
    drag()
    mouse(.leftMouseDragged, 370, 200)
    mouse(.leftMouseUp, 200, 200)
    expect([.cancelTouch], "out-of-frame drag cancels once")
    drag()
    canvas.cancelGesture()
    canvas.cancelGesture()
    mouse(.leftMouseUp, 220, 190)
    expect([.cancelTouch], "explicit cancellation is idempotent")
    drag()
    wheel(-15, phase: .began)
    mouse(.leftMouseUp, 220, 190)
    expect([.touchUp(360,380)], "wheel cannot steal active mouse")
    wheel(-1, precise: false)
    expect([.touchDown(320,480), .touchMove(320,432)], "line wheel starts immediately")
    spin(0.24) { !actions.isEmpty }
    expect([.touchUp(320,432)], "wheel idle timer releases contact")
    wheel(-15, phase: .began)
    expect([.touchDown(320,480), .touchMove(320,450)], "precise phase began")
    wheel(-10, x: 12, phase: .changed)
    spin(0.04) { !actions.isEmpty }
    expect([.touchMove(320,430)], "retain vertical movement through diagonal samples")
    wheel(0, phase: .ended)
    expect([.touchUp(320,430)], "trackpad phase ended")
    wheel(-10, momentum: 1)
    wheel(-3, momentum: 2)
    wheel(0, momentum: 3)
    wheel(0, x: 20, phase: .began)
    wheel(0, phase: .ended)
    expect([], "ignore momentum and horizontal wheel")
    wheel(-1, phase: .began)
    wheel(-1, phase: .changed)
    wheel(-3, x: 18, phase: .changed)
    wheel(0, phase: .ended)
    expect([], "minor vertical noise cannot turn horizontal scrolling into a touch")
    wheel(-1, phase: .began)
    wheel(-1, phase: .changed)
    wheel(-1, phase: .changed)
    wheel(0, phase: .ended)
    expect([.touchDown(320,480), .touchMove(320,474), .touchUp(320,474)], "small precise deltas accumulate")
    wheel(12, phase: .began)
    wheel(0, phase: .cancelled)
    spin(0.13)
    expect([.touchDown(320,480), .touchMove(320,504), .cancelTouch], "trackpad cancel suppresses timer")
    for b in buttons {
        check(!b.isHidden && b.isEnabled && !canvas.frame.intersects(b.frame), "enabled navigation outside canvas")
        b.performClick(nil)
    }
    expect([.back, .home, .recents], "three AppKit button actions")
    drag()
    pane.goRecents()
    mouse(.leftMouseUp, 220, 190)
    expect([.cancelTouch, .recents], "navigation releases drag before switching")
    drag()
    pane.toggleCompact()
    pane.layoutSubtreeIfNeeded()
    mouse(.leftMouseUp, 220, 190)
    expect([.cancelTouch], "text panel layout change interrupts drag")
    pane.toggleCompact()
    pane.layoutSubtreeIfNeeded()
    drag()
    window.setContentSize(NSSize(width: 420, height: 480 + pane.chromeHeight))
    pane.layoutSubtreeIfNeeded()
    mouse(.leftMouseUp, 220, 190)
    expect([.cancelTouch], "viewport resize invalidates gesture coordinates")
    window.setContentSize(NSSize(width: 400, height: 480 + pane.chromeHeight))
    pane.layoutSubtreeIfNeeded()
    drag()
    _ = pane.displayPixel(image(960, 640), detail: "")
    mouse(.leftMouseUp, 220, 190)
    expect([.cancelTouch], "frame rotation invalidates gesture coordinates")
    display()
    drag()
    canvas.clear()
    expect([.cancelTouch], "frame loss releases pending contact")
    check(!pane.canControl && pane.canNavigate && buttons.allSatisfy { $0.isEnabled }, "live navigation independent of display readiness")
    for button in buttons { button.performClick(nil) }
    expect([.back, .home, .recents], "navigation works while renderer recovers")
    display()
    drag()
    pane.setPhase(.locked, message: "")
    expect([.cancelTouch], "locking releases pending contact")
    check(buttons.allSatisfy { $0.isHidden && !$0.isEnabled }, "locked navigation hidden and disabled")
    mouse(.leftMouseUp, 220, 190)
    pane.goBack()
    pane.goHome()
    pane.goRecents()
    check(!pane.displayPixel(image(), detail: ""), "ignore frames received while locked")
    expect([], "locked interaction suppressed")
    display()
    drag()
    pane.setPhase(.checking, message: "checking")
    mouse(.leftMouseUp, 220, 190)
    expect([.cancelTouch], "checking interrupts a drag and suppresses the late mouse up")
    display()
    drag()
    spin(5.6) { !actions.isEmpty }
    expect([.cancelTouch], "missing mouseUp cannot leave stuck contact")
    pane.setPhase(.idle, message: "")
    check(!window.isVisible, "window kept hidden")
    print("PASS \(passes) event sequences on synthetic BGRA, real AppKit responders and buttons")
}
runChecks()
