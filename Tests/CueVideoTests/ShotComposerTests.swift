import XCTest
@testable import CueVideo

/// How tight a follow shot is: sized from the whole person, with room for how they move.
final class ShotComposerTests: XCTestCase {
    /// Measured on the stage cameras: someone upright, and someone sitting with his head bowed,
    /// whose eyes were almost level with his shoulders.
    func testABowedHeadIsNotFarAway() {
        let upright = PersonSize.unit(.init(eyesToShoulders: 0.084, eyesToHips: 0.340, torso: 0.257, shoulderWidth: 0.192, faceHeight: 0.092))!
        XCTAssertEqual(upright, 0.092, accuracy: 0.006)
        let bowed = PersonSize.unit(.init(eyesToShoulders: 0.040, eyesToHips: 0.441, torso: 0.458, shoulderWidth: 0.400, faceHeight: 0.141))!
        XCTAssertEqual(bowed, 0.163, accuracy: 0.02)
        XCTAssertNil(PersonSize.unit(.init()))
    }

    func seen(unit: Double, width: Double, view: Double = 20, cut: Bool = false) -> ShotComposer {
        var c = ShotComposer()
        let t = Date()
        for i in 0..<30 { c.saw(unit: unit, width: width, cut: cut, view: view, at: t.addingTimeInterval(Double(i) * 0.06)) }
        return c
    }

    func testRoomForArmsWidensACloseShot() {
        let still = seen(unit: 0.1, width: 0.12), wide = seen(unit: 0.1, width: 0.30)
        let a = still.view(size: 0.29, room: true)!, b = wide.view(size: 0.29, room: true)!
        XCTAssertEqual(a, 20 * 0.1 / 0.29, accuracy: 0.01)         // nothing to make room for
        XCTAssertEqual(b, 20 * 0.30 / 0.55, accuracy: 0.01)        // their arms take 55% of the shot
        XCTAssertEqual(wide.view(size: 0.29, room: false)!, a, accuracy: 0.01)
        XCTAssertEqual(seen(unit: 0.1, width: 0.9).view(size: 0.29, room: true)!, a * 1.6, accuracy: 0.01)
    }

    /// The camera zooms about a third closer every second and reports its view four times a
    /// second. It should arrive once, near the view it wants, not go past and come back.
    func testZoomArrivesWithoutOvershooting() {
        for (from, want) in [(20.0, 10.0), (20.0, 6.5), (6.0, 11.0), (12.0, 10.5)] {
            for late in [0.1, 0.25, 0.4] {
                var view = from, zoom = ZoomHold(), reads: [(at: Date, view: Double)] = []
                var sent: [(Double, Double)] = [(0, 0)], moves = 0, v = 0.0, tightest = from, widest = from
                let t0 = Date()
                zoom.go()
                for i in 0..<400 {
                    let t = Double(i) * 0.06, now = t0.addingTimeInterval(t)
                    let acting = sent.last { $0.0 <= t - late }?.1 ?? 0
                    let step = abs(acting) * 7
                    if acting != 0 { view *= exp(-(acting > 0 ? 1.0 : -1.0) * (0.08 + step.rounded() * 0.09) * 0.06) }
                    tightest = min(tightest, view); widest = max(widest, view)
                    if i % 4 == 0 { reads.append((now, view)) }
                    guard let seen = ZoomHold.viewNow(reads, zooming: zoom.zooming, now: now) else { continue }
                    let next = zoom.speed(view: seen, want: want, now: now, threshold: 0.3, wait: 1.5)
                    if next != v { if v == 0 { moves += 1 }; v = next; sent.append((t, v)) }
                }
                XCTAssertEqual(view / want, 1, accuracy: 0.12, "\(from) to \(want), \(late) s late")
                XCTAssertEqual(moves, 1, "\(from) to \(want), \(late) s late")
                if want < from { XCTAssertGreaterThan(tightest, want * 0.88) } else { XCTAssertLessThan(widest, want * 1.12) }
            }
        }
    }
}
