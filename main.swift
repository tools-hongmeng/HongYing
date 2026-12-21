import AppKit
import CoreVideo
import Foundation

private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

private extension Data {
    mutating func integer(_ n:Int) {
        var value = UInt32(clamping: n).bigEndian
        Swift.withUnsafeBytes(of:&value) { append(contentsOf:$0) }
    }
}

// A single waiting frame keeps the UI responsive if WindowServer runs slower than the phone.
final class Latest {
    private let lock = NSLock()
    private var pixels: CVPixelBuffer?
    private var time: Double = 0
    private var decoded = 0
    private var received = 0
    private var generation=0
    func packet() { lock.withLock { received += 1 } }
    func put(_ p: CVPixelBuffer) -> Int? {
        lock.withLock {
            let schedule = pixels == nil
            pixels = p
            time = now()
            decoded += 1
            return schedule ? generation : nil
        }
    }
    func clear() {
        lock.withLock { generation+=1; pixels=nil; decoded=0; received=0 }
    }
    func take(_ ticket:Int) -> (CVPixelBuffer?,Double) {
        lock.withLock {
            guard generation==ticket else {return (nil,0)}
            defer {pixels=nil}
            return (pixels,time)
        }
    }
    // If the renderer was busy, keep the final picture of a swipe in the
    // same single slot. A newer picture or a lock always wins.
    func retry(_ frame:CVPixelBuffer, time:Double, ticket:Int) -> Bool {
        lock.withLock {
            guard generation==ticket, pixels==nil else {return false}
            pixels=frame
            self.time=time
            return true
        }
    }
    func rates() -> (Int,Int) {
        lock.withLock { defer { decoded = 0; received = 0 }; return (received,decoded) }
    }
}

final class Session {
    let address:String
    let frameRate:MirrorFrameRate
    let task=Process()
    let input=Pipe(), output=Pipe()
    let frames=Latest()
    // HDC already bounds pairing and authorization. Start the video deadline
    // only after the screen monitor has confirmed that capture can begin.
    var started=now()
    var awaitingAuthorization=true
    var paused=false
    var sampleTime=now()
    var total=0, dropped=0, width=0, height=0
    var lastVisible:Double=0, lastReceipt:Double=0, lastIDR:Double=0
    var detail:String
    var recovering=false, metricsPending=false
    private(set) var touching=false
    var metricsTime:Double=0
    var closed=false
    init(_ address:String, frameRate:MirrorFrameRate) {
        self.address=address
        self.frameRate=frameRate
        detail="H.264 · 目标 \(frameRate.rawValue) fps"
    }
    func write(_ code:UInt8, _ data:Data = Data()) throws {
        var packet=Data([code])
        packet.integer(data.count)
        packet.append(data)
        try input.fileHandleForWriting.write(contentsOf:packet)
    }
    func point(_ x:Int, _ y:Int) -> Data {
        var data=Data()
        for n in [width,height,x,y] {data.integer(n)}
        return data
    }
    // Each contact has an explicit end. Video timing never gates input.
    func beginTouch(_ x:Int, _ y:Int) throws {
        try cancelTouch()
        try write(11,point(x,y))
        touching=true
    }
    func moveTouch(_ x:Int, _ y:Int, release:Bool) throws {
        guard touching else {return}
        try write(release ? 13 : 12,point(x,y))
        if release {touching=false}
    }
    func cancelTouch() throws {
        guard touching else {return}
        touching=false
        try write(14)
    }
    func stop() {
        guard !closed else {return}
        try? cancelTouch()
        closed=true
        try? input.fileHandleForWriting.close()
    }
}

final class MirrorApp: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var ui: MirrorUI!
    private var active: Session?
    private var clock: Timer?
    private var dataDirectory = URL.applicationSupportDirectory.appending(path:"HongYing",directoryHint:.isDirectory)
    private var lastAddress:URL { dataDirectory.appendingPathComponent("last-address") }
    private var retiring:[Process]=[]
    private var terminating=false

    func applicationDidFinishLaunching(_ notification:Notification){
        buildMenu()
        let last = (try? String(contentsOf:lastAddress, encoding:.utf8)) ?? ""
        ui=MirrorUI(address:last.trimmingCharacters(in:.whitespacesAndNewlines))
        ui.onAction={ [weak self] event in self?.action(event) }
        ui.show()
        let timer=Timer(timeInterval:1,repeats:true) { [weak self] _ in self?.tick() }
        clock=timer
        RunLoop.main.add(timer,forMode:.common)
        for name in [NSWorkspace.willSleepNotification,NSWorkspace.screensDidSleepNotification,NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self,selector:#selector(sleepNow),name:name,object:nil)
        }
    }

    func buildMenu(){
        let bar=NSMenu()
        func menu(_ title:String,_ items:[(String,Selector,String)], target: AnyObject? = nil) {
            let item=NSMenuItem()
            bar.addItem(item)
            let submenu=NSMenu(title:title)
            item.submenu=submenu
            for (title,sel,key) in items {submenu.addItem(withTitle:title,action:sel,keyEquivalent:key).target=target}
        }
        menu("鸿映",[("隐藏 鸿映",#selector(NSApplication.hide(_:)),"h"),("退出 鸿映",#selector(NSApplication.terminate(_:)),"q")])
        menu("编辑",[("撤销",Selector(("undo:")),"z"),("剪切",#selector(NSText.cut(_:)),"x"),("拷贝",#selector(NSText.copy(_:)),"c"),("粘贴",#selector(NSText.paste(_:)),"v"),("全选",#selector(NSText.selectAll(_:)),"a")])
        menu("投屏",[
            ("简洁窗口", #selector(compact), "1"),
            ("窗口置顶", #selector(pin), "2"),
            ("还原手机比例", #selector(fit), "0"),
            ("返回", #selector(back), "["),
            ("手机桌面", #selector(home), "d"),
            ("最近任务", #selector(recents), "3"),
            ("唤醒手机", #selector(wakePhone), ""),
            ("断开连接", #selector(disconnect), "k")
        ], target:self)
        menu("窗口",[("最小化",#selector(NSWindow.performMiniaturize(_:)),"m"),("关闭",#selector(NSWindow.performClose(_:)),"w")])
        NSApp.mainMenu=bar
    }
    @objc private func compact() { ui.toggleCompact() }
    @objc private func pin() { ui.togglePinned() }
    @objc private func fit() { ui.fitPhone() }
    @objc private func back() { action(.back) }
    @objc private func home() { action(.home) }
    @objc private func recents() { action(.recents) }
    @objc private func wakePhone() { action(.wake) }
    @objc private func disconnect() { action(.disconnect) }
    func validateMenuItem(_ item:NSMenuItem) -> Bool {
        if item.action == #selector(disconnect) {return active != nil}
        if item.action == #selector(wakePhone) {return active != nil && ui.canWake}
        guard let ui, let s=active, s.width>0 else {item.state = .off;return false}
        if item.action == #selector(compact) {item.state = ui.isCompact ? .on : .off}
        if item.action == #selector(pin) {item.state = ui.isPinned ? .on : .off}
        if item.action == #selector(home) || item.action == #selector(back) || item.action == #selector(recents) {return !s.paused && ui.canNavigate}
        return true
    }
    @objc private func sleepNow(){ if active != nil { end("Mac 已休眠或切换用户，请重新连接") } }

    func action(_ event:MirrorAction){
        switch event {
        case .connect(let address): connect(address);return
        case .disconnect: end("连接已断开");return
        case .quit: NSApp.terminate(nil);return
        case .wake:
            guard let s=active, ui.canWake else{return}
            ui.cancelGesture()
            do {try s.cancelTouch(); try s.write(8); ui.notice("已请求唤醒，请在手机上完成验证")}
            catch {end("无线连接已断开")}
            return
        case .cancelTouch:
            do {try active?.cancelTouch()} catch {end("控制通道已关闭")}
            return
        case .touchMove, .touchUp:
            guard let s=active, s.touching else {return}
            do {
                guard !s.paused, ui.canControl else {
                    try s.cancelTouch()
                    ui.cancelGesture()
                    return
                }
                if case .touchMove(let x,let y)=event {
                    try s.moveTouch(x,y,release:false)
                } else if case .touchUp(let x,let y)=event {
                    try s.moveTouch(x,y,release:true)
                }
            } catch {end("控制通道已关闭")}
            return
        case .back, .home, .recents, .text:
            // Keyboard shortcuts can arrive before a mouse press becomes a drag.
            ui.cancelGesture()
        default:break
        }
        guard let s=active, !s.paused, s.width>0, ui.canNavigate else {return}
        // A still picture is valid for input. Only coordinates and text need
        // a displayed surface. Navigation continues during renderer recovery.
        guard event.isNavigation || ui.canControl else {
            if case .touchDown=event {ui.cancelGesture()}
            return
        }
        var body=Data()
        let code:UInt8
        switch event {
        case .tap(let x,let y):code=1;body=s.point(x,y)
        case .touchDown(let x,let y):
            do {try s.beginTouch(x,y)} catch {end("控制通道已关闭")}
            return
        case .back:code=3
        case .home:code=4
        case .recents:code=10
        case .text(let text):
            guard MirrorText.valid(text) else {ui.notice("请检查文字内容与长度");return}
            code=5;body=Data(text.utf8)
        default:return
        }
        do { try s.cancelTouch();try s.write(code,body) }catch{ end("控制通道已关闭") }
    }
    func connect(_ address:String){
        guard active==nil else{return}
        retiring.removeAll{!$0.isRunning}
        guard retiring.isEmpty else{ui.disconnected("上次会话正在释放，稍后请再点连接");return}
        let s=Session(address,frameRate:ui.frameRate)
        let bundle=Bundle.main.bundleURL
        let core=bundle.appendingPathComponent("Contents/MacOS/MirrorCore")
        let resources=bundle.appendingPathComponent("Contents/Resources")
        let files=FileManager.default
        guard ["runtime/hdc","runtime/jre/bin/java"].allSatisfy({ files.isExecutableFile(atPath:resources.appendingPathComponent($0).path) }),
              ["classes/Stream.class","runtime/libusb_shared.dylib","runtime/hosScrcpy-1.0.18-beta.jar"].allSatisfy({ files.isReadableFile(atPath:resources.appendingPathComponent($0).path) }) else {
            ui.disconnected("投屏组件不完整，请重新构建应用");return
        }
        do {
            try files.createDirectory(at:dataDirectory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try files.setAttributes([.posixPermissions:0o700],ofItemAtPath:dataDirectory.path)
        } catch {
            ui.disconnected("无法创建本机应用数据目录");return
        }
        s.task.executableURL=core
        s.task.arguments=[address,dataDirectory.path,resources.path,String(s.frameRate.rawValue)]
        s.task.standardInput=s.input
        s.task.standardOutput=s.output
        s.task.standardError=FileHandle.nullDevice
        active=s
        ui.pending("正在通过 Wi-Fi 连接手机…")
        do{ try s.task.run() }catch{ active=nil;ui.disconnected("本机连接程序无法启动");return }
        DispatchQueue.global(qos:.userInteractive).async { [weak self] in self?.readStream(s) }
    }
    private func readStream(_ s:Session){
        let stream=s.output.fileHandleForReading
        let decoder=VideoDecoder(onPixel:{ [weak self] frame in
            if let ticket=s.frames.put(frame) {
                DispatchQueue.main.async { [weak self] in self?.draw(s,ticket) }
            }
        },onError:{ [weak self] message in
            DispatchQueue.main.async { [weak self] in
                guard let self,self.active===s else{return}
                guard !s.paused else{return}
                s.recovering=true
                self.ui.cancelGesture()
                if now()-s.lastIDR>1 {
                    s.lastIDR=now()
                    try? s.write(6)
                    self.ui.notice(message)
                }
            }
        })
        while true {
            let head=stream.readData(ofLength:5)
            if head.count != 5 {break}
            let size=head.dropFirst().reduce(0){$0*256+Int($1)}
            guard size>0,size<=16*1024*1024 else {break}
            let data=stream.readData(ofLength:size)
            guard data.count==size else{break}
            if head[0]==1 {
                s.frames.packet()
                decoder.consume(data)
            } else {
                let code=head[0]
                let received=now()
                if code==6 || code==8 {
                    decoder.resetForUnlock()
                    s.frames.clear()
                }
                let text=String(decoding:data,as:UTF8.self)
                DispatchQueue.main.async { [weak self] in
                    guard let self,self.active===s else{return}
                    switch code {
                    case 2: if !s.paused && s.width==0 { self.ui.pending(text) }
                    case 3: self.end(text)
                    case 4: self.ui.notice(text)
                    case 9: self.ui.setMarketName(text)
                    case 5:
                        // Receipts are only a hint for refreshing the picture.
                        if !s.paused {s.lastReceipt=received}
                    case 6,8:
                        s.paused=true
                        self.ui.cancelGesture()
                        try? s.cancelTouch()
                        s.width=0;s.height=0;s.lastVisible=0;s.lastReceipt=0
                        s.total=0;s.dropped=0;s.metricsTime=0
                        if code==6 { self.ui.locked(text) } else { self.ui.checking(text) }
                    case 7:
                        guard s.paused || s.width==0 else{return}
                        s.paused=false
                        s.awaitingAuthorization=false
                        s.started=now()
                        s.lastReceipt=0
                        self.ui.pending(text)
                    default: self.end("收到无效的会话消息")
                    }
                }
            }
        }
        decoder.close()
        try? stream.close()
        DispatchQueue.main.async { [weak self] in
            guard let self,self.active===s else{return}
            self.end("投屏已结束，请检查手机后重新连接")
        }
    }
    private func draw(_ s:Session,_ ticket:Int){
        let (pixel,time)=s.frames.take(ticket)
        guard active===s, !s.paused, let frame=pixel,now()-time<0.5 else{return}
        guard ui.displayPixel(frame,detail:s.detail) else {
            if !ui.canControl {
                s.recovering=true
                ui.cancelGesture()
            } else if now()-time < 0.020, s.frames.retry(frame,time:time,ticket:ticket) {
                // Retry for at most one 50 fps interval without holding the main thread.
                DispatchQueue.main.asyncAfter(deadline:.now() + .milliseconds(4)) { [weak self] in
                    self?.draw(s,ticket)
                }
            }
            return
        }
        if s.width==0 {
            try? s.address.write(to:lastAddress,atomically:true,encoding:.utf8)
            try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:lastAddress.path)
            s.sampleTime=now()
        }
        if s.width>0 && (s.width != CVPixelBufferGetWidth(frame) || s.height != CVPixelBufferGetHeight(frame)) {
            ui.cancelGesture()
            try? s.cancelTouch()
            try? s.write(9)
        }
        s.width=CVPixelBufferGetWidth(frame)
        s.height=CVPixelBufferGetHeight(frame)
        s.lastVisible=time
        s.recovering=false
    }
    func tick(){
        retiring.removeAll{!$0.isRunning}
        guard let s=active else{return}
        if s.paused {return}
        if s.awaitingAuthorization && s.width==0 {
            // Bounds the whole startup if a helper stops responding before RESUME.
            if now()-s.started>135 {end("连接或授权超时，请检查无线调试后重连")}
            return
        }
        let waitingAfterAction = s.lastVisible<s.lastReceipt && now()-s.lastReceipt>0.25
        if (s.recovering || s.width==0 || waitingAfterAction) && now()-s.started>2 && now()-s.lastIDR>1.5 {
            try? s.write(6)
            s.lastIDR=now()
        }
        if s.width==0 {
            if now()-s.started>65 {end("未收到视频首帧，请检查无线调试后重连")}
            return
        }
        let elapsed=now()-s.sampleTime
        guard elapsed>=0.7 else{return}
        s.sampleTime=now()
        let (_,decoded)=s.frames.rates()
        let decoding=Int((Double(decoded)/elapsed).rounded())
        let maximum=ui.maximumFPS
        let rates="目标 \(s.frameRate.rawValue) · 解码 \(decoding)"
        s.detail="\(rates) fps · 屏幕上限 \(maximum) Hz"
        guard !s.metricsPending else { return }
        s.metricsPending=true
        ui.metrics { [weak self] total,dropped in
            guard let self,self.active===s else{return}
            s.metricsPending=false
            let t=now()
            let window=t-s.metricsTime
            if s.metricsTime>0, window>0, s.total>0, s.dropped>=0, total>=s.total, dropped>=s.dropped {
                let rendered=(total-s.total)-(dropped-s.dropped)
                if rendered>=0 {
                    let rate=Int((Double(rendered)/window).rounded())
                    s.detail="\(rates) · 提交 \(rate) fps · 上限 \(maximum) Hz"
                }
            }
            s.metricsTime=t;s.total=total;s.dropped=dropped
        }
    }
    func end(_ message:String){
        guard let s=active else {return}
        active=nil
        ui.cancelGesture()
        s.stop()
        retiring.append(s.task)
        ui.disconnected(message)
    }
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply{
        if terminating {return .terminateLater}
        end("正在断开…")
        let processes=retiring.filter{$0.isRunning}
        if processes.isEmpty{return .terminateNow}
        terminating=true
        DispatchQueue.global().async {
            for p in processes {p.waitUntilExit()}
            RunLoop.main.perform(inModes:[.modalPanel, .default]) {
                sender.reply(toApplicationShouldTerminate:true)
            }
        }
        return .terminateLater
    }
}
signal(SIGPIPE,SIG_IGN)
let app=NSApplication.shared
let delegate=MirrorApp()
app.delegate=delegate
app.setActivationPolicy(.regular)
app.run()
