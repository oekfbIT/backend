@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class PlayerRecoveryTests: XCTestCase {
    func testEncryptedRecoveryProofRoundTrip() async throws {
        guard let port = Environment.get("PLAYER_TEST_PORT").flatMap(Int.init),
              Environment.get("PLAYER_RECOVERY_PROOF_KEY_V1") != nil else {
            throw XCTSkip("Requires local MongoDB and an identity proof test key")
        }
        let savedContent = ContentConfiguration.global
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        ContentConfiguration.global.use(encoder: encoder, for: .json)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        ContentConfiguration.global.use(decoder: decoder, for: .json)
        defer { ContentConfiguration.global = savedContent }
        let app = Application(.testing)
        defer { app.shutdown() }
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/recovery_test_\(UUID().uuidString)"), as: .mongo)
        let database = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? database.drop().wait() }
        app.middleware.use(ErrorMiddleware.default(environment: .testing))
        PlayerAccounts.register(app, protected: app)
        let adminRoutes = app.grouped("admin").grouped(Token.authenticator(), User.guardMiddleware())
        PlayerRecovery.registerAdmin(on: adminRoutes)
        adminRoutes.get("attention-counts", use: AdminAttentionCounts.get)

        let admin = User(id: UUID(), userID: "review", type: .admin, firstName: "Admin", lastName: "Test",
            email: "office@example.org", passwordHash: "")
        admin.permissions = [.playersRead, .playersUpdate]
        try await admin.create(on: app.db)
        let session = try admin.createToken(source: .login)
        try await session.create(on: app.db)
        let headers: HTTPHeaders = ["Authorization": "Bearer " + session.value]

        let selectedID = UUID()
        for (id, name) in [(UUID(), "Test Player"), (selectedID, "Selected Profile"), (UUID(), "Another Profile")] {
            let profile = Player(id: id, sid: "123456", image: "https://example.org/player.png", team_oeid: nil,
                email: nil, name: name, number: "", birthday: "1990", teamID: nil, nationality: "AT",
                position: "Feldspieler", eligibility: .Spielberechtigt, registerDate: "", identification: nil, status: true)
            try await profile.create(on: app.db)
        }

        let source = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) + Data(repeating: 42, count: 4 * 1024 * 1024 - 8)
        let input = PlayerRecovery.Input(first_name: "Test", last_name: "Player", birth_date: "1990-01-01",
            nationality: "AT", email: "recovery@example.org", phone: "0123456789", sid: "123456",
            submission_key: UUID(), proof: source.base64EncodedString(), selected_player_id: selectedID)
        var receipts: [String] = []
        for _ in 0..<2 {
            try await app.test(.POST, "player-account/recovery", beforeRequest: { try $0.content.encode(input) }) {
                XCTAssertEqual($0.status, .accepted)
                let receipt = try $0.content.decode(PlayerRecovery.Receipt.self)
                receipts.append(try XCTUnwrap(receipt.trackingToken))
            }
        }
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipts, [receipt, receipt])
        try await app.test(.POST, "player-account/recovery/status", beforeRequest: {
            try $0.content.encode(PlayerRecovery.TrackingRequest(token: receipt))
        }) {
            XCTAssertEqual($0.status, .ok)
            XCTAssertEqual(try $0.content.decode(PlayerRecovery.Progress.self).status, "pending")
            XCTAssertFalse($0.body.string.contains(input.email))
        }
        try await app.test(.POST, "player-account/recovery/status", beforeRequest: {
            try $0.content.encode(PlayerRecovery.TrackingRequest(token: String(receipt.dropLast())))
        }) {
            XCTAssertEqual($0.status, .notFound)
        }
        try await app.test(.GET, "admin/attention-counts", headers: headers) {
            let counts = try $0.content.decode([String: Int].self)
            XCTAssertEqual(counts["recovery"], 1)
            XCTAssertNil(counts["discipline"])
        }
        let id = PlayerAccounts.digest("\(input.submission_key.uuidString)\n\(input.email)\n\(input.sid)")
        let rows = try DisciplineService(db: app.db).collection("player_recovery_cases")
        let stored = try await rows.findOne(["_id": id]).get()
        let ciphertext = try XCTUnwrap(stored?["proof_ciphertext_v1"] as? String)
        XCTAssertNotEqual(ciphertext, input.proof)
        XCTAssertEqual(stored?["selected_player_id"] as? String, selectedID.uuidString)
        try await app.test(.GET, "admin/player-recovery/\(id)/lookup", headers: headers) {
            let matches = try $0.content.decode(PlayerRecovery.ProfileMatches.self)
            XCTAssertEqual(matches.candidates.count, 3)
            XCTAssertEqual(matches.player?.id, selectedID)
        }
        try await app.test(.GET, "admin/player-recovery/\(id)/proof") {
            XCTAssertEqual($0.status, .unauthorized)
        }
        try await app.test(.GET, "admin/player-recovery", headers: headers) {
            let responseDecoder = JSONDecoder()
            responseDecoder.dateDecodingStrategy = .iso8601
            let page = try $0.content.decode(PlayerRecovery.Page.self, using: responseDecoder)
            XCTAssertEqual(page.pending, 1)
            XCTAssertEqual(page.rows.first?.id, id)
            XCTAssertEqual(page.rows.first?.profile_image, "https://example.org/player.png")
            XCTAssertFalse($0.body.string.contains("proof_ciphertext"))
        }
        try await app.test(.GET, "admin/player-recovery/\(id)/proof", headers: headers) {
            XCTAssertEqual($0.status, .ok)
            XCTAssertEqual($0.headers.first(name: .cacheControl), "no-store, private")
            XCTAssertEqual(try $0.content.decode(PlayerRecovery.Proof.self).bytes, input.proof)
        }
        let setupRequest = Request(application: app, method: .POST, url: URI(path: "/player-account/recovery/setup"),
                                   on: app.eventLoopGroup.next())
        var setupCode: String?
        app.storage[EmailController.PlayerInvitationCodeTransport.self] = { email, _, code in
            XCTAssertEqual(email, input.email)
            setupCode = code
        }
        await PlayerRecovery.sendSetupCode(to: input.email, on: setupRequest)
        XCTAssertNil(setupCode)

        let job = PlayerRecoveryMailJob()
        var delivered: [PlayerRecoveryMailJob.Notice] = []
        app.storage[EmailController.RecoveryMailTransport.self] = { recipient, notice in
            XCTAssertEqual(recipient, input.email)
            throw Abort(.badGateway)
        }
        try await job.deliverPending(on: app)
        let retrying = try await rows.findOne(["_id": id]).get()
        XCTAssertNotNil(retrying?[PlayerRecoveryMailJob.Notice.received.dueField] as? Date)
        XCTAssertNil(retrying?[PlayerRecoveryMailJob.Notice.received.sentField])

        app.storage[EmailController.RecoveryMailTransport.self] = { recipient, notice in
            XCTAssertEqual(recipient, input.email)
            delivered.append(notice)
        }
        try await job.deliverPending(on: app)
        XCTAssertTrue(delivered.isEmpty)
        try await job.deliverPending(on: app, now: Date().addingTimeInterval(301))
        XCTAssertEqual(delivered, [.received])
        try await app.test(.POST, "admin/player-recovery/\(id)/decide", headers: headers, beforeRequest: {
            try $0.content.encode(PlayerRecovery.Decision(decision: "approved", reason: nil, player_id: selectedID, confirmed: true))
        }) {
            XCTAssertEqual($0.status, .ok)
        }
        try await app.test(.POST, "player-account/recovery/status", beforeRequest: {
            try $0.content.encode(PlayerRecovery.TrackingRequest(token: receipt))
        }) {
            XCTAssertEqual(try $0.content.decode(PlayerRecovery.Progress.self).status, "approved")
        }
        try await app.test(.GET, "admin/attention-counts", headers: headers) {
            XCTAssertEqual(try $0.content.decode([String: Int].self)["recovery"], 0)
        }
        let reviewed = try await rows.findOne(["_id": id]).get()
        XCTAssertEqual(reviewed?["status"] as? String, "approved")
        XCTAssertNil(reviewed?["proof_ciphertext_v1"])
        try await job.deliverPending(on: app)
        try await job.deliverPending(on: app)
        XCTAssertEqual(delivered, [.received, .approved])

        await PlayerRecovery.sendSetupCode(to: input.email, on: setupRequest)
        let code = try XCTUnwrap(setupCode)
        var activationToken: String?
        try await app.test(.POST, "player-account/redeem-invitation", beforeRequest: {
            try $0.content.encode(["email": input.email, "code": code])
        }) {
            XCTAssertEqual($0.status, .ok)
            activationToken = try $0.content.decode([String: String].self)["token"]
        }
        for type in [LegalDocumentType.privacy, .regeln, .ligaordnung] {
            let section = LegalSection(id: UUID(), documentType: type, heading: "Titel", content: "Text", position: 1)
            try await section.create(on: app.db)
        }
        let terms = try await PlayerAccounts.SignupTerms.current(on: app.db)
        let activation = PlayerAccounts.Activation(token: try XCTUnwrap(activationToken),
            first: "Selected", last: "Profile", phone: input.phone, password: "example password",
            accepted: true, revision: terms.revision)
        try await app.test(.POST, "player-account/activate", beforeRequest: { try $0.content.encode(activation) }) {
            XCTAssertEqual($0.status, .noContent)
        }
        let linked = try await database[PlayerAccounts.links].findOne(["_id": selectedID.uuidString]).get()
        let rawUserID = try XCTUnwrap(linked?["userId"] as? String)
        let user = try await User.find(UUID(uuidString: rawUserID), on: app.db)
        XCTAssertEqual(user?.email, input.email)
        XCTAssertEqual(user?.verified, true)
        setupCode = nil
        await PlayerRecovery.sendSetupCode(to: input.email, on: setupRequest)
        XCTAssertNil(setupCode)
    }
}
