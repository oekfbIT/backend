@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class LineupSwapTests: XCTestCase {
    func testManagerSwap() async throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT") else { throw XCTSkip("Isolated MongoDB required") }
        let app = Application(.testing)
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/oekfb_chat_test_\(UUID().uuidString)"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        let manager = User(id: UUID(), userID: "team", type: .team, firstName: "Team", lastName: "Owner", email: "team@test.example", passwordHash: "test")
        try await manager.create(on: app.db)
        let team = Team(sid: "chat", userId: manager.id, leagueId: UUID(), leagueCode: nil, points: 0, coverimg: "", logo: "", teamName: "Chat Team", foundationYear: nil, membershipSince: nil, averageAge: nil, coach: nil, trikot: Trikot(home: "", away: ""), usremail: nil, usrpass: nil, usrtel: nil)
        try await team.create(on: app.db)
        let teamID = try team.requireID()
        let playerUser = User(id: UUID(), userID: "player", type: .player, firstName: "Player", lastName: "One", email: "player@test.example", passwordHash: "test")
        try await playerUser.create(on: app.db)
        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.parameters.set("teamId", to: teamID.uuidString)
        req.auth.login(manager)
        let starts = Date().addingTimeInterval(3600)
        let opponent = Team(sid: "opponent", userId: nil, leagueId: UUID(), leagueCode: nil, points: 0, coverimg: "", logo: "", teamName: "Opponent", foundationYear: nil, membershipSince: nil, averageAge: nil, coach: nil, trikot: Trikot(home: "", away: ""), usremail: nil, usrpass: nil, usrtel: nil)
        try await opponent.create(on: app.db)
        let fixture = try Match(details: .init(gameday: 1, date: starts, location: "Sportplatz"),
            homeTeamId: teamID, awayTeamId: opponent.requireID(), homeBlanket: nil, awayBlanket: nil,
            score: .init(home: 0, away: 0), status: .pending)
        let players = (1...12).map { PlayerOverview(id: UUID(), sid: "P", name: "Player", number: $0) }
        fixture.homeBlanket = Blankett(name: "Team", dress: "", logo: nil, players: players)
        try await fixture.create(on: app.db)
        let controller = AppController(path: "app")
        req.parameters.set("matchID", to: try fixture.requireID().uuidString)
        struct Swap: Content { let home: Bool; let first: UUID; let second: UUID }
        let swap = Swap(home: true, first: players[0].id, second: players[11].id)
        try req.content.encode(swap)
        req.auth.login(playerUser)
        do { _ = try await controller.swapLineupPlayers(req: req); XCTFail("Players cannot swap") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        req.auth.login(manager)
        try req.content.encode(Swap(home: false, first: swap.first, second: swap.second))
        do { _ = try await controller.swapLineupPlayers(req: req); XCTFail("Opponent side must be protected") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        try req.content.encode(swap)
        _ = try await controller.swapLineupPlayers(req: req)
        let saved = try await Match.find(fixture.requireID(), on: app.db)
        var expected = players
        expected.swapAt(0, 11)
        XCTAssertEqual(saved?.homeBlanket?.players.map(\.id), expected.map(\.id))
        XCTAssertEqual(saved?.homeBlanket?.players.map(\.number), expected.map(\.number))
    }
}
