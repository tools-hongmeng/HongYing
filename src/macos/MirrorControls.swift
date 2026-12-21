import AppKit

func tint(_ rgb:Int, _ opacity: CGFloat=1) -> NSColor {
    NSColor(srgbRed:CGFloat(rgb>>16&255)/255,green:CGFloat(rgb>>8&255)/255,
            blue:CGFloat(rgb&255)/255,alpha:opacity)
}
enum MirrorColor {
    static let ink = tint(0x141621)
    static let secondary = tint(0x636775)
    static let blue = tint(0x3359E7)
    static let edge = tint(0xDDE1EC)
    static let paper = tint(0xFAFAFD)
}

final class ConnectButton: NSButton {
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
final class DeviceIllustration: NSView {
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
final class MirrorTitleTools: NSView {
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

final class NavigationButton: NSButton {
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

// Brief feedback belongs near the action, away from the device title.
// It must not steal taps or scroll events from the phone underneath.
final class MirrorNotice: NSView {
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
