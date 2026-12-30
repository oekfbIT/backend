@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class PlayerAccountTests: XCTestCase {
    func testAppLoginRoleMatrix() {
        for account: UserType in [.team, .referee, .player, .admin, .manager] {
            XCTAssertEqual(AppController.permitsLogin(account, role: nil), [.team, .referee, .player].contains(account))
            for role in ["team", "referee", "player", "admin", "manager", "", "unknown"] {
                let allowed = account.rawValue == role && account != .admin && account != .manager
                XCTAssertEqual(AppController.permitsLogin(account, role: role), allowed, "\(account) / \(role)")
            }
        }
    }

    func testTeamRegistrationRequiresBirthday() throws {
        let payload = RegisterTeamPlayerRequest(teamID: UUID(), name: "Player", email: "player@example.org",
            birthday: "2000-02-29", playerImage: File(data: ByteBuffer(), filename: "player.jpg"), removeBackground: false)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        fields.removeValue(forKey: "birthday")
        let data = try JSONSerialization.data(withJSONObject: fields)
        XCTAssertThrowsError(try JSONDecoder().decode(RegisterTeamPlayerRequest.self, from: data)) {
            guard case DecodingError.keyNotFound(let key, _) = $0 else { return XCTFail("Unexpected error: \($0)") }
            XCTAssertEqual(key.stringValue, "birthday")
        }
    }

    func testActivationPreservesBirthday() throws {
        let player = Player()
        player.birthday = "2000-02-29"
        let details = PlayerAccounts.RegistrationDetails(number: "9", birthday: "2000-02-29", nationality: "AT", position: "Tormann")
        try details.apply(to: player)
        XCTAssertEqual(player.birthday, "2000-02-29")
        player.birthday = "2000-02-28"
        XCTAssertThrowsError(try details.apply(to: player))
        for existing in ["", "2000"] {
            player.birthday = existing
            for invalid in ["", "2000", "2000-02-30"] {
                let input = PlayerAccounts.RegistrationDetails(number: "9", birthday: invalid, nationality: "AT", position: "Tormann")
                XCTAssertThrowsError(try input.apply(to: player))
                XCTAssertEqual(player.birthday, existing)
            }
            try details.apply(to: player)
            XCTAssertEqual(player.birthday, "2000-02-29")
        }
    }

    func testPlayerBirthdayValidation() throws {
        let now = Date(timeIntervalSince1970: 1_704_067_200) // 2024-01-01
        for invalid in ["", " ", "1998", "1998-2-03", "1998-02-29", "2000-04-31",
                        "0000-01-01", "2024-01-01", "2025-01-01", "2000-01-01T00:00:00Z"] {
            XCTAssertThrowsError(try Player.validateBirthday(invalid, now: now)) {
                XCTAssertEqual(($0 as? Abort)?.status, .badRequest)
            }
        }
        try Player.validateBirthday("2000-02-29", now: now)
    }

    func testValidationAndPrivateDecisions() throws {
        XCTAssertEqual(try PlayerAccounts.address(" User@Example.org "), "user@example.org")
        XCTAssertThrowsError(try PlayerAccounts.address("a@b.c\nBcc: other@example.org"))
        XCTAssertThrowsError(try PlayerAccounts.phone("----()"))
        XCTAssertEqual(try PlayerAccounts.phone("+43 660 1234567"), "+43 660 1234567")
        let id = UUID()
        let verdict = DisciplinaryVerdict(kind: .warning, reason: "Test", amountCents: nil, startsAt: nil, endsAt: nil)
        let decision = DisciplinaryDecision(verdict: verdict, issuedAt: Date(), authorId: UUID())
        var subject = DisciplinarySubject(playerId: id, teamId: UUID(), name: "One", number: 1, side: .home)
        var review = DisciplinaryReview(recordingId: nil, incidentType: nil, minute: nil, subjects: [subject])
        XCTAssertTrue(PlayerAccounts.decisions(review, for: id).isEmpty)
        subject.provisional = decision
        let repliedAt = Date()
        subject.replyBy = repliedAt.addingTimeInterval(3600)
        subject.reply = .init(text: "Private team statement", receivedAt: repliedAt, authorId: UUID())
        review.subjects = [subject]
        XCTAssertTrue(PlayerAccounts.decisions(review, for: UUID()).isEmpty)
        let playerDecision = try XCTUnwrap(PlayerAccounts.decisions(review, for: id).first)
        XCTAssertFalse(playerDecision.final)
        XCTAssertEqual(playerDecision.replyBy, subject.replyBy)
        XCTAssertEqual(playerDecision.replyReceivedAt, repliedAt)
        let payload = String(decoding: try JSONEncoder().encode(playerDecision), as: UTF8.self)
        XCTAssertFalse(payload.contains("Private team statement"))
    }

    func testInvitationTokenIgnoresCopiedEdgeCharacters() throws {
        let token = UUID().uuidString + UUID().uuidString
        XCTAssertEqual(try PlayerAccounts.invitationToken(token), token)
        XCTAssertEqual(try PlayerAccounts.invitationToken("  " + token + "\\" + "\n"), token)
        XCTAssertThrowsError(try PlayerAccounts.invitationToken(String(token.dropLast())))
    }

    func testInvitationAndAccount() async throws {
        guard let port = Environment.get("PLAYER_TEST_PORT").flatMap(Int.init) else { throw XCTSkip("Requires local MongoDB") }
        let app = Application(.testing)
        let dbName = "player_test_" + UUID().uuidString
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(dbName)"), as: .mongo)
        let db = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? db.drop().wait(); app.shutdown() }
        app.passwords.use(.bcrypt)
        app.middleware.use(ErrorMiddleware.default(environment: .testing))
        try await PlayerAccountIndexes().prepare(on: app.db)
        PlayerAccounts.register(app, protected: app.grouped(Token.authenticator(), User.guardMiddleware()))
        try AppController(path: "app").setupAuthRoutes(on: app.grouped("app"))
        let id = UUID()
        let player = Player(id: id, sid: "1", image: nil, team_oeid: nil, email: nil, name: "Ada Test",
                            number: "9", birthday: "", teamID: nil, nationality: "", position: "", eligibility: .Spielberechtigt,
                            registerDate: "", identification: nil, status: true, bank: false)
        try await player.create(on: app.db)
        let admin = User(id: UUID(), userID: "test", type: .admin, firstName: "Admin", lastName: "Test",
                         email: "office@example.org", passwordHash: "")
        admin.permissions = [.playersUpdate]
        try await admin.create(on: app.db)
        let session = try admin.createToken(source: .login)
        try await session.create(on: app.db)
        let headers: HTTPHeaders = ["Authorization": "Bearer " + session.value]
        var token = ""
        app.storage[EmailController.PlayerMailTransport.self] = { _, value in token = value }
        let invite = "player-account/\(id)/invite"
        let email = "ada@example.org"
        try await app.test(.POST, invite, headers: headers, beforeRequest: { try $0.content.encode(["email": email]) }) {
            XCTAssertEqual($0.status, .noContent)
        }
        XCTAssertEqual(token.count, 72)
        for type in [LegalDocumentType.privacy, .regeln, .ligaordnung] {
            let section = LegalSection(id: UUID(), documentType: type, heading: "Titel", content: "Text", position: 1)
            try await section.create(on: app.db)
        }
        let original = token
        let user = User(id: UUID(), userID: "team", type: .team, firstName: "Team", lastName: "Test",
                        email: "team@example.org", passwordHash: "")
        try await user.create(on: app.db)
        let team = Team(id: UUID(), sid: "TEST", userId: user.id, leagueId: nil, leagueCode: nil, points: 0,
            coverimg: "", logo: "", teamName: "Test Team", foundationYear: nil, membershipSince: nil,
            averageAge: "0", coach: nil, captain: nil, trikot: Trikot(home: "", away: ""), balance: 0,
            usremail: user.email, usrpass: nil, usrtel: nil)
        try await team.create(on: app.db)
        let teamSession = try user.createToken(source: .login)
        try await teamSession.create(on: app.db)
        let teamHeaders: HTTPHeaders = ["Authorization": "Bearer " + teamSession.value]
        try app.test(.GET, invite, headers: teamHeaders) { XCTAssertEqual($0.status, .forbidden) }
        let initialToken = token
        try await FeeService(database: app.db).seed()
        app.storage[PlayerAccounts.UploadTransport.self] = { _, path in "https://example.org/" + path }
        let service = AppController(path: "app")
        app.grouped(Token.authenticator(), User.guardMiddleware()).post("app", "register", "team", use: service.registerTeamPlayer)
        for (address, status) in [("bad", HTTPStatus.badRequest), ("Rookie@example.org", .ok), ("rookie@example.org", .conflict)] {
            let payload = try RegisterTeamPlayerRequest(teamID: team.requireID(), name: "New Player", email: address, birthday: "1998-07-14",
                playerImage: File(data: ByteBuffer(bytes: [255,216,255]), filename: "portrait.jpg"), removeBackground: false)
            try app.test(.POST, "app/register/team", headers: teamHeaders, beforeRequest: {
                try $0.content.encode(payload, as: .formData)
            }) { XCTAssertEqual($0.status, status, $0.body.string) }
        }
        XCTAssertNotEqual(initialToken, token)
        let rosterEntry = try await Player.query(on: app.db).filter(\.$email == "rookie@example.org").first()
        let statusPath = "player-account/" + (try XCTUnwrap(rosterEntry?.id)).uuidString + "/invite"
        try app.test(.GET, statusPath, headers: teamHeaders) {
            let state = try $0.content.decode(PlayerAccounts.InvitationStatus.self)
            XCTAssertFalse(state.active)
            XCTAssertTrue(state.pending)
        }
        let termsForSignup = try await PlayerAccounts.SignupTerms.current(on: app.db)
        var activation = PlayerAccounts.Activation(token: token, first: "New", last: "Player", phone: "0123456789",
            password: "example-12345", accepted: true, revision: termsForSignup.revision)
        try app.test(.POST, "player-account/activate", beforeRequest: { try $0.content.encode(activation) }) {
            XCTAssertEqual($0.status, .badRequest)
        }
        activation.details = .init(number: "8", birthday: "1998-07-14", nationality: "Österreich", position: "Tormann")
        let upload = try PlayerAccounts.RegistrationUpload(payload: String(decoding: JSONEncoder().encode(activation), as: UTF8.self),
            identification: File(data: ByteBuffer(string: "%PDF-1.4"), filename: "id.pdf"))
        try app.test(.POST, "player-account/activate", beforeRequest: { try $0.content.encode(upload, as: .formData) }) {
            XCTAssertEqual($0.status, .noContent, $0.body.string)
        }
        let registered = try await Player.query(on: app.db).filter(\.$email == "rookie@example.org").first()
        XCTAssertEqual(registered?.eligibility, .Warten)
        let pendingPlayer = try XCTUnwrap(registered)
        XCTAssertThrowsError(try YellowCardSuspension.requireEligible(pendingPlayer, for: Match(), at: Date()))
        pendingPlayer.eligibility = .Abgelehnt
        XCTAssertThrowsError(try YellowCardSuspension.requireEligible(pendingPlayer, for: Match(), at: Date()))
        XCTAssertEqual(registered?.hasCompleteEligibilityApplication, true)
        XCTAssertEqual(registered?.number, "8")
        XCTAssertEqual(registered?.birthday, "1998-07-14")
        try app.test(.GET, statusPath, headers: teamHeaders) {
            let state = try $0.content.decode(PlayerAccounts.InvitationStatus.self)
            XCTAssertTrue(state.active)
            XCTAssertFalse(state.pending)
        }
        try app.test(.POST, statusPath, headers: teamHeaders, beforeRequest: {
            try $0.content.encode(["email": "other@example.org"])
        }) { XCTAssertEqual($0.status, .conflict) }
        let invoices = try await Rechnung.query(on: app.db).count()
        XCTAssertEqual(invoices, 1)
        let links = db[PlayerAccounts.links]
        _ = try await links.updateOne(where: ["_id": id.uuidString], to: ["$unset": ["sent": 1] as Document]).get()
        for expected in [HTTPStatus.forbidden, .noContent] {
            try await app.test(.POST, invite, headers: teamHeaders, beforeRequest: { try $0.content.encode(["email": email]) }) {
                XCTAssertEqual($0.status, expected)
            }
            player.$team.id = team.id
            try await player.update(on: app.db)
        }
        try await app.test(.POST, "player-account/preview", beforeRequest: { try $0.content.encode(["token": original]) }) {
            XCTAssertEqual($0.status, .gone)
        }
        let input = ["token": token, "phone": "+43123456789", "first": "Ada", "last": "Test", "password": "test-password"]
        try await app.test(.POST, "player-account/preview", beforeRequest: { try $0.content.encode(input) }) {
            XCTAssertEqual($0.status, .ok)
        }
        let terms = try await PlayerAccounts.SignupTerms.current(on: app.db)
        for expected in [HTTPStatus.badRequest, .conflict, .noContent, .gone] {
            let input = PlayerAccounts.Activation(token: token, first: "Ada", last: "Test", phone: input["phone"],
                password: input["password"], accepted: expected != .badRequest,
                revision: expected == .conflict ? "outdated" : terms.revision)
            try await app.test(.POST, "player-account/activate", beforeRequest: { try $0.content.encode(input) }) {
                XCTAssertEqual($0.status, expected)
            }
        }
        let receipt = try await links.findOne(["_id": id.uuidString]).get()
        XCTAssertEqual(receipt?["legalRevision"] as? String, terms.revision)
        XCTAssertNotNil(receipt?["legalAcceptedAt"])
        let saved = try await Player.find(id, on: app.db)
        XCTAssertEqual(saved?.email, email)
        var auth = HTTPHeaders()
        auth.basicAuthorization = .init(username: email, password: "test-password")
        for role in ["team", "referee", "admin", "manager", "unknown"] {
            try await app.test(.POST, "app/auth/login?role=\(role)", headers: auth) {
                XCTAssertEqual($0.status, .forbidden)
            }
        }
        try await app.test(.POST, "app/auth/login?role=player", headers: auth) {
            let login = try $0.content.decode(AppSession.self)
            XCTAssertEqual(login.user.type, .player)
            auth = ["Authorization": "Bearer " + login.token]
        }
        try await app.test(.GET, "player-account/me", headers: auth) {
            let account = try $0.content.decode(PlayerAccounts.Account.self)
            XCTAssertEqual(account.phone, input["phone"])
            XCTAssertTrue(account.inbox.isEmpty)
        }
        try await app.test(.POST, invite, headers: auth) { XCTAssertEqual($0.status, .forbidden) }
        _ = try await links.updateOne(where: ["_id": id.uuidString], to: ["$unset": ["sent": 1] as Document]).get()
        try await app.test(.PATCH, "player-account/me", headers: auth, beforeRequest: {
            try $0.content.encode(["email":"new@example.org", "phone":"0123456789"])
        }) { XCTAssertEqual($0.status, .noContent) }
        XCTAssertNotEqual(input["token"], token)
        _ = try await links.updateOne(where: ["_id": id.uuidString], to: ["$set": ["expires": Date.distantPast] as Document]).get()
        try await app.test(.POST, "player-account/activate", beforeRequest: { try $0.content.encode(["token":token]) }) {
            XCTAssertEqual($0.status, .gone)
        }
        _ = try await links.updateOne(where: ["_id": id.uuidString], to: ["$set": ["expires": Date().addingTimeInterval(60)] as Document]).get()
        try await app.test(.POST, "player-account/activate", beforeRequest: { try $0.content.encode(["token":token]) }) {
            XCTAssertEqual($0.status, .noContent)
        }
        let updated = try await Player.find(id, on: app.db)
        XCTAssertEqual(updated?.email, "new@example.org")
        try await app.test(.GET, "player-account/me", headers: auth) {
            let account = try $0.content.decode(PlayerAccounts.Account.self)
            XCTAssertEqual(account.phone, "0123456789")
            XCTAssertEqual(account.email, updated?.email)
        }
        let opponent = Team(id: UUID(), sid: "OTHER", userId: nil, leagueId: nil, leagueCode: nil, points: 0,
            coverimg: "", logo: "", teamName: "Opponent", foundationYear: nil, membershipSince: nil,
            averageAge: "0", coach: nil, captain: nil, trikot: Trikot(home: "", away: ""), balance: 0,
            usremail: nil, usrpass: nil, usrtel: nil)
        try await opponent.create(on: app.db)
        let game = try Match(id: UUID(), details: .init(gameday: 3, date: Date().addingTimeInterval(3600)),
            homeTeamId: opponent.requireID(), awayTeamId: team.requireID(), homeBlanket: nil, awayBlanket: nil,
            score: .init(home: 0, away: 0), status: .pending)
        try await game.create(on: app.db)
        let path = "player-account/lineup/" + (try game.requireID()).uuidString
        try app.test(.PUT, path, headers: auth, beforeRequest: { try $0.content.encode(["number": 9]) }) {
            XCTAssertEqual($0.status, .forbidden)
        }
        let settings = Request(application: app, on: app.eventLoopGroup.next())
        settings.auth.login(user)
        settings.parameters.set("teamId", to: try team.requireID().uuidString)
        try settings.content.encode(TeamChat.LineupSettings(selfManaged: true))
        _ = try await TeamChat.updateLineupSettings(settings)
        for n in [0, 9, 17] {
            try app.test(.PUT, path, headers: auth, beforeRequest: { try $0.content.encode(["number": n]) }) {
                XCTAssertEqual($0.status, n == 0 ? .badRequest : .noContent, $0.body.string)
            }
        }
        try app.test(.PATCH, "player-account/health", headers: auth, beforeRequest: {
            try $0.content.encode(["status": "injured"])
        }) { XCTAssertEqual($0.status, .noContent, $0.body.string) }
        try app.test(.GET, "player-account/dashboard", headers: auth) {
            XCTAssertEqual($0.status, .ok, $0.body.string)
            let dashboard = try $0.content.decode(PlayerAccounts.Dashboard.self)
            XCTAssertEqual(dashboard.health, .injured)
            XCTAssertFalse(dashboard.seasonTransferUsed)
            XCTAssertEqual(dashboard.fixture?.number, 17)
            XCTAssertEqual(dashboard.fixture?.away.id, team.id)
        }
        try app.test(.DELETE, path, headers: auth) { XCTAssertEqual($0.status, .noContent) }
        let result = try await Match.find(game.id, on: app.db)
        XCTAssertEqual(result?.awayBlanket?.players.count, 0)
        XCTAssertNil(result?.homeBlanket)
        game.status = .first
        try await game.update(on: app.db)
        try app.test(.PUT, path, headers: auth, beforeRequest: { try $0.content.encode(["number": 7]) }) {
            XCTAssertEqual($0.status, .conflict)
        }
        try await app.test(.POST, "player-account/logout", headers: auth) { XCTAssertEqual($0.status, .noContent) }
        try await app.test(.GET, "player-account/me", headers: auth) { XCTAssertEqual($0.status, .unauthorized) }
    }
}
