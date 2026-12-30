@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class TeamChatTests: XCTestCase {
    func testShareIdentity() {
        let sender = TeamChat.Member(team: UUID(), user: "a", name: "A", image: nil)
        let item = UUID().uuidString
        let share = TeamChat.Share(kind: .match, id: item, detail: nil, image: nil)
        let key = share.messageID(for: sender)
        XCTAssertEqual(key, TeamChat.Share(kind: .match, id: item.lowercased(), detail: "Final", image: nil).messageID(for: sender))
        XCTAssertNotEqual(key, TeamChat.Share(kind: .highlight, id: item, detail: nil, image: nil).messageID(for: sender))
        XCTAssertNotEqual(key, share.messageID(for: .init(team: sender.team, user: "b", name: "B", image: nil)))
        XCTAssertNotEqual(key, share.messageID(for: .init(team: UUID(), user: sender.user, name: "A", image: nil)))
    }

    func testSharedDestinations() throws {
        for kind in ["news", "player", "team", "match", "league", "highlight"] {
            let data = Data(#"{"id":"12345678-1234-1234-1234-123456789012","text":"Title","share":{"kind":"\#(kind)","id":"abc-123"}}"#.utf8)
            let input = try JSONDecoder().decode(TeamChat.Send.self, from: data)
            try XCTUnwrap(input.share).validate()
        }
        XCTAssertThrowsError(try TeamChat.Share(kind: .news, id: "../admin", detail: nil, image: nil).validate())
        XCTAssertThrowsError(try TeamChat.Share(kind: .team, id: "1", detail: nil, image: "file:///local").validate())
    }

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
        player.bank = false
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
        let input = TeamChat.Send(id: UUID(), text: "Training?", options: ["Ja", "Nein"], poll: .init(multiple: true, allowOptions: true, hideNames: true, endsAt: nil))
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
        try req.content.encode(TeamChat.Ballot(option: 1))
        _ = try await TeamChat.vote(req)
        try req.content.encode(TeamChat.AddOption(text: "Vielleicht"))
        _ = try await TeamChat.addOption(req)
        try req.content.encode(TeamChat.Like(liked: true))
        _ = try await TeamChat.like(req)
        try req.content.encode(TeamChat.Read(message: message.id))
        _ = try await TeamChat.read(req)
        try req.content.encode(TeamChat.Typing(typing: true))
        _ = try await TeamChat.typing(req)
        let read = try await TeamChat.status(req)
        XCTAssertEqual(read.unread, 0)
        req.auth.login(manager)
        let ownerView = try await TeamChat.snapshot(req)
        XCTAssertEqual(ownerView.messages.first?.counts, [1, 1, 0])
        XCTAssertNil(ownerView.messages.first?.voterNames)
        XCTAssertEqual(ownerView.messages.first?.likedBy, ["Player"])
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
        req.auth.login(playerUser)
        let reply = TeamChat.Send(id: UUID(), text: "Bin dabei", options: nil, replyTo: message.id)
        try req.content.encode(reply)
        _ = try await TeamChat.send(req)
        _ = try await TeamChat.send(req)
        let replies = try await TeamChat.snapshot(req).messages.filter { $0.reply != nil }
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?.reply?.id, message.id)
        XCTAssertEqual(replies.first?.reply?.name, "Chat Team")
        XCTAssertEqual(replies.first?.reply?.text, "Training?")
        try req.content.encode(TeamChat.Send(id: UUID(), text: "Antwort", options: nil, replyTo: UUID().uuidString))
        do { _ = try await TeamChat.send(req); XCTFail("Unknown reply target must be rejected") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .notFound) }
        let starts = Date().addingTimeInterval(3600)
        let training = TeamChat.Send(id: UUID(), text: "Training", options: nil,
            appointment: .init(startsAt: starts, endsAt: starts.addingTimeInterval(3600),
                               location: "Sportplatz", notes: nil, reminderMinutes: 30))
        try req.content.encode(training)
        _ = try await TeamChat.send(req)
        let trainingView = try await TeamChat.snapshot(req).messages.first { $0.appointment != nil }
        let trainingID = try XCTUnwrap(trainingView?.id)
        XCTAssertEqual(trainingView?.appointment?.location, "Sportplatz")
        XCTAssertEqual(trainingView?.appointment?.reminderMinutes, 30)
        req.parameters.set("message", to: trainingID)
        req.auth.login(manager)
        try req.content.encode(TeamChat.RSVP(attending: true))
        _ = try await TeamChat.rsvp(req)
        _ = try await TeamChat.rsvp(req)
        req.auth.login(playerUser)
        let joined = try await TeamChat.snapshot(req).messages.first { $0.id == trainingID }
        XCTAssertEqual(joined?.attendees?.map(\.name), ["Chat Team"])
        let teamCalendar = try await TeamChat.calendar(req)
        XCTAssertEqual(teamCalendar.map { $0.event.id }, [trainingID])
        XCTAssertEqual(teamCalendar.first?.attendeeCount, 1)
        XCTAssertEqual(teamCalendar.first?.joined, false)
        let beforeRSVP = try await TeamChat.joinedAppointments(req)
        XCTAssertTrue(beforeRSVP.isEmpty)
        try req.content.encode(TeamChat.RSVP(attending: true))
        _ = try await TeamChat.rsvp(req)
        let joinedCalendar = try await TeamChat.calendar(req)
        XCTAssertEqual(joinedCalendar.first?.joined, true)
        XCTAssertEqual(joinedCalendar.first?.attendeeCount, 2)
        let scheduled = try await TeamChat.joinedAppointments(req)
        XCTAssertEqual(scheduled.map(\.id), [trainingID])
        let details = try await TeamChat.appointmentDetails(req)
        XCTAssertEqual(details.event.appointment.location, "Sportplatz")
        XCTAssertEqual(Set(details.attendees.map(\.name)), Set(["Player", "Chat Team"]))
        try req.content.encode(TeamChat.RSVP(attending: false))
        _ = try await TeamChat.rsvp(req)
        let afterWithdrawal = try await TeamChat.joinedAppointments(req)
        XCTAssertTrue(afterWithdrawal.isEmpty)
        req.auth.login(manager)
        try req.content.encode(TeamChat.RSVP(attending: false))
        _ = try await TeamChat.rsvp(req)
        req.auth.login(playerUser)
        let withdrawn = try await TeamChat.snapshot(req).messages.first { $0.id == trainingID }
        XCTAssertEqual(withdrawn?.attendees?.count, 0)
        let opponent = Team(sid: "opponent", userId: nil, leagueId: UUID(), leagueCode: nil, points: 0, coverimg: "", logo: "", teamName: "Opponent", foundationYear: nil, membershipSince: nil, averageAge: nil, coach: nil, trikot: Trikot(home: "", away: ""), usremail: nil, usrpass: nil, usrtel: nil)
        try await opponent.create(on: app.db)
        let fixture = try Match(details: .init(gameday: 1, date: starts, location: "Sportplatz"),
            homeTeamId: teamID, awayTeamId: opponent.requireID(), homeBlanket: nil, awayBlanket: nil,
            score: .init(home: 0, away: 0), status: .pending)
        try await fixture.create(on: app.db)
        req.parameters.set("id", to: try fixture.requireID().uuidString)
        let disabled = try await TeamChat.nextMatch(req).fixture
        XCTAssertEqual(disabled?.away.name, "Opponent")
        XCTAssertEqual(disabled?.canJoin, false)
        do { _ = try await TeamChat.joinNextMatch(req); XCTFail("Default policy must prevent joining") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        try req.content.encode(TeamChat.LineupSettings(selfManaged: true))
        do { _ = try await TeamChat.updateLineupSettings(req); XCTFail("Players must not change the policy") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        req.auth.login(manager)
        _ = try await TeamChat.updateLineupSettings(req)
        req.auth.login(playerUser)
        let enabled = try await TeamChat.nextMatch(req).fixture
        XCTAssertEqual(enabled?.canJoin, true)
        _ = try await TeamChat.joinNextMatch(req)
        _ = try await TeamChat.joinNextMatch(req)
        let listed = try await TeamChat.nextMatch(req).fixture
        XCTAssertEqual(listed?.joined, true)
        XCTAssertEqual(listed?.homeLineup.map(\.number), [1])
        let storedFixture = try await Match.find(fixture.requireID(), on: app.db)
        let fullFixture = try XCTUnwrap(storedFixture)
        fullFixture.homeBlanket?.players = (1...12).map { number in
            PlayerOverview(id: UUID(), sid: "full-\(number)", name: "Player \(number)", number: number)
        }
        try await fullFixture.update(on: app.db)
        let full = try await TeamChat.nextMatch(req).fixture
        XCTAssertEqual(full?.homeLineup.count, 12)
        XCTAssertEqual(full?.canJoin, false)
        do { _ = try await TeamChat.joinNextMatch(req); XCTFail("The lineup cannot exceed 12 players") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .conflict) }
        let joinDate = Date().addingTimeInterval(1)
        let transfer = Transfer(team: teamID, player: try player.requireID(), status: .angenommen,
            playerName: player.name, playerImage: "", teamName: team.teamName, teamImage: "")
        transfer.completedAt = joinDate
        try await transfer.create(on: app.db)
        // Older transfers lack the join timestamp on the player document.
        player.teamJoinedAt = nil
        try await player.update(on: app.db)
        let justJoined = try await TeamChat.snapshot(req)
        XCTAssertTrue(justJoined.messages.isEmpty)
        XCTAssertEqual(justJoined.unread, 0)
        do { _ = try await TeamChat.mediaFile(req); XCTFail("Pre-join attachments must not be accessible") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .notFound) }
        let welcomeID = UUID()
        let afterJoining = TeamChat.Entry(_id: welcomeID.uuidString, team: teamID.uuidString,
            sender: try manager.requireID().uuidString, name: team.teamName, image: nil,
            text: "Welcome", options: nil, created: joinDate.addingTimeInterval(1))
        try await DisciplineService(db: app.db).insertOnce(TeamChat.messages, id: welcomeID,
            fields: try BSONEncoder().encode(afterJoining))
        let welcome = try await TeamChat.snapshot(req)
        XCTAssertEqual(welcome.messages.map(\.id), [afterJoining._id])
        XCTAssertEqual(welcome.unread, 1)
        player.teamJoinedAt = joinDate
        try await player.update(on: app.db)
        try req.content.encode(TeamChat.Read(message: afterJoining._id))
        _ = try await TeamChat.read(req)
        let afterReading = try await TeamChat.status(req)
        XCTAssertEqual(afterReading.unread, 0)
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

        let shared = TeamChat.Share(kind: .team, id: teamID.uuidString, detail: nil, image: nil)
        for _ in 0..<2 {
            try req.content.encode(TeamChat.Send(id: UUID(), text: "Team", options: nil, share: shared))
            _ = try await TeamChat.send(req)
        }
        let shares = try await TeamChat.snapshot(req).messages.filter { $0.share?.id == shared.id }
        XCTAssertEqual(shares.count, 1)
        req.url.query = "kind=team&item=" + shared.id
        let sentStatus = try await TeamChat.status(req)
        XCTAssertEqual(sentStatus.sent, true)
        setenv("TEAM_CHAT_ENABLED", "false", 1)
        do { _ = try await TeamChat.snapshot(req); XCTFail("Disabled chat must reject access") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .serviceUnavailable) }
    }
}
