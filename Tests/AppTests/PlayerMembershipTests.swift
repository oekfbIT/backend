@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class PlayerMembershipTests: XCTestCase {
    func testOneLoginWithSeparateTeamsAndHistory() async throws {
        guard let port = Environment.get("PLAYER_TEST_PORT").flatMap(Int.init) else { throw XCTSkip("Requires local MongoDB") }
        let app = Application(.testing)
        let dbName = "membership_test_" + UUID().uuidString
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(dbName)"), as: .mongo)
        let db = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? db.drop().wait(); app.shutdown() }
        app.middleware.use(ErrorMiddleware.default(environment: .testing))
        let routes = app.grouped(Token.authenticator(), User.guardMiddleware())
        PlayerAccounts.register(app, protected: routes)
        TeamChat.register(routes)
        AppController(path: "app").setupAccountRoutes(on: routes)
        let manager = User(id: UUID(), userID: "manager", type: .team, firstName: "Team", lastName: "Test",
                           email: "manager@example.org", passwordHash: "")
        try await manager.create(on: app.db)
        let managerToken = try manager.createToken(source: .login)
        try await managerToken.create(on: app.db)
        let user = User(id: UUID(), userID: "test", type: .player, firstName: "Ada", lastName: "Test",
                        email: "ada@example.org", passwordHash: "")
        try await user.create(on: app.db)
        let token = try user.createToken(source: .login)
        try await token.create(on: app.db)
        let auth: HTTPHeaders = ["Authorization": "Bearer " + token.value]
        let first = UUID(), second = UUID(), unrelated = UUID()
        for id in [first, second, unrelated] {
            let league = League(id: UUID(), state: .wien, teamcount: 1, code: "TEST", name: "League", visibility: false)
            try await league.create(on: app.db)
            let team = Team(id: id, sid: "TEST", userId: id == unrelated ? nil : manager.id, leagueId: league.id, leagueCode: nil, points: 0,
                coverimg: "", logo: "", teamName: "Club", foundationYear: nil, membershipSince: nil,
                averageAge: "0", coach: nil, captain: nil, trikot: Trikot(home: "", away: ""), balance: 0,
                usremail: nil, usrpass: nil, usrtel: nil)
            try await team.create(on: app.db)
        }
        try app.test(.GET, "account/teams", headers: ["Authorization": "Bearer " + managerToken.value]) {
            XCTAssertEqual($0.status, .ok)
            let clubs = try $0.content.decode([PlayerAccounts.Club].self)
            XCTAssertEqual(Set(clubs.map(\.id)), [first, second])
        }
        try app.test(.GET, "account/teams", headers: auth) { XCTAssertEqual($0.status, .forbidden) }
        func registration(_ team: UUID) -> Player {
            Player(id: UUID(), sid: "668956", image: nil, team_oeid: nil, email: nil, name: "Ada Test",
                   number: "9", birthday: "", teamID: team, nationality: "", position: "", eligibility: .Spielberechtigt,
                   registerDate: "", identification: nil, status: true, bank: false)
        }
        let source = registration(first), copy = registration(second), stranger = registration(unrelated)
        let id = try source.requireID(), copyID = try copy.requireID()
        try await source.create(on: app.db)
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: id, fields: ["userId": user.requireID().uuidString])
        try await PlayerAccounts.saveCopy(copy, from: source, on: app.db)
        try await PlayerAccounts.requireUniqueLogin(copy, on: app.db)
        let shared = try await PlayerAccounts.accountID(copy, on: app.db)
        XCTAssertEqual(shared, id)
        let ownerByPlayer = try await PlayerAccounts.rosterAccounts([copy], on: app.db)
        XCTAssertEqual(ownerByPlayer[copyID], user.id)
        let request = Request(application: app, on: app.eventLoopGroup.next())
        request.auth.login(user)
        do {
            try await PlayerAccounts.send(request, player: copy, email: "other@example.org", change: false)
            XCTFail("Second team must reuse the active account")
        } catch let error as Abort { XCTAssertEqual(error.status, .conflict) }
        let otherClub = try await Team.find(unrelated, on: app.db)
        let originalClub = try await Team.find(first, on: app.db)
        otherClub?.$league.id = originalClub?.$league.id
        try await otherClub?.update(on: app.db)
        do {
            try await PlayerAccounts.saveCopy(registration(unrelated), from: source, on: app.db)
            XCTFail("Cannot add another active registration in this league")
        } catch let error as Abort { XCTAssertEqual(error.status, .conflict) }
        try await stranger.create(on: app.db)
        do {
            try await PlayerAccounts.requireUniqueLogin(stranger, on: app.db)
            XCTFail("Unreviewed SID collision")
        } catch let error as Abort { XCTAssertEqual(error.status, .conflict) }
        try app.test(.GET, "player-account/dashboard", headers: auth) {
            XCTAssertEqual($0.status, .ok, $0.body.string)
            let dashboard = try $0.content.decode(PlayerAccounts.Dashboard.self)
            XCTAssertEqual(dashboard.memberships.map(\.id), [id, copyID])
        }
        for team in [first, second, unrelated] {
            try app.test(.GET, "team-chat/\(team)/status", headers: auth) {
                XCTAssertEqual($0.status, team == unrelated ? .forbidden : .ok, $0.body.string)
            }
        }
        let game = Match(id: UUID(), details: .init(gameday: 3, date: Date()), homeTeamId: first, awayTeamId: unrelated,
            homeBlanket: Blankett(name: "Club", dress: "", logo: "", players: [
                .init(id: id, sid: source.sid, name: source.name, number: 9, image: nil, yellowCard: 0, redYellowCard: 0, redCard: 0)
            ]), awayBlanket: nil, score: .init(home: 0, away: 0), status: .done)
        try await game.create(on: app.db)
        try await PlayerAccounts.freezeOthers(copy, on: app.db)
        let fresh = try await Player.find(id, on: app.db)
        XCTAssertEqual(fresh?.frozenHistoryTargetID, copyID)
        let outsider = try await Player.find(stranger.id, on: app.db)
        XCTAssertFalse(try XCTUnwrap(outsider).isFrozen)
        try app.test(.GET, "team-chat/\(first)/status", headers: auth) { XCTAssertEqual($0.status, .forbidden) }
        try app.test(.GET, "team-chat/\(second)/status", headers: auth) { XCTAssertEqual($0.status, .ok) }
        for registration in [id, copyID] {
            try app.test(.GET, "player-account/registrations/\(registration)/stats", headers: auth) {
                XCTAssertEqual($0.status, .ok, $0.body.string)
                let stats = try $0.content.decode(PlayerAccounts.RegistrationStats.self)
                XCTAssertEqual(stats.stats.matchesPlayed, registration == id ? 1 : 0)
            }
        }
        try app.test(.GET, "player-account/registrations/\(try stranger.requireID())/stats", headers: auth) {
            XCTAssertEqual($0.status, .forbidden)
        }
    }
}
