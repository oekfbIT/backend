@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class VideoPlaybackTests: XCTestCase {
    private func sample() -> MatchClip {
        let clip = MatchClip()
        clip.id = UUID()
        clip.matchID = UUID()
        clip.source = "veo"
        clip.type = "goal"
        clip.eventSecond = 15
        clip.startSecond = 5
        clip.endSecond = 20
        clip.videoURL = "https://example.org/clip.mp4"
        return clip
    }

    func testViewerKeysAreScopedToOneVideo() {
        let id = UUID(), viewer = UUID()
        let key = VideoPlayback.viewerKey(kind: .clip, id: id, viewer: viewer)
        XCTAssertEqual(key, VideoPlayback.viewerKey(kind: .clip, id: id, viewer: viewer))
        XCTAssertNotEqual(key, VideoPlayback.viewerKey(kind: .clip, id: UUID(), viewer: viewer))
        XCTAssertNotEqual(key, VideoPlayback.viewerKey(kind: .summary, id: id, viewer: viewer))
        XCTAssertNotEqual(key, VideoPlayback.viewerKey(kind: .clip, id: id, viewer: UUID()))
    }

    func testPublicClipOmitsPlayback() throws {
        let clip = sample()
        clip.playback = PlaybackCounters(viewCount: 123)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(MatchClipResponse(clip))) as? [String: Any]
        XCTAssertNil(object?["playback"])
        XCTAssertNil(object?["viewCount"])
        XCTAssertEqual(object?["type"] as? String, "goal")
    }

    func testConcurrentStartsAndAdminTotals() async throws {
        guard let port = Environment.get("VIDEO_TEST_MONGO_PORT"), Int(port) != nil else {
            throw XCTSkip("Set VIDEO_TEST_MONGO_PORT to an isolated loopback MongoDB.")
        }
        let app = Application(.testing)
        let name = "video_test_" + UUID().uuidString
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(name)"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        let clip = sample()
        let match = Match(id: clip.matchID, details: MatchDetails(gameday: 1, videoURL: "https://example.org/video.mp4"),
                          homeTeamId: UUID(), awayTeamId: UUID(), homeBlanket: nil, awayBlanket: nil,
                          score: Score(home: 1, away: 0), status: .completed)
        match.highlightSummaryVideoURL = "https://example.org/summary.mp4"
        try await match.create(on: app.db)
        let recording = VeoRecording(veoSlug: "test", title: "Test")
        recording.matchID = clip.matchID
        recording.videoURL = "https://example.org/full.mp4"
        try await recording.create(on: app.db)
        clip.veoRecordingID = recording.id
        clip.veoEventID = "goal-1"
        try await clip.create(on: app.db)
        let id = try clip.requireID()
        let viewer = UUID()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                group.addTask {
                    let req = Request(application: app, method: .POST, on: app.eventLoopGroup.next())
                    req.parameters.set("kind", to: "clip")
                    req.parameters.set("videoId", to: id.uuidString)
                    let token: UUID? = index == 0 ? nil : (index == 1 ? UUID() : viewer)
                    try req.content.encode(VideoPlayback.Input(viewerId: token))
                    let status = try await VideoPlayback.record(req, source: [.homepage, .pulse, .app][index % 3])
                    XCTAssertEqual(status, .noContent)
                }
            }
            try await group.waitForAll()
        }
        // An import that re-saves metadata must not overwrite live increments.
        clip.playerName = "Test"
        try await clip.save(on: app.db)
        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.parameters.set("id", to: clip.matchID.uuidString)
        req.parameters.set("slug", to: "test")
        let updated = VeoSyncController.ClipUpsert(veoEventId: "goal-1", type: "goal", eventSecond: 16,
            startSecond: 6, endSecond: 21, videoUrl: "https://example.org/new-cut.mp4")
        try req.content.encode([updated])
        let clips = try await VeoSyncController().addClips(req: req)
        XCTAssertEqual(clips.map(\.id), [id])
        for (kind, target) in [("summary", clip.matchID), ("match", clip.matchID), ("recording", try recording.requireID())] {
            req.parameters.set("kind", to: kind)
            req.parameters.set("videoId", to: target.uuidString)
            try req.content.encode(VideoPlayback.Input(viewerId: viewer))
            _ = try await VideoPlayback.record(req, source: .app)
        }
        let empty = try await VideoPlayback.matchViews(req)
        XCTAssertEqual(empty.viewCount, 0)
        for (index, source) in [VideoPlayback.Source.app, .app, .pulse, .homepage].enumerated() {
            try req.content.encode(VideoPlayback.Input(viewerId: index == 3 ? nil : (index == 2 ? UUID() : viewer)))
            _ = try await VideoPlayback.openMatch(req, source: source)
        }
        let views = try await VideoPlayback.matchViews(req)
        XCTAssertEqual([views.viewCount, views.uniqueViewers, views.repeatPlays, views.anonymousPlays], [4, 2, 1, 1])
        XCTAssertEqual([views.homepage, views.pulse, views.app], [1, 1, 2])
        let status = try await AdminController(path: "admin").matchVeoStatus(req: req)
        XCTAssertEqual(status.videoPlayback.map(\.kind), ["recording", "summary", "match", "clip"])
        XCTAssertEqual(status.videoPlayback.prefix(3).map(\.uniqueViewers), [1, 1, 1])
        let row = try XCTUnwrap(status.videoPlayback.last)
        XCTAssertEqual(row.id, id)
        XCTAssertEqual(row.viewCount, 12)
        XCTAssertEqual(row.uniqueViewers, 2)
        XCTAssertEqual(row.repeatPlays, 9)
        XCTAssertEqual(row.anonymousPlays, 1)
        XCTAssertEqual([row.homepage, row.pulse, row.app], [4, 4, 4])
    }
}
