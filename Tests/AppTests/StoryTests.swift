import XCTVapor
import MongoKitten

@testable import App

final class StoryTests: XCTestCase {
    func testAdminPublisherRequiresContentPermissionAndExplicitTeam() throws {
        let team = UUID()
        let user = User()
        user.permissions = [.contentManage]
        for type in [UserType.team, .manager, .player, .referee] {
            user.type = type
            XCTAssertThrowsError(try PulseCommunityController.requireAdminPublisher(user, team: team, selected: team.uuidString))
        }
        user.type = .admin
        XCTAssertThrowsError(try PulseCommunityController.requireAdminPublisher(user, team: team, selected: nil))
        XCTAssertThrowsError(try PulseCommunityController.requireAdminPublisher(user, team: team, selected: UUID().uuidString))
        try PulseCommunityController.requireAdminPublisher(user, team: team, selected: team.uuidString)
        user.permissions = [.teamsUpdate]
        XCTAssertThrowsError(try PulseCommunityController.requireAdminPublisher(user, team: team, selected: team.uuidString))
    }

    func testStoryTags() throws {
        let player = StoryTag(id: UUID(), name: "Player", image: nil)
        let id = player.id.uuidString
        XCTAssertEqual(try StoryTag.resolve(id + "," + id, roster: [player]).map(\.id), [player.id])
        XCTAssertThrowsError(try StoryTag.resolve(id, roster: []))
        XCTAssertThrowsError(try StoryTag.resolve("bad", roster: [player]))
        XCTAssertTrue(try StoryTag.resolve(nil, roster: []).isEmpty)
    }

    func testPublicTagsAndProtectedPreview() throws {
        var story = PulseStory(id: "post", teamId: UUID(), teamName: "Club", teamLogo: "", url: "private",
            type: "video", caption: "", at: Date(), expires: Date(), removed: false)
        XCTAssertNil(PulseCommunityController.StoryPublic(story).thumbnail)
        story.tags = [StoryTag(id: UUID(), name: "Player", image: nil)]
        story.thumbnail = "private-preview"
        story.uploadId = UUID()
        let stored = try BSONEncoder().encode(story)
        XCTAssertEqual(stored["uploadId"] as? String, story.uploadId?.uuidString)
        let feed = PulseCommunityController.StoryPublic(story)
        XCTAssertEqual(feed.tags.first?.id, story.tags?.first?.id)
        XCTAssertEqual(feed.thumbnail, feed.url + "?thumbnail=1")
        let archived = PulseCommunityController.StoryPublic(story, access: "owner")
        XCTAssertEqual(archived.thumbnail, archived.url + "&thumbnail=1")
    }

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

    func testPrivateUploader() {
        var story = PulseStory(id: "post", teamId: UUID(), teamName: "Club", teamLogo: "", url: "private",
            type: "image", caption: "", at: Date(), expires: Date(), removed: false)
        XCTAssertEqual(PulseCommunityController.StoryPublic(story, access: "owner").uploaderKind, "team")
        story.playerId = UUID()
        story.playerName = "Player"
        story.playerImage = "portrait"
        let member = PulseCommunityController.StoryPublic(story, access: "owner")
        XCTAssertEqual(member.uploaderKind, "player")
        XCTAssertEqual(member.playerName, "Player")
        XCTAssertEqual(member.playerImage, "portrait")
        let feed = PulseCommunityController.StoryPublic(story)
        XCTAssertNil(feed.playerName)
        XCTAssertNil(feed.playerImage)
        XCTAssertNil(feed.uploaderKind)
    }

    func testCropBounds() throws {
        XCTAssertThrowsError(try StoryMedia.Crop.filter(#"{"x":0.9,"y":0,"width":0.5,"height":1}"#))
        XCTAssertThrowsError(try StoryMedia.Crop.filter(#"{"x":0,"y":0,"width":0,"height":1}"#))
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
            if seconds == 0 {
                let cropped = try StoryMedia.normalize(file, crop: #"{"x":0.25,"y":0,"width":0.5625,"height":1}"#)
                XCTAssertEqual(cropped.1, "image")
            }
            if seconds > 60 {
                XCTAssertThrowsError(try StoryMedia.normalize(file))
            } else {
                let result = try StoryMedia.normalize(file)
                XCTAssertEqual(result.1, seconds == 0 ? "image" : "video")
                XCTAssertEqual(result.2?.filename, seconds == 0 ? nil : "preview.jpg")
            }
        }
    }
}
