import XCTest
@testable import CueVideo

/// Small tilt corrections on a camera that can't tilt slowly (PTZOptics: 1.66 degrees a second).
final class TiltNudgeTests: XCTestCase {
    let slowest = 1.66, frame = 8.6   // a waist shot, degrees top to bottom

    func testSmallErrorsHold() {
        XCTAssertEqual(TiltNudge.direction(left: 0.4, frame: frame, dead: 0.05, slowest: slowest, going: 0), 0)
        XCTAssertEqual(TiltNudge.direction(left: 1.0, frame: frame, dead: 0.05, slowest: slowest, going: 0), 1)
        XCTAssertEqual(TiltNudge.direction(left: -1.0, frame: frame, dead: 0.05, slowest: slowest, going: 0), -1)
    }

    func testOnlyMovesThePictureCantShowYetAreCounted() {
        let now = Date()
        let sent = [(at: now.addingTimeInterval(-2), speed: 1.66), (at: now.addingTimeInterval(-0.2), speed: 0.0)]
        XCTAssertEqual(TiltNudge.unseen(sent, now: now, delay: 0.45), 1.66 * 0.25, accuracy: 0.001)
    }

    /// One nudge lands near the mark and stays there, even when the picture is later or
    /// earlier than the tracker thinks.
    func testOneNudgeSettlesWithoutHunting() {
        for lag in [0.3, 0.45, 0.6] {
            let t0 = Date()
            var cam = 0.0, speed = 0.0, going = 0, starts = 0
            var path = [cam], sent: [(at: Date, speed: Double)] = []
            for i in 1...200 {
                let now = t0.addingTimeInterval(Double(i) * 0.06)
                cam += speed * 0.06
                path.append(cam)
                let shown = path[max(0, i - Int(lag / 0.06))]
                let left = 1.2 - shown - TiltNudge.unseen(sent, now: now, delay: 0.45)
                let next = TiltNudge.direction(left: left, frame: frame, dead: 0.05, slowest: slowest, going: going)
                if next != 0, going == 0 { starts += 1 }
                going = next
                let v = Double(going) * slowest
                if v != speed { speed = v; sent.append((now, v)) }
            }
            XCTAssertEqual(cam, 1.2, accuracy: 0.5, "lag \(lag)")
            XCTAssertEqual(starts, 1, "lag \(lag)")
        }
    }
}
