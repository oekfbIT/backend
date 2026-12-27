@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class ClubMembershipTests: XCTestCase {
    func testReviewedRostersAndTwoToThreeTransfer() async throws {
        guard let port = Environment.get("CLUB_TEST_PORT") else { throw XCTSkip("Local replica set required") }
        let app = Application(.testing)
        defer { app.shutdown() }
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/club_\(UUID().uuidString)"), as: .mongo)
        let raw = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? raw.drop().wait() }
        let previous = Environment.get("TEAM_CHAT_ENABLED")
        setenv("TEAM_CHAT_ENABLED", "true", 1)
        defer { if let previous { setenv("TEAM_CHAT_ENABLED", previous, 1) } else { unsetenv("TEAM_CHAT_ENABLED") } }
        let manager = User(id: UUID(), userID: "manager", type: .team, firstName: "Team", lastName: "Test", email: "manager@example.org", passwordHash: "")
        let login = User(id: UUID(), userID: "login", type: .player, firstName: "Player", lastName: "Test", email: "player@example.org", passwordHash: "")
        try await manager.create(on: app.db)
        try await login.create(on: app.db)
        let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
        for id in [a,b,c,d,e] {
            let team = Team(id: id, sid: "TEST", userId: manager.id, leagueId: UUID(), leagueCode: nil, points: 0,
                coverimg: "", logo: id.uuidString, teamName: "Club", foundationYear: nil, membershipSince: nil,
                averageAge: "0", coach: nil, captain: nil, trikot: Trikot(home: "", away: ""), balance: 0,
                usremail: nil, usrpass: nil, usrtel: nil)
            try await team.create(on: app.db)
        }
        func person(_ team: UUID, _ sid: String) -> Player {
            Player(id: UUID(), sid: sid, image: nil, team_oeid: nil, email: nil, name: "Ada Test",
                number: "9", birthday: "1998", teamID: team, nationality: "AT", position: "Feldspieler",
                eligibility: .Spielberechtigt, registerDate: "", identification: nil, status: true, bank: false)
        }
        let primary = person(a, "123456"), secondary = person(b, "123456")
        try await primary.create(on: app.db)
        try await secondary.create(on: app.db)
        let first = try primary.requireID(), second = try secondary.requireID()
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: second, fields: ["userId": login.requireID().uuidString])
        let old = AdminController.ClubSetup(teams: [a,b], players: [[first,second]])
        for _ in 0..<2 {
            try await app.db.transaction { db async throws -> Void in
                try await ClubMembership.configure(root: a, input: old, on: db)
            }
        }
        try await app.db.transaction { db async throws -> Void in
            try await ClubMembership.configure(root: c, input: .init(teams: [c,d,e], players: []), on: db)
        }
        let later = person(b, "222222")
        try await ClubMembership.create(later, on: app.db)
        let copies = try await PlayerAccounts.registrations(later, on: app.db)
        XCTAssertEqual(copies.count, 2)
        let accountA = try await PlayerAccounts.accountID(copies[0], on: app.db)
        let accountB = try await PlayerAccounts.accountID(copies[1], on: app.db)
        XCTAssertEqual(accountA, accountB)
        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.parameters.set("teamId", to: b.uuidString)
        req.auth.login(manager)
        try req.content.encode(TeamInventory.Create(id: UUID(), name: "Ball", category: .equipment, quantity: 3, photo: nil))
        _ = try await TeamInventory.create(req)
        let training = TeamChat.Appointment(startsAt: Date().addingTimeInterval(3600), endsAt: Date().addingTimeInterval(7200), location: nil, notes: nil, reminderMinutes: nil)
        try req.content.encode(TeamChat.Send(id: UUID(), text: "Training", options: nil, appointment: training))
        _ = try await TeamChat.send(req)
        req.auth.login(login)
        for id in [a,b] {
            req.parameters.set("teamId", to: id.uuidString)
            let stock = try await TeamInventory.list(req)
            XCTAssertEqual(stock.me, first.uuidString)
            XCTAssertEqual(stock.items.first?.available, 3)
            let events = try await TeamChat.calendar(req)
            XCTAssertEqual(events.map { $0.event.text }, ["Training"])
            let matchScope = try await TeamChat.member(req, competition: true)
            XCTAssertEqual(matchScope.team, id)
        }
        let played = Match(id: UUID(), details: .init(gameday: 3, date: Date().addingTimeInterval(-3600)),
            homeTeamId: a, awayTeamId: c, homeBlanket: Blankett(name: "Club", dress: "", logo: "", players: [
                .init(id: first, sid: primary.sid, name: primary.name, number: 9, image: nil, yellowCard: 0, redYellowCard: 0, redCard: 0)
            ]), awayBlanket: nil, score: .init(home: 0, away: 0), status: .done)
        try await played.create(on: app.db)
        _ = try await SeasonTransfers.create(playerID: first, targetID: d, req: req, admin: true, database: app.db)
        let owner = try await PlayerAccounts.owner(req).1
        XCTAssertEqual(owner.id, first)
        XCTAssertEqual(owner.$team.id, d)
        let group = try await PlayerAccounts.registrations(owner, on: app.db)
        XCTAssertEqual(group.count, 4)
        XCTAssertEqual(group.filter(\.isFrozen).compactMap(\.id), [second])
        XCTAssertEqual(Set(group.filter { !$0.isFrozen }.compactMap { $0.$team.id }), [c,d,e])
        for id in [a,b] {
            req.parameters.set("teamId", to: id.uuidString)
            do { _ = try await TeamInventory.list(req); XCTFail("Former club access") }
            catch let error as Abort { XCTAssertEqual(error.status, .forbidden) }
        }
        for id in [c,d,e] {
            req.parameters.set("teamId", to: id.uuidString)
            let stock = try await TeamInventory.list(req)
            XCTAssertTrue(stock.items.isEmpty)
            let player = try await PlayerAccounts.teamPlayer(req, teamID: id)
            let stats = try await player.getStats(on: app.db).get()
            XCTAssertEqual(stats.matchesPlayed, id == d ? 1 : 0)
        }
        let rollout = Environment.get("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED")
        setenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED", "true", 1)
        defer { if let rollout { setenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED", rollout, 1) } else { unsetenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED") } }
        let leaving = try await PlayerAccounts.teamPlayer(req, teamID: e)
        try req.content.encode(PlayerAccounts.DepartureRequest(teamId: e, reason: nil))
        _ = try await PlayerAccounts.leaveTeam(req)
        _ = try await PlayerAccounts.leaveTeam(req)
        let unassigned = try await PlayerAccounts.owner(req).1
        XCTAssertEqual(unassigned.id, leaving.id)
        XCTAssertNil(unassigned.$team.id)
        let history = try await PlayerAccounts.registrations(unassigned, on: app.db)
        XCTAssertEqual(history.filter(\.isFrozen).count, 3)
    }
}
