import XCTest
@testable import CueVideo

/// "Picking a camera puts it on Next" is saved in the setup file and stays on unless turned off,
/// so existing setups keep the camera controls tied to Next.
final class CameraPickTests: XCTestCase {
    func decode(_ json: String) throws -> CueConfig {
        try JSONDecoder().decode(CueConfig.self, from: Data(json.utf8))
    }

    func testOnWhenMissing() throws {
        XCTAssertTrue(try decode(#"{"atemHost": "192.168.1.240"}"#).cameraPicksNext)
        XCTAssertTrue(CueConfig().cameraPicksNext)
    }

    func testOffIsRead() throws {
        XCTAssertFalse(try decode(#"{"cameraPicksNext": false}"#).cameraPicksNext)
    }

    func testSavedAndReadBack() throws {
        var c = CueConfig()
        c.cameraPicksNext = false
        let back = try JSONDecoder().decode(CueConfig.self, from: JSONEncoder().encode(c))
        XCTAssertFalse(back.cameraPicksNext)
        XCTAssertEqual(back, c)
    }
}
