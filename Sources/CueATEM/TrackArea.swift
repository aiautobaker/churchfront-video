import Foundation
import CoreGraphics

/// Where in a camera's picture auto tracking may follow someone: the picture less four
/// margins, each a share of the picture's width (left, right) or height (top, bottom).
/// Margins of 0 are the whole picture, which is how every camera starts.
///
/// The area is part of the picture, not of the stage: it moves with the camera. Someone
/// counts as inside while the middle of their outline is inside it.
public struct TrackArea: Codable, Hashable {
    public var left = 0.0
    public var right = 0.0
    public var top = 0.0
    public var bottom = 0.0

    /// The whole picture.
    public static let full = TrackArea(raw: 0, 0, 0, 0)
    /// The area is never narrower or shorter than this share of the picture.
    public static let minSize = 0.1

    public init(left: Double = 0, right: Double = 0, top: Double = 0, bottom: Double = 0) {
        self = TrackArea(raw: left, right, top, bottom).clamped()
    }

    /// As given, not clamped.
    private init(raw left: Double, _ right: Double, _ top: Double, _ bottom: Double) {
        self.left = left; self.right = right; self.top = top; self.bottom = bottom
    }

    private enum Keys: String, CodingKey { case left, right, top, bottom }

    /// Lenient, like the rest of the config file: any margin left out is 0, and values out of
    /// range are pulled back in.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(left: try c.decodeIfPresent(Double.self, forKey: .left) ?? 0,
                  right: try c.decodeIfPresent(Double.self, forKey: .right) ?? 0,
                  top: try c.decodeIfPresent(Double.self, forKey: .top) ?? 0,
                  bottom: try c.decodeIfPresent(Double.self, forKey: .bottom) ?? 0)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(left, forKey: .left)
        try c.encode(right, forKey: .right)
        try c.encode(top, forKey: .top)
        try c.encode(bottom, forKey: .bottom)
    }

    public var isFull: Bool { left == 0 && right == 0 && top == 0 && bottom == 0 }

    /// The area as a rectangle in the picture (0 to 1, origin top left).
    public var rect: CGRect {
        let w: Double = 1 - left - right
        let h: Double = 1 - top - bottom
        return CGRect(x: left, y: top, width: w, height: h)
    }

    /// Whether a point in the picture (0 to 1, origin top left) is inside. A positive `inset`
    /// asks for it to be that far inside, so someone who just stepped out has to come clearly
    /// back in before the camera follows again.
    public func contains(_ p: CGPoint, inset: Double = 0) -> Bool {
        if isFull { return true }
        let x = Double(p.x), y = Double(p.y)
        // An edge on the picture's own edge doesn't count: there's nothing beyond it to step into.
        let l = left > 0 ? left + inset : -.infinity, r = right > 0 ? 1 - right - inset : .infinity
        let t = top > 0 ? top + inset : -.infinity, b = bottom > 0 ? 1 - bottom - inset : .infinity
        return x >= l && x <= r && y >= t && y <= b
    }

    /// Every margin from 0 to the most that still leaves `minSize` of picture between it and
    /// the opposite one. Not-a-number counts as 0.
    public func clamped() -> TrackArea {
        func ok(_ v: Double) -> Double { v.isFinite ? min(1 - Self.minSize, max(0, v)) : 0 }
        var a = TrackArea(raw: ok(left), ok(right), ok(top), ok(bottom))
        let room = 1 - Self.minSize
        if a.left + a.right > room { let k = room / (a.left + a.right); a.left *= k; a.right *= k }
        if a.top + a.bottom > room { let k = room / (a.top + a.bottom); a.top *= k; a.bottom *= k }
        return a
    }
}
