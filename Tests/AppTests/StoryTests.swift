import XCTVapor

@testable import App

final class StoryTests: XCTestCase {
    func testEligibility() {
        let player = Player(
            sid: "p", image: nil, team_oeid: nil, email: nil, name: "Test", number: "1",
            birthday: "", teamID: UUID(), nationality: "", position: "", eligibility: .Spielberechtigt,
            registerDate: "", identification: nil, status: true, bank: false)
        XCTAssertTrue(PulseCommunityController.canPost(player))
        for status in [PlayerEligibility.Gesperrt, .Warten, .Abgelehnt] {
            player.eligibility = status
            XCTAssertFalse(PulseCommunityController.canPost(player))
        }
        player.eligibility = .Spielberechtigt
        player.blockdate = Date.distantFuture
        XCTAssertFalse(PulseCommunityController.canPost(player))
    }

    func testMediaLimits() throws {
        for seconds in [0, 60, 61] {
            let name = seconds == 0 ? "test.jpg" : "test.mp4"
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + name)
            defer { try? FileManager.default.removeItem(at: path) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [
                "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=red:s=64x64:r=1:d=\(max(seconds,1))", path.path,
            ]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus != 127 else { throw XCTSkip("ffmpeg required") }
            let file = try File(data: ByteBuffer(bytes: Data(contentsOf: path)), filename: name)
            if seconds > 60 {
                XCTAssertThrowsError(try StoryMedia.normalize(file))
            } else {
                XCTAssertEqual(try StoryMedia.normalize(file).1, seconds == 0 ? "image" : "video")
            }
        }
    }
}
