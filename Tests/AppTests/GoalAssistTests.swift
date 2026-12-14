@testable import App
import Fluent
import FluentMongoDriver
import XCTVapor

final class GoalAssistTests: XCTestCase {
    func testGoalAssistLifecycle() async throws {
        guard let port = Environment.get("ASSIST_TEST_MONGO_PORT"), UInt16(port) != nil else {
            throw XCTSkip("Set ASSIST_TEST_MONGO_PORT to an isolated local MongoDB instance.")
        }
        let app = Application(.testing)
        let databaseName = "oekfb_assist_test_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(databaseName)"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        let req = Request(application: app, on: app.eventLoopGroup.next())

        func player(_ name: String, _ number: Int) -> PlayerOverview {
            PlayerOverview(id: UUID(), sid: name, name: name, number: number)
        }
        let scorer = player("Scorer", 9)
        let teammate = player("Teammate", 7)
        let replacement = player("Replacement", 4)
        let opponent = player("Opponent", 5)
        let leagueID = UUID()
        func team(_ name: String) -> Team {
            Team(sid: name, userId: nil, leagueId: leagueID, leagueCode: nil, points: 0,
                 coverimg: "", logo: "", teamName: name, foundationYear: nil, membershipSince: nil,
                 averageAge: nil, coach: nil, trikot: Trikot(home: "", away: ""),
                 usremail: nil, usrpass: nil, usrtel: nil)
        }
        let home = team("Home")
        let away = team("Away")
        try await home.create(on: app.db)
        try await away.create(on: app.db)
        let match = Match(details: .init(gameday: 1), homeTeamId: try home.requireID(), awayTeamId: try away.requireID(),
                          homeBlanket: .init(name: "Home", dress: nil, logo: nil, players: [scorer, teammate, replacement]),
                          awayBlanket: .init(name: "Away", dress: nil, logo: nil, players: [opponent]),
                          score: .init(home: 0, away: 0), status: .first)
        try await match.create(on: app.db)
        let matchID = try match.requireID()
        let goalID = UUID()
        let secondGoalID = UUID()

        func record(_ id: UUID, assist: UUID?, ownGoal: Bool = false) async throws -> HTTPStatus {
            try req.content.encode(GoalEvents.RequestBody(
                playerId: scorer.id, scoreTeam: "home", minute: 37, name: scorer.name,
                image: nil, number: String(scorer.number), ownGoal: ownGoal, assistPlayerId: assist, requestId: id
            ))
            return try await GoalEvents.record(req: req, matchID: matchID)
        }

        for (invalid, ownGoal) in [(opponent.id, false), (scorer.id, false), (teammate.id, true)] {
            do {
                _ = try await record(UUID(), assist: invalid, ownGoal: ownGoal)
                XCTFail("An ineligible assist should reject the goal submission")
            } catch let error as Abort {
                XCTAssertEqual(error.status, .badRequest)
            }
        }
        let eventsAfterInvalid = try await MatchEvent.query(on: app.db).count()
        XCTAssertEqual(eventsAfterInvalid, 0)
        let first = try await record(goalID, assist: teammate.id)
        let retry = try await record(goalID, assist: teammate.id)
        let second = try await record(secondGoalID, assist: nil)
        XCTAssertEqual(first, .created)
        XCTAssertEqual(retry, .created)
        XCTAssertEqual(second, .created)
        let afterGoals = try await Match.find(matchID, on: app.db)
        XCTAssertEqual(afterGoals?.score.home, 2)

        let assists = try await GoalEvents.assists(for: goalID, matchID: matchID, on: app.db).all()
        let assist = try XCTUnwrap(assists.first)
        XCTAssertEqual(assists.count, 1)
        XCTAssertEqual(assist.goalEventId, goalID)
        XCTAssertEqual(assist.$player.id, teammate.id)
        XCTAssertEqual(assist.minute, 37)
        XCTAssertEqual(assist.assign, .home)
        let stats = try await PlayerStatisticsService.calculate(playerID: teammate.id, on: app.db).get()
        XCTAssertEqual(stats.all.assists, 1)
        XCTAssertEqual(stats.all.goalsScored, 0)

        try req.content.encode(GoalEvents.AssistBody(playerId: replacement.id))
        _ = try await GoalEvents.setAssist(req: req, matchID: matchID, goalID: goalID)
        let edited = try await GoalEvents.assists(for: goalID, matchID: matchID, on: app.db).first()
        XCTAssertEqual(edited?.id, assist.id)
        XCTAssertEqual(edited?.$player.id, replacement.id)

        try req.content.encode(GoalEvents.AssistBody(playerId: nil))
        _ = try await GoalEvents.setAssist(req: req, matchID: matchID, goalID: goalID)
        let removedAssist = try await GoalEvents.assists(for: goalID, matchID: matchID, on: app.db).first()
        let afterAssistRemoval = try await Match.find(matchID, on: app.db)
        XCTAssertNil(removedAssist)
        XCTAssertEqual(afterAssistRemoval?.score.home, 2)

        try req.content.encode(GoalEvents.AssistBody(playerId: replacement.id))
        _ = try await GoalEvents.setAssist(req: req, matchID: matchID, goalID: goalID)
        let delete = try await MatchEventController(path: "events")
            .deleteEvent(req: req, eventID: goalID, expectedMatchID: matchID).get()
        XCTAssertEqual(delete, .ok)
        let deleteRetry = try await MatchEventController(path: "events")
            .deleteEvent(req: req, eventID: goalID, expectedMatchID: matchID).get()
        XCTAssertEqual(deleteRetry, .ok)
        let afterDelete = try await Match.find(matchID, on: app.db)
        XCTAssertEqual(afterDelete?.score.home, 1)
        let remainingEvents = try await MatchEvent.query(on: app.db).all()
        XCTAssertEqual(remainingEvents.map(\.id), [secondGoalID])

        do {
            _ = try await record(goalID, assist: teammate.id)
            XCTFail("Replaying a deleted goal must not recreate it")
        } catch let error as Abort {
            XCTAssertEqual(error.status, .conflict)
        }
    }

    func testAssistSerializesItsLinkAndHasItsOwnStatistic() throws {
        let matchID = UUID()
        let goalID = UUID()
        let assistantID = UUID()
        let match = Match(id: matchID, details: .init(gameday: 1), homeTeamId: UUID(), awayTeamId: UUID(),
                          homeBlanket: nil, awayBlanket: nil, score: .init(home: 1, away: 0), status: .done)
        match.$season.value = nil
        let assist = MatchEvent(id: UUID(), matchId: matchID, type: .assist, playerId: assistantID,
                                minute: 37, name: "Teammate", image: nil, number: "7", assign: .home,
                                goalEventId: goalID)
        let stats = PlayerStatisticsService.makeStats(matches: [match], events: [assist], activeLeagueID: nil)
        XCTAssertEqual(stats.all.assists, 1)
        XCTAssertEqual(stats.all.goalsScored, 0)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(assist)) as? [String: Any])
        XCTAssertEqual(json["goal_event_id"] as? String, goalID.uuidString)
        XCTAssertEqual(json["type"] as? String, "assist")
    }
}
