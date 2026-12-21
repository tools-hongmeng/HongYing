import AppKit
import CoreVideo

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

#if TESTING
extension MirrorUI {
    var panelForTesting: MirrorPane { panel }
    func menuForTesting() -> NSMenu { optionsMenu() }
}
#endif
