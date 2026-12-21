import CoreGraphics
import Foundation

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
