// Run the real session timer with a hidden window and an in-memory video source.
import AppKit
import CoreVideo
import QuartzCore

private extension Data {
    // Encode expected lengths independently of the production packet writer.
    mutating func appendLength(_ count: Int) {
        var length = UInt32(count).bigEndian
        Swift.withUnsafeBytes(of: &length) { append(contentsOf: $0) }
    }
}

extension MirrorApp {
    func checkFramePause() {
        let ui=MirrorUI(address:"")
        ui.onAction={ [weak self] event in self?.action(event) }
        ui.pending("离线测试")
        let s=Session("offline",frameRate:ui.frameRate)
        precondition(s.frameRate == .standard && s.detail.contains("50 fps"))
        attachForTesting(s, to: ui)
        // An in-progress HDC authorization must not expire on the video deadline.
        s.started=now()-70
        tick()
        precondition(sessionForTesting===s && !s.closed && s.awaitingAuthorization)
        s.started=now()
        s.awaitingAuthorization=false
        print("PASS pairing and video startup have independent deadlines")
        // Simulate an established link. Skip first-frame address persistence.
        s.width=640
        s.height=960
        func submit(_ shade:Int32) {
            var buffer:CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil,640,960,kCVPixelFormatType_32BGRA,nil,&buffer)==kCVReturnSuccess)
            let frame=buffer!
            CVPixelBufferLockBaseAddress(frame,[])
            memset(CVPixelBufferGetBaseAddress(frame)!,shade,CVPixelBufferGetDataSize(frame))
            CVPixelBufferUnlockBaseAddress(frame,[])
            let ticket=s.frames.put(frame)!
            drawForTesting(s,ticket)
            let deadline=now()+2
            while !ui.canControl && now()<deadline {
                CATransaction.flush()
                RunLoop.main.run(until:Date(timeIntervalSinceNow:0.01))
            }
            precondition(ui.canControl && now()-s.lastVisible<3)
        }
        // Requeue only the most recent frame and never extend its lifetime or carry
        // it across a lock boundary. No renderer or real time dependency here.
        let latest=Latest()
        func pixels() -> CVPixelBuffer {
            var image: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil,32,32,kCVPixelFormatType_32BGRA,nil,&image)==kCVReturnSuccess)
            return image!
        }
        let first=pixels(), second=pixels()
        let ticket=latest.put(first)!
        let (_,stamp)=latest.take(ticket)
        precondition(latest.retry(first,time:stamp,ticket:ticket))
        let (retry,original)=latest.take(ticket)
        precondition(retry === first && original==stamp)
        precondition(latest.put(second)==ticket)
        precondition(!latest.retry(first,time:stamp,ticket:ticket))
        precondition(latest.take(ticket).0 === second)
        precondition(latest.retry(first,time:stamp,ticket:ticket))
        precondition(latest.put(second)==nil && latest.take(ticket).0 === second)
        precondition(latest.rates().1==3)
        latest.clear()
        precondition(!latest.retry(first,time:stamp,ticket:ticket))
        let next=latest.put(second)!
        precondition(latest.take(ticket).0==nil && latest.take(next).0 === second)
        print("PASS renderer retry keeps a single fresh picture, respects new frames and lock boundaries")
        var expected=Data()
        func expect(_ event:MirrorAction, _ code:UInt8, _ payload:Data=Data()) {
            action(event)
            expected.append(code)
            expected.appendLength(payload.count)
            expected.append(payload)
        }
        // Navigation is unavailable until the first video frame.
        action(.home)
        submit(0x55)
        for age in [4.0, 11, 65, 121, 3600] {
            s.lastVisible=now()-age
            s.started=s.lastVisible-1
            tick()
            precondition(sessionForTesting===s && !s.closed, "quiet screen dropped the connection")
            // No new frame or receipt is required between these actions.
            expect(.home,4)
            expect(.recents,10)
            expect(.back,3)
            for i in 0..<3 { expect(.tap(11+i,22),1,s.point(11+i,22)) }
            expect(.touchDown(33,44),11,s.point(33,44))
            expect(.touchMove(33,34),12,s.point(33,34))
            expect(.touchUp(33,24),13,s.point(33,24))
            expect(.text("test"),5,Data("test".utf8))
            precondition(!s.touching)
        }
        // One receipt without a subsequent frame cannot lock out the next action.
        s.lastReceipt=now()
        expect(.recents,10)
        expect(.tap(22,33),1,s.point(22,33))
        let reader=DispatchGroup()
        DispatchQueue.global().async(group:reader) { self.readForTesting(s) }
        func status(_ code:UInt8, _ text:String) {
            var packet=Data([code])
            packet.appendLength(text.utf8.count)
            packet.append(contentsOf:text.utf8)
            try! s.output.fileHandleForWriting.write(contentsOf:packet)
        }
        func waitFor(_ test:() -> Bool) {
            let deadline=now()+2
            while !test() && now()<deadline {
                RunLoop.main.run(until:Date(timeIntervalSinceNow:0.005))
            }
            precondition(test())
        }
        status(8,"网络延迟")
        status(2,"迟到的进度")
        waitFor { s.paused && !ui.canWake && !ui.canControl }
        action(.wake)
        action(.recents)
        s.started=now()-3600
        tick()
        precondition(sessionForTesting===s && s.width==0 && !s.closed)
        status(7,"连接已恢复")
        waitFor { !s.paused && !ui.canNavigate }
        precondition(!s.awaitingAuthorization && now()-s.started<3)
        s.width=640;s.height=960
        submit(0x77)
        expect(.home,4)
        status(6,"确认锁屏")
        waitFor { s.paused && ui.canWake && !ui.canControl }
        s.started=now()-3600
        tick()
        precondition(sessionForTesting===s && !s.closed, "waiting for unlock should keep the session")
        action(.recents)
        action(.home)
        action(.tap(11,22))
        action(.touchDown(33,44))
        action(.text("test"))
        precondition(!s.touching)
        status(7,"解锁")
        waitFor { !s.paused }
        s.width=640;s.height=960
        submit(0x88)
        s.recovering=true
        expect(.home,4)
        submit(0x99)
        expect(.tap(55,66),1,s.point(55,66))
        s.stop()
        try! s.output.fileHandleForWriting.close()
        precondition(reader.wait(timeout:.now()+2) == .success)
        let data=s.input.fileHandleForReading.readDataToEndOfFile()
        precondition(data==expected, "input was lost, delayed, reordered or sent while locked")
        print("PASS idle controls, delayed connection check, locked input suppression and recovery through the real session pipe")
    }
}
_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)
let controller=MirrorApp()
controller.checkFramePause()
