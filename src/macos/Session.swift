import CoreVideo
import Foundation

func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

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
