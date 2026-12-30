@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class LiveTickerTests: XCTestCase {
    let match = Match(id: UUID(), details: .init(gameday: 10, date: Date(), location: "Wien"),
        homeTeamId: UUID(), awayTeamId: UUID(),
        homeBlanket: .init(name: "Heim", dress: nil, logo: nil, players: []),
        awayBlanket: .init(name: "Gast", dress: nil, logo: nil, players: []),
        score: .init(home: 0, away: 0), status: .second)
    let scorer = UUID(), helper = UUID()
    func event(_ minute: Int, _ type: MatchEventType = .goal, side: MatchAssignment = .home) -> MatchEvent {
        MatchEvent(id: UUID(), matchId: match.id!, type: type, playerId: scorer, minute: minute,
                   name: "Alex", image: nil, number: "9", assign: side)
    }

    func testHighScoresAssistsAndCorrections() {
        var events = (1...20).map { event($0) }
        for goal in events.prefix(2) {
            let a = event(goal.minute, .assist)
            a.$player.id = helper
            a.name = "Max"
            a.goalEventId = goal.id
            events.append(a)
        }
        let timeline = TickerEvent.timeline(match, events: events + [event(21, .yellowCard)])
        XCTAssertEqual(timeline.count, 20)
        XCTAssertTrue(timeline[1].options(previous: [timeline[0]]).contains { $0.contains("2. Mal legt Max") })
        XCTAssertTrue(timeline[19].options(previous: Array(timeline.prefix(19)))[0].contains("20. Mal"))
        let lines = timeline.map { TickerLine(event: $0, text: "Test") }
        events.remove(at: 4)
        XCTAssertEqual(LiveTicker.valid(lines, TickerEvent.timeline(match, events: events)).count, 4)
        events[1].ownGoal = true
        XCTAssertEqual(LiveTicker.valid(lines, TickerEvent.timeline(match, events: events)).count, 1)
    }

    func testSameMinuteOnBothSidesOfHalftime() {
        let added = event(27)
        added.recordedHalf = 1
        let regular = event(27, side: .away)
        regular.recordedHalf = 2
        let restart = event(25)
        restart.recordedHalf = 2
        let events = TickerEvent.timeline(match, events: [regular, restart, added])
        XCTAssertEqual(events.map(\.half), [1, 2, 2])
        XCTAssertEqual(events.map(\.minute), [27, 25, 27])
        XCTAssertEqual(events.map(\.home), [1, 2, 2])
        XCTAssertEqual(events.map(\.away), [0, 0, 1])
    }

    func testOwnGoalAndSendingOff() {
        let own = event(25)
        own.ownGoal = true
        own.recordedHalf = 1
        let timeline = TickerEvent.timeline(match, events: [event(49), event(47, .redCard), own, event(40, side: .away)])
        XCTAssertFalse(LiveTicker.acceptable("Eigentor! Jetzt steht es 11:0.", for: timeline[0]))
        XCTAssertFalse(LiveTicker.acceptable("Kopfball zum 1:0!", for: timeline[0]))
        XCTAssertTrue(LiveTicker.acceptable("Ein Eigentor bringt das 1:0!", for: timeline[0]))
        XCTAssertEqual(timeline[0].team, "Gast")
        XCTAssertEqual(timeline[0].home, 1)
        XCTAssertEqual(timeline[2].away, 1)
        XCTAssertEqual(timeline[3].home, 2)
        XCTAssertTrue(timeline[3].options(previous: Array(timeline.prefix(3))).contains { $0.contains("kurz vor Schluss") })
    }

    func testMongoReconciliation() async throws {
        guard Environment.get("TICKER_TEST_LOCAL") == "1" else { throw XCTSkip("Requires loopback MongoDB") }
        let app = Application(.testing)
        let name = "ticker_test_" + UUID().uuidString
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:27017/" + name), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        app.databases.middleware.use(TickerChanges(), on: .mongo)
        try await TickerIndexes().prepare(on: app.db)
        let store = MongoCommentaryStore(database: app.db)
        try await match.create(on: app.db)
        func run() async throws -> [TickerLine] {
            let query: Document = ["_id": match.id!.uuidString]
            try await store.update(LiveTicker.collection, query: query, changes: ["$set": ["due": Date()] as Document])
            let worked = try await LiveTicker.process(app, config: .init())
            XCTAssertTrue(worked)
            let feed = try await store.collection(LiveTicker.collection).findOne(query, as: LiveTicker.Feed.self).get()
            return try XCTUnwrap(feed?.lines)
        }
        let goal = event(12)
        try await goal.create(on: app.db)
        var lines = try await run()
        XCTAssertEqual(lines.first?.event.home, 1)
        goal.assign = .away
        try await goal.update(on: app.db)
        lines = try await run()
        XCTAssertEqual(lines.first?.event.away, 1)
        try await goal.delete(on: app.db)
        lines = try await run()
        XCTAssertTrue(lines.isEmpty)
    }
}
