@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class PlayerPoolTests: XCTestCase {
    func testPoolFeeRequiresMatchingConfirmedStripePayment() throws {
        let checkout = PlayerPool.Checkout(attempt: "fixture", amountMinor: 1000, livemode: false, created: Date())
        let row = PlayerPool.PaidRegistration(_id: "registration", first: "A", last: "B", checkout: checkout,
            paidAt: Date(), paymentIntent: "pi_pool", feeMinor: nil, netAmountMinor: nil)
        func intent(_ id: String = "pi_pool", live: Bool = false, net: Int? = 960) throws -> TeamStripeIntent {
            var charge: [String: Any] = ["id": "ch_pool"]
            if let net {
                charge["balance_transaction"] = ["id": "txn_pool", "amount": 1000,
                    "currency": "eur", "fee": 40, "net": net] as [String: Any]
            }
            let data = try JSONSerialization.data(withJSONObject: ["id": id, "amount": 1000,
                "amount_received": 1000, "currency": "eur", "status": "succeeded", "livemode": live,
                "metadata": [:], "latest_charge": charge] as [String: Any])
            return try JSONDecoder().decode(TeamStripeIntent.self, from: data)
        }
        XCTAssertEqual(try row.verifiedBalance(intent())?.fee, 40)
        XCTAssertNil(try row.verifiedBalance(intent(net: nil)))
        XCTAssertThrowsError(try row.verifiedBalance(intent("pi_other")))
        XCTAssertThrowsError(try row.verifiedBalance(intent(live: true)))
        XCTAssertThrowsError(try row.verifiedBalance(intent(net: 999)))
    }

    func testDuplicateIdentityNormalizesNamesAndBirthdates() {
        XCTAssertEqual(PlayerPool.nameTokens("  José Groß "), PlayerPool.nameTokens("GROSS, Jose"))
        XCTAssertEqual(PlayerPool.birthParts("1995-02-13"), PlayerPool.birthParts("13.02.1995"))
        XCTAssertEqual(PlayerPool.birthParts("1995-02-13T00:00:00Z"), [1995, 2, 13])
        XCTAssertEqual(PlayerPool.birthParts("1995"), [1995])
        XCTAssertNotEqual(PlayerPool.birthParts("1995"), PlayerPool.birthParts("1995-02-13"))
    }

    func testNationalityUsesCountryCodesAndMatchesLegacyProfiles() {
        XCTAssertEqual(PlayerPool.nationalityCode(" at "), "AT")
        XCTAssertEqual(PlayerPool.nationalityCode("Österreich"), "AT")
        XCTAssertEqual(PlayerPool.nationalityCode("Austria"), "AT")
        XCTAssertEqual(PlayerPool.nationalityCode("Kosovo"), "XK")
        XCTAssertNil(PlayerPool.nationalityCode("ZZ"))
        XCTAssertNil(PlayerPool.nationalityCode("Freitext"))
        XCTAssertTrue(PlayerPool.sameNationality("AT", "Österreich"))
        XCTAssertFalse(PlayerPool.sameNationality("AT", "Australia"))
    }

    func testRegistrationFeeDefaultsToTenEuros() throws {
        XCTAssertEqual(FeeSettings.defaults[FeeKey.playerPoolRegistration.rawValue], 1000)
        XCTAssertNoThrow(try FeeSettings.validate(FeeSettings.defaults))
        XCTAssertEqual(FeeSettings.defaults[FeeKey.playerRegistration.rawValue], 500)
    }

    func testCheckoutMustMatchTheAccountAmountAndAttempt() throws {
        let config = try TeamStripeConfiguration { key in
            ["STRIPE_MODE": "sandbox", "STRIPE_SANDBOX_SECRET_KEY": "sk_test_example",
             "STRIPE_SANDBOX_PUBLISHABLE_KEY": "pk_test_example", "STRIPE_SANDBOX_WEBHOOK_SECRET": "whsec_example"][key]
        }
        let row = PlayerPool.Registration(_id: UUID().uuidString, first: "A", last: "B",
            nationality: "Österreich", birthday: "1998-07-14", email: "sample@example.org",
            phone: "0123456789", created: Date(), status: "draft")
        let checkout = PlayerPool.Checkout(attempt: UUID().uuidString, amountMinor: 1000, livemode: false,
            created: Date(), sessionId: "cs_test_registration")
        func session(_ id: String, reference: String, amount: Int, attempt: String) -> TeamStripeCheckoutSession {
            TeamStripeCheckoutSession(id: id, mode: "payment", amount_total: amount, currency: "eur", livemode: false,
                client_reference_id: reference, customer: nil, metadata: ["kind": PlayerPool.stripeKind,
                    "attempt": attempt, "registration_id": row._id], status: "complete", payment_status: "paid",
                payment_intent: nil, url: nil, expires_at: 0)
        }
        XCTAssertNoThrow(try PlayerPool.validate(session("cs_test_registration", reference: row._id, amount: 1000, attempt: checkout.attempt),
            row: row, checkout: checkout, config: config))
        for invalid in [
            session("cs_test_different", reference: row._id, amount: 1000, attempt: checkout.attempt),
            session("cs_test_registration", reference: UUID().uuidString, amount: 1000, attempt: checkout.attempt),
            session("cs_test_registration", reference: row._id, amount: 999, attempt: checkout.attempt),
            session("cs_test_registration", reference: row._id, amount: 1000, attempt: UUID().uuidString),
        ] {
            XCTAssertThrowsError(try PlayerPool.validate(invalid, row: row, checkout: checkout, config: config))
        }
    }

    func testRegistrationReviewOnStandaloneMongo() async throws {
        guard let port = Environment.get("PLAYER_POOL_TEST_PORT").flatMap(Int.init) else { throw XCTSkip("Requires local MongoDB") }
        let app = Application(.testing)
        let dbName = "player_pool_test_" + UUID().uuidString
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(dbName)"), as: .mongo)
        let db = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? db.drop().wait(); app.shutdown() }
        app.passwords.use(.bcrypt)
        app.middleware.use(ErrorMiddleware.default(environment: .testing))
        PlayerPool.register(app, app.grouped(Token.authenticator(), User.guardMiddleware()))
        let blocked = Player(id: UUID(), sid: "1", image: nil, team_oeid: nil, email: nil, name: "Ada Beispiel",
            number: "9", birthday: "1998", teamID: nil, nationality: "Österreich", position: "Feldspieler",
            eligibility: .Gesperrt, registerDate: "", identification: nil, status: true)
        try await blocked.create(on: app.db)
        try await FeeService(database: app.db).seed()
        let admin = User(id: UUID(), userID: "review", type: .admin, firstName: "Admin", lastName: "Test",
            email: "office@example.org", passwordHash: "")
        admin.permissions = [.playersRead, .playersUpdate]
        try await admin.create(on: app.db)
        let adminToken = try admin.createToken(source: .login)
        try await adminToken.create(on: app.db)
        let adminHeaders: HTTPHeaders = ["Authorization": "Bearer " + adminToken.value]
        var sent: [String] = []
        var mailAvailable = false
        app.storage[EmailController.PoolMailTransport.self] = { _, _, body in
            guard mailAvailable else { throw Abort(.badGateway) }
            sent.append(body)
        }
        app.storage[PlayerAccounts.UploadTransport.self] = { _, _ in "https://example.org/portrait.jpg" }
        let input = PlayerPool.Input(first: "Ada", last: "Beispiel", nationality: "at", birthday: "1998-07-14",
            email: "candidate@example.org", phone: "0123456789", password: "example-12345", privacyAccepted: true)
        for acceptance in [nil, false] as [Bool?] {
            var withoutConsent = input
            withoutConsent.privacyAccepted = acceptance
            try app.test(.POST, "player-account/pool", beforeRequest: { try $0.content.encode(withoutConsent) }) {
                XCTAssertEqual($0.status, .badRequest)
            }
        }
        let accountBeforeConsent = try await User.query(on: app.db).filter(\.$email == input.email).first()
        XCTAssertNil(accountBeforeConsent)
        for _ in 0..<2 {
            try app.test(.POST, "player-account/pool", beforeRequest: { try $0.content.encode(input) }) { res in
                XCTAssertEqual(res.status, .created, res.body.string)
            }
        }
        let found = try await User.query(on: app.db).filter(\.$email == input.email).first()
        let user = try XCTUnwrap(found)
        let id = try user.requireID()
        let savedRegistration = try await PlayerPool.lookup(id.uuidString, on: app.db)
        XCTAssertEqual(savedRegistration.nationality, "AT")
        XCTAssertNotNil(savedRegistration.privacyAcceptedAt)
        let session = try user.createToken(source: .login)
        try await session.create(on: app.db)
        let headers: HTTPHeaders = ["Authorization": "Bearer " + session.value]
        try app.test(.POST, "player-account/pool/submit", headers: headers) { XCTAssertEqual($0.status, .forbidden) }
        let sendInitial = "player-account/pool/send-code?initial=true"
        try app.test(.POST, sendInitial, headers: headers) { XCTAssertEqual($0.status, .badGateway) }
        let failedDelivery = try await PlayerPool.lookup(id.uuidString, on: app.db)
        XCTAssertNil(failedDelivery.verificationSentAt)
        mailAvailable = true
        for _ in 0..<2 {
            try app.test(.POST, sendInitial, headers: headers) { XCTAssertEqual($0.status, .noContent, $0.body.string) }
        }
        XCTAssertEqual(sent.count, 1)
        try app.test(.GET, "player-account/pool", headers: headers) {
            XCTAssertNotNil(try $0.content.decode(PlayerPool.Status.self).verificationSentAt)
        }
        try app.test(.POST, "player-account/pool/send-code", headers: headers) {
            XCTAssertEqual($0.status, .tooManyRequests)
        }
        let pin = try XCTUnwrap(sent.last?.split(separator: " ").dropFirst(3).first?.prefix(8))
        try app.test(.POST, "player-account/pool/verify", headers: headers, beforeRequest: {
            try $0.content.encode(PlayerPool.Code(code: String(pin)))
        }) { XCTAssertEqual($0.status, .noContent, $0.body.string) }
        let verified = try await User.find(id, on: app.db)
        XCTAssertEqual(verified?.verified, true)
        _ = try await DisciplineService(db: app.db).set(PlayerPool.registrations, where: ["_id": id.uuidString],
            changes: ["$set": ["paidAt": Date()] as Document])
        let files = PlayerPool.Files(portrait: File(data: ByteBuffer(bytes: [255, 216, 255]), filename: "portrait.jpg"),
            identification: File(data: ByteBuffer(string: "%PDF-"), filename: "id.pdf"))
        try app.test(.POST, "player-account/pool/submit", headers: headers, beforeRequest: {
            try $0.content.encode(files, as: .formData)
        }) { XCTAssertEqual($0.status, .noContent, $0.body.string) }
        try app.test(.GET, "admin/player-pool", headers: headers) { XCTAssertEqual($0.status, .forbidden) }
        try app.test(.GET, "admin/player-pool", headers: adminHeaders) {
            let row = try XCTUnwrap($0.content.decode([PlayerPool.Review].self).first)
            XCTAssertEqual(row.candidates.first?.id, blocked.id)
            XCTAssertEqual(row.candidates.first?.eligibility, .Gesperrt)
        }
        let document = "admin/player-pool/\(id)/document/identification"
        try app.test(.GET, document, headers: adminHeaders) {
            XCTAssertEqual(try $0.content.decode(PlayerPool.ReviewDocument.self).mimeType, "application/pdf")
        }
        let decision = "admin/player-pool/\(id)/decision"
        try app.test(.POST, decision, headers: adminHeaders, beforeRequest: {
            try $0.content.encode(PlayerPool.Decision(approved: true, reason: nil, reviewedCandidates: false, identificationReviewed: true))
        }) { XCTAssertEqual($0.status, .conflict) }
        let reason = "Bitte kontaktiere uns wegen des bestehenden Spielerprofils."
        try app.test(.POST, decision, headers: adminHeaders, beforeRequest: {
            try $0.content.encode(PlayerPool.Decision(approved: false, reason: reason, reviewedCandidates: true))
        }) {
            XCTAssertEqual($0.status, .ok, $0.body.string)
            XCTAssertEqual(try $0.content.decode(PlayerPool.Review.self).decisionReason, reason)
        }
        XCTAssertEqual(sent.last, reason)
        try app.test(.GET, document, headers: adminHeaders) { XCTAssertEqual($0.status, .notFound) }

        let approvedInput = PlayerPool.Input(first: "Leon", last: "Neu", nationality: "Österreich", birthday: "1999-03-19",
            email: "accepted@example.org", phone: "0123456789", password: "example-12345", privacyAccepted: true)
        try app.test(.POST, "player-account/pool", beforeRequest: { try $0.content.encode(approvedInput) }) {
            XCTAssertEqual($0.status, .created, $0.body.string)
        }
        let approvedUserRecord = try await User.query(on: app.db).filter(\.$email == approvedInput.email).first()
        let approvedUser = try XCTUnwrap(approvedUserRecord)
        let approvedID = try approvedUser.requireID()
        let approvedToken = try approvedUser.createToken(source: .login)
        try await approvedToken.create(on: app.db)
        let approvedHeaders: HTTPHeaders = ["Authorization": "Bearer " + approvedToken.value]
        _ = try await DisciplineService(db: app.db).set(PlayerPool.registrations, where: ["_id": approvedID.uuidString],
            changes: ["$set": ["paidAt": Date(), "verifiedAt": Date()] as Document])
        try app.test(.POST, "player-account/pool/submit", headers: approvedHeaders, beforeRequest: {
            try $0.content.encode(files, as: .formData)
        }) { XCTAssertEqual($0.status, .noContent, $0.body.string) }
        let approvalPath = "admin/player-pool/\(approvedID)/decision"
        try app.test(.POST, approvalPath, headers: adminHeaders, beforeRequest: {
            try $0.content.encode(PlayerPool.Decision(approved: true, reason: nil, reviewedCandidates: false))
        }) { XCTAssertEqual($0.status, .badRequest) }
        try app.test(.POST, approvalPath, headers: adminHeaders, beforeRequest: {
            try $0.content.encode(PlayerPool.Decision(approved: true, reason: nil, reviewedCandidates: false, identificationReviewed: true))
        }) {
            XCTAssertEqual($0.status, .ok, $0.body.string)
            XCTAssertEqual(try $0.content.decode(PlayerPool.Review.self).status, "approved")
        }
        let approvedPlayer = try await Player.find(approvedID, on: app.db)
        XCTAssertEqual(approvedPlayer?.eligibility, .Spielberechtigt)
        XCTAssertEqual(approvedPlayer?.poolRegistration, true)
        XCTAssertNil(approvedPlayer?.$team.id)
        XCTAssertNil(approvedPlayer?.identification)
        try app.test(.GET, "player-account/pool", headers: approvedHeaders) {
            XCTAssertEqual(try $0.content.decode(PlayerPool.Status.self).poolOnly, true)
        }
    }
}
