import AppKit

var checked = 0
func test(_ ok: @autoclosure () -> Bool, _ name: String = #function) {
    if !ok() { fatalError("Failure \(name) at \(checked)") }
    checked += 1
}

let phone = MirrorGeometry(width: 1320, height: 2232, viewport: CGSize(width: 520,height: 558))!
test(phone.rect == CGRect(x: 95, y: 0, width: 330, height: 558))
test(phone.pixel(at: CGPoint(x: 95, y: 0)) == .init(x: 0, y: 0))
test(phone.pixel(at: CGPoint(x: 95.32, y: 0.32)) == .init(x: 1, y: 1))
test(phone.pixel(at: CGPoint(x: 424.99, y: 557.99)) == .init(x: 1319, y: 2231))
test(phone.pixel(at: CGPoint(x: 425, y: 557)) == nil)
test(phone.pixel(at: CGPoint(x: 94.9, y: 557)) == nil)
test(phone.pixel(at: CGPoint(x: 95, y: 558)) == nil)
test(phone.pixel(at: CGPoint(x: 260, y: 279)) == .init(x: 660, y: 1116))
let landscape = MirrorGeometry(width: 2232, height: 1320, viewport: CGSize(width: 558,height: 520))!
test(landscape.rect == CGRect(x: 0, y: 95, width: 558, height: 330))
test(landscape.pixel(at: CGPoint(x: 0, y: 0)) == nil)
test(landscape.pixel(at: CGPoint(x: 10, y: 95)) == .init(x: 40, y: 0))
test(landscape.pixel(at: CGPoint(x: 557.99, y: 424.99)) == .init(x: 2231, y: 1319))
test(landscape.pixel(at: CGPoint(x: 2, y: 425)) == nil)
test(MirrorGeometry(width: 0, height: 5, viewport: CGSize(width: 200,height: 200)) == nil)
test(MirrorGeometry(width: 5, height: 1, viewport: CGSize(width: 200,height: 0)) == nil)
for width in [352.0, 376.5, 411.0, 569.0] {
    for height in [550.0, 620.0, 741.25, 1095.0] {
        let geometry = MirrorGeometry(width: 1320,height: 2232,viewport: CGSize(width: width,height: height))!
        let rect = geometry.rect
        for x in stride(from: 0, to: 1320, by: 37) {
            for y in stride(from: 0, to: 2232, by: 37) {
                let point = CGPoint(x: rect.minX + (CGFloat(x) + 0.5) * rect.width / 1320,
                                    y: rect.minY + (CGFloat(y) + 0.5) * rect.height / 2232)
                test(geometry.pixel(at: point) == .init(x: x,y: y))
            }
        }
    }
}
test(phone != landscape)
test(phone != MirrorGeometry(width: 1320, height: 2232, viewport: CGSize(width: 520,height: 559)))
test(phone != MirrorGeometry(width: 660, height: 1116, viewport: CGSize(width: 520,height: 558)))
print("Passed \(checked) transform checks")

let beforeLayout = checked
for (size, compact) in [(CGSize(width: 248, height: 260), true), (CGSize(width: 352, height: 370), false),
                        (CGSize(width: 395, height: 871), true), (CGSize(width: 477, height: 894), false),
                        (CGSize(width: 1512, height: 982), true), (CGSize(width: 1920, height: 1080), false)] {
    let layout = MirrorLayout(size: size, compact: compact)
    test(layout.canvas.maxY + (compact ? 0 : 74) == layout.row.minY)
    test(layout.row.maxY == size.height)
    test(layout.canvas.height + MirrorLayout.chromeHeight(compact: compact) == size.height)
    test(!layout.canvas.intersects(layout.row))
    for i in 0..<3 {
        let button = layout.button(i)
        test(layout.row.contains(button))
        test(!button.intersects(layout.canvas))
        if i > 0 { test(layout.button(i-1).maxX < button.minX) }
    }
    test(abs(layout.button(1).midX - size.width / 2) <= 0.5)
}
print("Passed \(checked - beforeLayout) navigation layout checks")

let beforeGesture = checked
let center = CGPoint(x: 260, y: 279)
var gesture = MirrorGesture()
test(gesture.press(at: center, in: phone).isEmpty)
test(gesture.drag(to: .init(x: 261, y: 281), in: phone, at: 0).isEmpty)
test(gesture.drag(to: .init(x: 261, y: 281), in: phone, at: 0.01, final: true) == [.tap(660, 1116)])
test(gesture.deadline == nil)
test(gesture.press(at: .zero, in: phone).isEmpty)
test(gesture.drag(to: center, in: phone, at: 0.02, final: true).isEmpty)
test(gesture.press(at: center, in: phone).isEmpty)
test(gesture.drag(to: .init(x: 260, y: 275), in: phone, at: 1) == [.touchDown(660,1116), .touchMove(660,1100)])
test(gesture.drag(to: .init(x: 261, y: 270), in: phone, at: 1.001).isEmpty)
test(gesture.drag(to: .init(x: 262, y: 269), in: phone, at: 1.006).isEmpty)
test(gesture.tick(in: phone, at: 1.007).isEmpty)
test(gesture.tick(in: phone, at: 1.009) == [.touchMove(668,1076)])
test(gesture.drag(to: .init(x: 263, y: 268), in: phone, at: 1.011, final: true) ==
     [.touchMove(672,1072), .touchUp(672,1072)])
test(gesture.deadline == nil && gesture.cancel().isEmpty)

// A 1 kHz mouse produces at most 120 Move events per second. The final
// coordinate always makes it through, including a return to the origin.
test(gesture.press(at: center, in: phone).isEmpty)
var lastMoveTime = -Double.infinity
var moves = 0
for i in 0..<1000 {
    let t = 2 + Double(i) / 1000
    let point = CGPoint(x: 260, y: 274 - CGFloat(i) / 4)
    let events = gesture.drag(to: point, in: phone, at: t)
    for event in events {
        if case .touchMove = event {
            // A 1 ms input clock samples 8.333 ms boundaries at 8 or 9 ms.
            test(t - lastMoveTime >= 0.008 - 0.000001)
            lastMoveTime = t
            moves += 1
        }
    }
}
test(moves == 120)
test(gesture.drag(to: center, in: phone, at: 3, final: true) == [.touchMove(660,1116), .touchUp(660,1116)])

// Alternate early and late 120 Hz samples without relying on the timer.
// Advancing deadlines from callback arrival would lose every other update.
for hz in [120, 125] {
    test(gesture.press(at: center, in: phone).isEmpty)
    var count = 0
    for i in 0..<hz {
        let t = 10 + Double(i) / Double(hz) + (i.isMultiple(of: 2) ? 0 : 0.001)
        let events = gesture.drag(to: CGPoint(x: 260, y: 276 - i), in: phone, at: t)
        if i == 0 { test(events == [.touchDown(660,1116), .touchMove(660,1104)]) }
        for case .touchMove in events { count += 1 }
    }
    test(count >= (hz == 120 ? 120 : 115) && count <= 120)
    test(gesture.drag(to: center, in: phone, at: 11.3) == [.touchMove(660,1116)])
    test(gesture.drag(to: CGPoint(x: 260,y: 280), in: phone, at: 11.301).isEmpty)
    test(gesture.drag(to: CGPoint(x: 260,y: 281), in: phone, at: 11.302, final: true) ==
        [.touchMove(660,1124), .touchUp(660,1124)])
}

for i in 0..<5 {
    test(gesture.press(at: center, in: phone).isEmpty)
    test(gesture.drag(to: .init(x: 280, y: 279), in: phone, at: 4) == [.touchDown(660,1116), .touchMove(740,1116)])
    switch i {
    case 0: test(gesture.cancel() == [.cancelTouch])
    case 1: test(gesture.drag(to: center, in: landscape, at: 4.01, final: true) == [.cancelTouch])
    case 2: test(gesture.drag(to: .zero, in: phone, at: 4.01) == [.cancelTouch])
    case 3: test(gesture.tick(in: landscape, at: 4.01) == [.cancelTouch])
    default:
        test(gesture.tick(in: phone, at: 6).isEmpty)
        test(gesture.tick(in: phone, at: 9.1) == [.cancelTouch])
    }
    test(gesture.drag(to: center, in: phone, at: 6.01, final: true).isEmpty)
    test(gesture.cancel().isEmpty && gesture.deadline == nil)
}

func scroll(_ delta: CGFloat, _ time: Double, precise: Bool = true) -> [MirrorAction] {
    gesture.wheel(at: center, in: phone, delta: delta, precise: precise, now: time)
}
test(scroll(0, 7).isEmpty && scroll(.nan, 7).isEmpty)
test(scroll(-1, 7).isEmpty)
test(scroll(-1, 7.001).isEmpty)
test(scroll(-2, 7.002) == [.touchDown(660,1116), .touchMove(660,1100)])
test(scroll(-10, 7.003).isEmpty)
test(scroll(-8, 7.004).isEmpty)
test(gesture.tick(in: phone, at: 7.012) == [.touchMove(660,1028)])
test(scroll(2, 7.013).isEmpty)
test(gesture.endWheel(at: 7.014) == [.touchMove(660,1036), .touchUp(660,1036)])
test(gesture.endWheel(at: 7.015).isEmpty)
test(scroll(1, 8, precise: false) == [.touchDown(660,1116), .touchMove(660,1212)])
test(gesture.tick(in: phone, at: 8.05).isEmpty)
test(gesture.tick(in: phone, at: 8.06) == [.touchUp(660,1212)])
test(gesture.deadline == nil)
test(scroll(-1, 9).isEmpty && gesture.tick(in: phone, at: 9.1).isEmpty)
test(scroll(-5, 10).count == 2)
test(gesture.endWheel(at: 10.01, cancelled: true) == [.cancelTouch])
test(gesture.press(at: center, in: phone).isEmpty)
test(scroll(-10, 11).isEmpty && gesture.endWheel(at: 11.01).isEmpty)
test(gesture.drag(to: center, in: phone, at: 11.02, final: true) == [.tap(660,1116)])
test(gesture.wheel(at: CGPoint(x: 2, y: 425), in: landscape, delta: 10, precise: true, now: 12).isEmpty)
for y in [95, 120, 200, 320, 424] {
    for delta: CGFloat in [30, -30, 10000, -10000] {
        let initial = gesture.wheel(at: CGPoint(x: 200, y: y), in: landscape, delta: delta, precise: true, now: 13)
        let actions = initial + gesture.endWheel(at: 13.01)
        test(actions.count == 3)
        guard case let .touchDown(x0,y0) = actions[0], case let .touchMove(x1,y1) = actions[1] else { fatalError() }
        test(x0 == x1 && x0 == 800)
        test(actions.last == .touchUp(x1,y1))
        test(delta < 0 ? y0 > y1 : y0 < y1)
        test(min(y0, y1) >= 0 && max(y0,y1) < 1320)
        test(gesture.deadline == nil)
    }
}
print("Passed \(checked - beforeGesture) gesture checks")
import AVFoundation
var samples = MirrorSamples()
let oldCount = checked
for (width, height) in [(128, 64), (64, 128), (130,136)] {
    var pixels: CVPixelBuffer?
    test(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixels) == kCVReturnSuccess)
    for _ in 0..<50 {
        let sample = try samples.sample(for: pixels!)
        test(sample.sampleAttachments[0][.displayImmediately] as? Bool == true)
        test(sample.imageBuffer === pixels)
        test(sample.formatDescription?.matchesImageBuffer(pixels!) == true)
        test(sample.presentationTimeStamp.isValid)
    }
}
print("Passed \(checked - oldCount) media checks")
let beforeText = checked
for t in ["鸿蒙手机，您好！", " ", "1","汉","（测试）123", "Hello world.", String(repeating: "字",count: 400),String(repeating: "x",count: 1200)] where t != " " {
    test(MirrorText.valid(t))
}
for t in ["", " ", "🍊","%","a;b","A\nB", "a'b","a\u{0}",String(repeating: "字",count: 401),String(repeating: "x",count: 1201)] {
    test(!MirrorText.valid(t))
}
print("Passed \(checked - beforeText) text checks")
for detail in ["120 fps 目标 · 90 解码 · 86 显示","120 fps 目标 · 120 解码 · 120 显示","120 Hz · 120 fps 目标 · 120 解码 · 120 显示","限中英文、数字和常用标点，最多 1200 字节"] {
    let text = NSAttributedString(string: detail, attributes: [.font: NSFont.systemFont(ofSize: 11,weight: .regular)])
    print(detail, text.size().width)
}
