@testable import App
import Fluent
import FluentMongoDriver
import XCTVapor

final class TeamChatTests: XCTestCase {
    func testPrivateTeamChatPollsAndReadTracking() async throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT") else { throw XCTSkip("Isolated MongoDB required") }
        let app = Application(.testing)
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/oekfb_chat_test_\(UUID().uuidString)"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        let previous = Environment.get("TEAM_CHAT_ENABLED")
        defer { if let previous { setenv("TEAM_CHAT_ENABLED", previous, 1) } else { unsetenv("TEAM_CHAT_ENABLED") } }
        setenv("TEAM_CHAT_ENABLED", "true", 1)
        try await TeamChatIndexes().prepare(on: app.db)
        let manager = User(id: UUID(), userID: "team", type: .team, firstName: "Team", lastName: "Owner", email: "team@test.example", passwordHash: "test")
        try await manager.create(on: app.db)
        let team = Team(sid: "chat", userId: manager.id, leagueId: UUID(), leagueCode: nil, points: 0, coverimg: "", logo: "", teamName: "Chat Team", foundationYear: nil, membershipSince: nil, averageAge: nil, coach: nil, trikot: Trikot(home: "", away: ""), usremail: nil, usrpass: nil, usrtel: nil)
        try await team.create(on: app.db)
        let teamID = try team.requireID()
        let player = Player(sid: "P1", image: nil, team_oeid: nil, email: nil, name: "Player", number: "1", birthday: "", teamID: teamID, nationality: "", position: "", eligibility: .Spielberechtigt, registerDate: "", identification: nil, status: true)
        try await player.create(on: app.db)
        let playerUser = User(id: UUID(), userID: "player", type: .player, firstName: "Player", lastName: "One", email: "player@test.example", passwordHash: "test")
        try await playerUser.create(on: app.db)
        let unactivated = Player(sid: "P2", image: nil, team_oeid: nil, email: nil, name: "Unactivated", number: "2", birthday: "", teamID: teamID, nationality: "", position: "", eligibility: .Spielberechtigt, registerDate: "", identification: nil, status: true)
        try await unactivated.create(on: app.db)
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: unactivated.requireID(), fields: ["userId": UUID().uuidString])
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: player.requireID(), fields: ["userId": try playerUser.requireID().uuidString])
        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.parameters.set("teamId", to: teamID.uuidString)
        req.auth.login(manager)
        let input = TeamChat.Send(id: UUID(), text: "Training?", options: ["Ja", "Nein"])
        try req.content.encode(input)
        _ = try await TeamChat.send(req)
        _ = try await TeamChat.send(req)
        req.auth.login(playerUser)
        let initial = try await TeamChat.snapshot(req)
        XCTAssertEqual(initial.messages.count, 1)
        XCTAssertEqual(initial.unread, 1)
        let message = try XCTUnwrap(initial.messages.first)
        req.parameters.set("message", to: message.id)
        try req.content.encode(TeamChat.Ballot(option: 0))
        _ = try await TeamChat.vote(req)
        try req.content.encode(TeamChat.Read(message: message.id))
        _ = try await TeamChat.read(req)
        try req.content.encode(TeamChat.Typing(typing: true))
        _ = try await TeamChat.typing(req)
        let read = try await TeamChat.status(req)
        XCTAssertEqual(read.unread, 0)
        req.auth.login(manager)
        let ownerView = try await TeamChat.snapshot(req)
        XCTAssertEqual(ownerView.messages.first?.counts, [1, 0])
        XCTAssertEqual(ownerView.messages.first?.readBy, ["Player"])
        XCTAssertEqual(ownerView.typing, ["Player"])
        XCTAssertEqual(ownerView.online, 2)
        let fileInput = TeamChat.Send(id: UUID(), text: "", options: nil, attachment: .init(name: "test.pdf", type: "application/pdf", base64: Data("%PDF-test".utf8).base64EncodedString()))
        try req.content.encode(fileInput)
        _ = try await TeamChat.send(req)
        let group = try await TeamChat.details(req)
        XCTAssertEqual(group.members.count, 2)
        XCTAssertEqual(group.media.first?.name, "test.pdf")
        req.parameters.set("file", to: try XCTUnwrap(group.media.first?.id))
        let received = try await TeamChat.mediaFile(req)
        XCTAssertEqual(received.base64, fileInput.attachment?.base64)
        player.$team.id = nil
        try await player.update(on: app.db)
        req.auth.login(playerUser)
        do { _ = try await TeamChat.snapshot(req); XCTFail("Departed player must lose access") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        do { _ = try await TeamChat.mediaFile(req); XCTFail("Departed player must lose media access") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        req.auth.login(manager)
        let departedView = try await TeamChat.snapshot(req)
        XCTAssertEqual(departedView.typing, [])
        setenv("TEAM_CHAT_ENABLED", "false", 1)
        do { _ = try await TeamChat.snapshot(req); XCTFail("Disabled chat must reject access") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .serviceUnavailable) }
    }
}
