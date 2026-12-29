import CoreGraphics

/// Each accepted press owns one release, even if the contact ends outside the video.
struct Contact {
    typealias Point = (Double, Double)
    private var last: Point?
    var active: Bool { last != nil }

    mutating func begin(_ point: Point?) -> Point? {
        guard last == nil, let point else { return nil }
        last = point
        return point
    }

    mutating func move(_ point: Point?) -> Point? {
        guard active, let point else { return nil }
        last = point
        return point
    }

    mutating func end(_ point: Point? = nil) -> Point? {
        guard let previous = last else { return nil }
        last = nil
        return point ?? previous
    }

    static func normalize(_ point: CGPoint, in frame: CGRect) -> Point? {
        guard frame.width > 0, frame.height > 0,
              frame.insetBy(dx: -8, dy: -8).contains(point) else { return nil }
        let x = min(max((point.x - frame.minX) / frame.width, 0), 1)
        let y = min(max((point.y - frame.minY) / frame.height, 0), 1)
        return (Double(x), Double(y))
    }
}
