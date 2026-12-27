@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class PulseVeoTests: XCTestCase {
    func testSummaryRequiresExplicitRegenerationAndNeverDuplicatesActiveJobs() throws {
        let normal = try JSONDecoder().decode(StartVeoSummaryRequest.self, from: Data("{}".utf8))
        let retry = try JSONDecoder().decode(StartVeoSummaryRequest.self, from: Data(#"{"regenerate":true}"#.utf8))
        XCTAssertTrue(normal.shouldStart(hasVideo: false, jobStatus: nil))
        XCTAssertFalse(normal.shouldStart(hasVideo: true, jobStatus: "completed"))
        for state in ["queued", "running"] {
            XCTAssertFalse(retry.shouldStart(hasVideo: true, jobStatus: state))
            XCTAssertFalse(normal.shouldStart(hasVideo: false, jobStatus: state))
        }
        for state in ["completed", "failed"] {
            XCTAssertTrue(retry.shouldStart(hasVideo: true, jobStatus: state))
        }
    }

    actor Deliveries {
        var batches: [Set<String>] = []
        func add(_ tokens: Set<String>) { batches.append(tokens) }
    }

    func testImportCorrectionAndDelivery() async throws {
        guard let port = Environment.get("VIDEO_TEST_MONGO_PORT"), Int(port) != nil else {
            throw XCTSkip("Set VIDEO_TEST_MONGO_PORT to an isolated loopback MongoDB.")
        }
        let app = Application(.testing)
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/pulse_test_\(UUID())"), as: .mongo)
        app.databases.middleware.use(MatchEventVeoSyncMiddleware(), on: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        let sent = Deliveries()
        app.storage[AccountNotice.PushTransport.self] = { tokens, _ in await sent.add(tokens) }
        let mid = UUID(), home = UUID(), away = UUID(), gid = UUID()
        let players = (1...3).map { PlayerOverview(id: UUID(), sid: "P\($0)", name: "Player \($0)", number: $0) }
        let match = Match(id: mid, details: .init(gameday: 1), homeTeamId: home, awayTeamId: away,
            homeBlanket: Blankett(name: "H", dress: nil, logo: nil, players: Array(players.prefix(2))),
            awayBlanket: Blankett(name: "A", dress: nil, logo: nil, players: [players[2]]),
            score: .init(home: 1, away: 0), status: .completed)
        try await match.create(on: app.db)
        let goal = MatchEvent(id: gid, matchId: mid, type: .goal, playerId: players[0].id,
                              minute: 1, name: players[0].name, image: nil, number: "1", assign: .home)
        try await goal.create(on: app.db)
        let rec = VeoRecording(veoSlug: "pulse", title: "Test")
        rec.matchID = mid
        rec.events = [VeoEvent(veoId: "g1", type: "goal", videoSecond: 50, veoTeam: "home", refereeEventId: gid),
                      VeoEvent(veoId: "s1", type: "shot", videoSecond: 100, veoTeam: "away")]
        try await rec.create(on: app.db)
        _ = try await VeoVisibilityStore(database: app.db).update(.init(showVeoOnOldHomepage: nil, showVeoOnNewDashboard: nil, showVeoOnApp: true))
        for (i, team) in [home, away, UUID()].enumerated() {
            let guest = "guest:\(i)"
            try await FollowSubscription(guestId: guest, targetType: .team, targetId: team).create(on: app.db)
            try await FollowPushDevice.bind(installation: UUID(), owner: guest, token: "mock-\(i)", session: nil, on: app.db)
        }
        try await FollowSubscription(guestId: "guest:0", targetType: .match, targetId: mid).create(on: app.db)
        let req = Request(application: app, method: .POST, on: app.eventLoopGroup.next())
        req.parameters.set("slug", to: "pulse")
        req.parameters.set("id", to: mid.uuidString)
        func upload(_ type: String) async throws -> UUID {
            let t: Double = type == "goal" ? 50 : 100
            try req.content.encode([VeoSyncController.ClipUpsert(veoEventId: type == "goal" ? "g1" : "s1",
                type: type, eventSecond: t, startSecond: t-5, endSecond: t+5, videoUrl: "https://example.org/\(type).mp4")])
            let clips = try await VeoSyncController().addClips(req: req)
            return try XCTUnwrap(clips.first?.id)
        }
        let id = try await upload("goal")
        req.parameters.set("clipId", to: id.uuidString)
        func edit(_ type: String, _ player: UUID, _ assist: UUID?) async throws {
            try req.content.encode(VeoClipEditor.Edit(type: type, eventId: type == "goal" ? gid : nil, playerId: player, assistPlayerId: assist))
            _ = try await VeoClipEditor.save(req: req)
        }
        do { try await edit("goal", UUID(), nil); XCTFail("Unknown player accepted") }
        catch let e as Abort { XCTAssertEqual(e.status, .badRequest) }
        try await edit("goal", players[1].id, players[0].id)
        let saved = try await MatchEvent.find(gid, on: app.db)
        XCTAssertEqual(saved?.$player.id, players[1].id)
        let assist = try await GoalEvents.assists(for: gid, matchID: mid, on: app.db).first()
        XCTAssertEqual(assist?.$player.id, players[0].id)
        let sid = try await upload("shot")
        let updated = try await upload("goal")
        XCTAssertEqual(updated, id)
        let clips = try await MatchClip.query(on: app.db).all()
        XCTAssertEqual(Set(clips.compactMap(\.id)), [id, sid])
        XCTAssertEqual(clips.first { $0.id == id }?.assistPlayerID, players[0].id)
        try await edit("goal", players[2].id, nil)
        let own = try await MatchEvent.find(gid, on: app.db)
        XCTAssertEqual(own?.ownGoal, true)
        let remaining = try await GoalEvents.assists(for: gid, matchID: mid, on: app.db).count()
        XCTAssertEqual(remaining, 0)
        try await edit("save", players[2].id, nil)
        _ = try await upload("goal")
        let corrected = try await MatchClip.find(id, on: app.db)
        XCTAssertEqual(corrected?.type, "save")
        XCTAssertEqual(corrected?.playerID, players[2].id)
        let result = await sent.batches
        XCTAssertEqual(result, [["mock-0","mock-1"],["mock-0","mock-1"]])
    }
}
