import XCTest
import CoreGraphics
@testable import CueATEM

/// Where auto tracking may follow someone in a camera's picture, and how it's kept in the config file.
final class TrackAreaTests: XCTestCase {
    func testWholePictureByDefault() {
        XCTAssertTrue(TrackArea.full.isFull)
        XCTAssertTrue(TrackArea.full.contains(CGPoint(x: 0, y: 0)))
        XCTAssertTrue(TrackArea.full.contains(CGPoint(x: 1, y: 1)))
        XCTAssertNil(PTZCamera().trackArea)
        XCTAssertTrue(PTZCamera().area.isFull)
    }

    func testMargins() {
        let a = TrackArea(left: 0.2, right: 0.1, top: 0.15, bottom: 0.05)
        XCTAssertTrue(a.contains(CGPoint(x: 0.5, y: 0.5)))
        XCTAssertFalse(a.contains(CGPoint(x: 0.1, y: 0.5)))
        XCTAssertFalse(a.contains(CGPoint(x: 0.95, y: 0.5)))
        XCTAssertFalse(a.contains(CGPoint(x: 0.5, y: 0.1)))
        XCTAssertFalse(a.contains(CGPoint(x: 0.5, y: 0.97)))
        XCTAssertEqual(a.rect.minX, 0.2, accuracy: 1e-9)
        XCTAssertEqual(a.rect.width, 0.7, accuracy: 1e-9)
        XCTAssertEqual(a.rect.minY, 0.15, accuracy: 1e-9)
        XCTAssertEqual(a.rect.height, 0.8, accuracy: 1e-9)
    }

    /// Someone who stepped out has to come clearly back in; a margin of 0 never cuts them off.
    func testInset() {
        let a = TrackArea(left: 0.2)
        XCTAssertTrue(a.contains(CGPoint(x: 0.21, y: 0.5)))
        XCTAssertFalse(a.contains(CGPoint(x: 0.21, y: 0.5), inset: 0.03))
        XCTAssertTrue(a.contains(CGPoint(x: 0.99, y: 0.01), inset: 0.03))
    }

    func testClamped() {
        let a = TrackArea(left: 0.8, right: 0.8, top: -1, bottom: .nan)
        XCTAssertLessThanOrEqual(a.left + a.right, 1 - TrackArea.minSize + 1e-9)
        XCTAssertEqual(a.left, a.right, accuracy: 1e-9)
        XCTAssertEqual(a.top, 0)
        XCTAssertEqual(a.bottom, 0)
    }

    func testConfigFile() throws {
        let a = TrackArea(left: 0.2, right: 0.1, top: 0.15, bottom: 0.05)
        var cam = PTZCamera(); cam.host = "10.0.0.5"; cam.trackArea = a
        let back = try JSONDecoder().decode(PTZCamera.self, from: JSONEncoder().encode(cam))
        XCTAssertEqual(back.trackArea, a)

        // No area: nothing written, so existing config files don't change.
        var plain = PTZCamera(); plain.host = "10.0.0.6"
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("trackArea"))

        func read(_ json: String) throws -> PTZCamera { try JSONDecoder().decode(PTZCamera.self, from: Data(json.utf8)) }
        XCTAssertNil(try read(#"{"host":"x"}"#).trackArea)
        XCTAssertEqual(try read(#"{"host":"x","trackArea":{"left":0.25}}"#).trackArea, TrackArea(left: 0.25))
        XCTAssertNil(try read(#"{"host":"x","trackArea":{"left":0,"right":0}}"#).trackArea)
        let wild = try read(#"{"host":"x","trackArea":{"left":5,"right":5}}"#).area
        XCTAssertLessThanOrEqual(wild.left + wild.right, 1 - TrackArea.minSize + 1e-9)
    }
}
