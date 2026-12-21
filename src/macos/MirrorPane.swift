import AppKit
import CoreVideo
import Darwin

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

final class MirrorPane: NSView, NSTextFieldDelegate {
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

#if TESTING
// Provide only the controls inspected by the hidden-window tests.
extension MirrorPane {
    var statusForTesting: (title: NSTextField, icon: NSImageView, hint: NSTextField,
                           detail: NSTextField, wake: NSButton, leave: NSButton) {
        (statusTitle, statusIcon, statusHint, message, wake, leave)
    }

    var groupsForTesting: (setup: [NSView], navigation: [NSButton], text: [NSView]) {
        (setupViews, navigation, controls)
    }

    var liveForTesting: (title: NSTextField, notice: NSView, input: NSTextField, send: NSButton) {
        (deviceTitle, liveNotice, input, send)
    }
}
#endif
