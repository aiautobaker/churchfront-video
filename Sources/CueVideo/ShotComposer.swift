import Foundation

// How tight a follow shot should be, worked out from the picture: how big the person really
// is, how much room their shoulders, arms and hands take, and then a zoom that goes there.

/// How big someone is in the picture, from everything that can be seen of them, as the
/// eyes-to-shoulders drop of a person standing straight (a share of the frame height).
///
/// That drop on its own is easily fooled: with the head bowed the eyes sit almost level with
/// the shoulders, so the person looked a quarter of their size and the camera kept zooming in.
enum PersonSize {
    /// Each thing that can be measured, as a share of the frame height (widths corrected for
    /// the picture's shape). Nil where it can't be seen.
    struct Cues {
        var eyesToShoulders: Double?
        var eyesToHips: Double?
        var eyesToAnkles: Double?
        /// Along the body, so leaning forward doesn't shorten it.
        var torso: Double?
        var shoulderWidth: Double?
        var faceHeight: Double?
    }

    /// Posture only ever makes a part look smaller (bowed, turned, sitting), never bigger, so
    /// the larger answers are the true ones; the very largest is passed over when there are
    /// enough, in case it's a mistake or just broad shoulders.
    static func unit(_ c: Cues) -> Double? {
        // Each part in eyes-to-shoulders drops, on people standing straight on the stage cameras.
        let sizes = [c.eyesToShoulders, c.eyesToHips.map { $0 / 3.7 }, c.eyesToAnkles.map { $0 / 7.8 },
                     c.torso.map { $0 / 2.8 }, c.shoulderWidth.map { $0 / 2.1 }, c.faceHeight]
            .compactMap { $0 }.filter { $0 > 0.008 }.sorted(by: >)
        return sizes.count >= 3 ? sizes[1] : sizes.first
    }
}

/// What the picture has shown of the followed person over the last few seconds, in degrees as
/// the camera sees them, so it means the same at any zoom.
struct ShotComposer {
    struct Look {
        var at: Date
        /// Their size (see PersonSize), degrees top to bottom.
        var unit: Double
        /// Shoulders, arms and hands, degrees side to side.
        var width: Double
    }
    private(set) var looks: [Look] = []
    /// How long to judge by: long enough to take in how they move their hands.
    static let memory = 6.0

    /// Adds one picture, taken when the camera's view was `view` degrees across.
    /// `width` is their share of the frame; `cut` means arms or shoulders run out of it.
    mutating func saw(unit: Double?, width: Double, cut: Bool, view: Double, at: Date) {
        looks.removeAll { at.timeIntervalSince($0.at) > Self.memory }
        guard let unit, view > 0 else { return }
        looks.append(Look(at: at, unit: unit * view * 9 / 16, width: (cut ? 1 : width) * view))
    }

    var ready: Bool { looks.count >= 5 }

    /// Their size in degrees: toward the larger looks, since posture only makes them look smaller.
    var unit: Double? { Self.share(looks.map(\.unit), 0.65) }

    /// The view (degrees across) that frames them with `size` (eyes to shoulders against frame
    /// height). With `room`, it's wider when they need it, so their shoulders and the hands
    /// they're using fit comfortably, up to a little wider than a waist shot.
    func view(size: Double, room: Bool) -> Double? {
        guard ready, size > 0, let unit, let width = Self.share(looks.map(\.width), 0.8) else { return nil }
        let standard = unit / size * 16 / 9
        guard room else { return standard }
        return min(max(standard, width / 0.55), standard * 1.6)
    }

    private static func share(_ v: [Double], _ p: Double) -> Double? {
        guard !v.isEmpty else { return nil }
        return v.sorted()[Int((Double(v.count - 1) * p).rounded())]
    }
}

/// Zooms to a view and holds it, calmly. It goes by the view the camera reports, not by how
/// big the person looks: the picture runs about half a second behind, so zooming until they
/// look right went well past (a close-up came in to half the view it wanted, then back out).
struct ZoomHold {
    private(set) var zooming = false
    private(set) var dir = 0
    private var wrongSince: Date?
    private var ended = Date.distantPast
    /// A size was just picked: go there now, however near it is already.
    private var asked = false

    mutating func go() { asked = true; wrongSince = nil }
    mutating func stop(_ now: Date) {
        if zooming { ended = now }
        zooming = false; wrongSince = nil
    }

    /// Zoom speed, -1 (out) to 1 (in), for going from `view` to `want` degrees across.
    /// `threshold` is how far off (log ratio) before it bothers; too tight counts sooner than
    /// too wide, since a shot that's too close is the one that looks wrong.
    mutating func speed(view: Double, want: Double, now: Date, threshold: Double, wait: Double) -> Double {
        let r = log(view / want)               // positive: too wide, zoom in
        let d = r > 0 ? 1 : -1
        if zooming {
            if abs(r) < 0.04 || d != dir { stop(now); return 0 }
        } else if asked, abs(r) > 0.06 {
            zooming = true; dir = d
        } else if r > threshold || r < -threshold * 0.5 {
            if wrongSince == nil { wrongSince = now }
            let rest = now.timeIntervalSince(ended)
            guard now.timeIntervalSince(wrongSince!) > wait, rest > 2, d == dir || rest > 5 else { return 0 }
            zooming = true; dir = d
        } else {
            wrongSince = nil
        }
        asked = false
        guard zooming else { return 0 }
        let v = min(0.45, max(0.04, abs(r) * 0.5))  // quicker when far off, easing in at the end
        return (Double(d) * v * 50).rounded() / 50
    }

    /// The view now, from the last two the camera reported: it's still changing between reads,
    /// and takes a moment to stop.
    static func viewNow(_ reads: [(at: Date, view: Double)], zooming: Bool, now: Date) -> Double? {
        guard let last = reads.last else { return nil }
        guard zooming, reads.count >= 2 else { return last.view }
        let prev = reads[reads.count - 2], dt = last.at.timeIntervalSince(prev.at)
        guard dt > 0.05, dt < 1.5, last.view > 0, prev.view > 0 else { return last.view }
        let rate = max(-1.2, min(1.2, log(last.view / prev.view) / dt))
        return last.view * exp(rate * min(0.6, now.timeIntervalSince(last.at) + 0.12))
    }
}
