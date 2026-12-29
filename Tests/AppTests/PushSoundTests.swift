@testable import App
import XCTest

final class PushSoundTests: XCTestCase {
    func testRouting() {
        for reason in ["goal", "gameStarted", "gameEnded", "yellowCard", nil] {
            for supported in [true, false] {
                let muted = PushSound.select(muted: true, supported: supported, reason: reason)
                XCTAssertNil(muted.file)
                XCTAssertEqual(muted.channel, "silent_v1")
                XCTAssertNil(muted.payload(["appSound": "goal"])["appSound"])
            }
            let sound = PushSound.select(muted: false, supported: true, reason: reason)
            let name = reason == "goal" ? "goal" : "whistle"
            XCTAssertEqual(sound.file, name + ".wav")
            XCTAssertEqual(sound.channel, name + "_v1")
            XCTAssertEqual(sound.payload(["path": "/"])["appSound"], name)
            XCTAssertEqual(PushSound.select(muted: false, supported: false, reason: reason), .legacy)
        }
    }
}
