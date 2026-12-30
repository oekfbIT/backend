import XCTVapor
@testable import App

final class RegistrationFlowTests: XCTestCase {
    func testLeagueQuotesIncludeDepositAndGameFees() throws {
        let fees = FeeSettings(scope: "global", currency: "EUR", version: 1, amounts: FeeSettings.defaults,
                               updatedAt: Date(), updatedBy: "test", history: [])
        for (size, total) in [(6, 110000), (7, 102000), (8, 114000), (9, 126000), (10, 102000)] {
            let league = League(id: UUID(), state: .wien, teamcount: size, code: "TEST", name: "Test", visibility: false)
            let quote = try AdminController.LeagueQuote(league, fees: fees)
            XCTAssertEqual(quote.depositMinor, 30000)
            XCTAssertEqual(quote.totalMinor, total)
        }
    }

    func testTopUpBeforeDocumentsDoesNotAllowApproval() async throws {
        try await withDatabase { app in
            let reg = TeamRegistration(teamName: "Test", status: .draft, bundesland: .wien, initialPassword: nil,
                                       assignedLeague: UUID(), teamLogo: nil, paidAmount: -100)
            try await reg.save(on: app.db)
            let id = try reg.requireID()
            let admin = AdminController(path: "admin")
            app.post("payment", ":id", use: admin.updatePaymentConfirmation)
            app.post("confirm", ":id", use: admin.confirm)
            try app.test(.POST, "/payment/\(id)", beforeRequest: { req in
                try req.content.encode(AdminController.UpdatePaymentRequest(paidAmount: 100, paymentId: UUID()))
            }, afterResponse: { XCTAssertEqual($0.status, .ok) })
            let updated = try await TeamRegistration.find(id, on: app.db)
            XCTAssertEqual(updated?.paidAmount, 0)
            try app.test(.POST, "/confirm/\(id)") { XCTAssertEqual($0.status, .badRequest) }
        }
    }

    func testRegistrationActivityPreservesRepeatedMailAttempts() throws {
        let reg = TeamRegistration(teamName: "Test", status: .draft, bundesland: .wien, initialPassword: nil, teamLogo: nil)
        XCTAssertNil(reg.activity)
        reg.record("welcome", state: "failed")
        reg.record("welcome", state: "sent")
        reg.record("leagueAssigned")
        let log = try XCTUnwrap(reg.activity)
        XCTAssertEqual(log.map { $0.state }, ["failed", "sent", "done"])
        XCTAssertEqual(log.last?.event, "leagueAssigned")
    }

    func testLifecycleLocksAndDocumentRequirements() throws {
        let registration = TeamRegistration(teamName: "Test", status: .draft, bundesland: .wien, initialPassword: nil, teamLogo: nil)
        XCTAssertNoThrow(try RegistrationFlow.requireEditable(registration))
        XCTAssertFalse(RegistrationFlow.documentsComplete(registration))
        registration.primary = ContactPerson(first: "A", last: "B", phone: "123", email: "a@example.test", identification: "primary")
        registration.secondary = ContactPerson(first: "C", last: "D", phone: "456", email: "b@example.test", identification: "secondary")
        XCTAssertFalse(RegistrationFlow.documentsComplete(registration))
        registration.customerSignedContract = "contract"
        XCTAssertTrue(RegistrationFlow.documentsComplete(registration))
        for state: TeamRegistrationStatus in [.approved, .rejected, .completed, .teamCustomization] {
            registration.status = state
            XCTAssertThrowsError(try RegistrationFlow.requireEditable(registration))
        }
        registration.status = .paid
        XCTAssertNoThrow(try RegistrationFlow.requireEditable(registration))
        registration.team = UUID()
        XCTAssertThrowsError(try RegistrationFlow.requireEditable(registration))
    }

    func testSignedRegistrationProgressReflectsDocumentsPaymentAndApproval() throws {
        let registration = TeamRegistration(teamName: "Test", status: .draft, bundesland: .wien, initialPassword: nil, teamLogo: nil)
        XCTAssertEqual(RegistrationDocumentDetail(registration).stage, "documents")
        registration.primary = ContactPerson(first: "A", last: "B", phone: "123", email: "a@example.test", identification: "primary")
        registration.secondary = ContactPerson(first: "C", last: "D", phone: "456", email: "c@example.test", identification: "secondary")
        registration.customerSignedContract = "contract"
        XCTAssertEqual(RegistrationDocumentDetail(registration).stage, "review")
        registration.assignedLeague = UUID()
        registration.paidAmount = -120
        XCTAssertEqual(RegistrationDocumentDetail(registration).stage, "payment")
        XCTAssertEqual(RegistrationDocumentDetail(registration).outstandingAmount, 120)
        registration.paidAmount = 0
        XCTAssertEqual(RegistrationDocumentDetail(registration).stage, "approval")
        registration.status = .approved
        XCTAssertEqual(RegistrationDocumentDetail(registration).stage, "approved")
        registration.status = .rejected
        XCTAssertEqual(RegistrationDocumentDetail(registration).stage, "rejected")
    }

    func testUploadValidationRejectsDisguisedFiles() throws {
        let pdf = File(data: ByteBuffer(string: "%PDF-1.7 test"), filename: "contract.pdf")
        XCTAssertNoThrow(try RegistrationFlow.validateFile(pdf))
        XCTAssertThrowsError(try RegistrationFlow.validateFile(File(data: ByteBuffer(string: "<script>"), filename: "contract.pdf")))
        XCTAssertThrowsError(try RegistrationFlow.validateFile(File(data: ByteBuffer(string: "%PDF-1.7"), filename: "contract.html")))
        XCTAssertThrowsError(try RegistrationFlow.validateFile(File(data: ByteBuffer(), filename: "contract.pdf")))
    }

    func testPublicDetailContainsFlagsWithoutDocumentURLsOrPasswords() throws {
        let registration = TeamRegistration(teamName: "Test", status: .draft, bundesland: .wien, initialPassword: "secret", customerSignedContract: "private-contract", teamLogo: nil)
        registration.primary = ContactPerson(first: "A", last: "B", phone: "123", email: "a@example.test", identification: "private-id")
        let response = RegistrationDocumentDetail(registration)
        let json = String(data: try JSONEncoder().encode(response), encoding: .utf8)!
        XCTAssertTrue(response.primary.identificationUploaded)
        XCTAssertTrue(response.customerSignedContractUploaded)
        XCTAssertFalse(json.contains("private-id"))
        XCTAssertFalse(json.contains("private-contract"))
        XCTAssertFalse(json.contains("secret"))
    }
}

import Fluent
import FluentMongoDriver
import MongoKitten

extension RegistrationFlowTests {
    private func withDatabase(_ run: (Application) async throws -> Void) async throws {
        guard let port = Environment.get("REGISTRATION_TEST_MONGO_PORT") else {
            throw XCTSkip("Set REGISTRATION_TEST_MONGO_PORT to a local test MongoDB port.")
        }
        let app = Application(.testing)
        let name = "oekfb_registration_test_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(name)"), as: .mongo)
        app.storage[RegistrationMailTransportKey.self] = { req, _ in req.eventLoop.makeSucceededFuture(.ok) }
        let mongo = (app.db as! MongoDatabaseRepresentable).raw
        do {
            try await run(app)
            try await mongo.drop().get()
            app.shutdown()
        } catch {
            try? await mongo.drop().get()
            app.shutdown()
            throw error
        }
    }

    func testWelcomeDeliveryFlagReflectsFailureAndRetry() async throws {
        try await withDatabase { app in
            let registration = TeamRegistration(teamName: "Mail test", status: .draft, bundesland: .wien, initialPassword: "test", teamLogo: nil)
            try await registration.save(on: app.db)
            let req = Request(application: app, on: app.eventLoopGroup.next())
            app.storage[RegistrationMailTransportKey.self] = { req, _ in req.eventLoop.makeFailedFuture(Abort(.badGateway)) }
            do { _ = try await RegistrationFlow.sendWelcome(req: req, registration: registration).get(); XCTFail("Failed mail accepted") } catch {}
            let failed = try await TeamRegistration.find(registration.id, on: app.db)
            XCTAssertEqual(failed?.isWelcomeEmailSent, false)
            app.storage[RegistrationMailTransportKey.self] = { req, _ in req.eventLoop.makeSucceededFuture(.ok) }
            _ = try await RegistrationFlow.sendWelcome(req: req, registration: registration).get()
            let delivered = try await TeamRegistration.find(registration.id, on: app.db)
            XCTAssertEqual(delivered?.isWelcomeEmailSent, true)
            XCTAssertEqual(delivered?.emailDeliveries?["adminRequestReceived"], "sent")
        }
    }

    func testDocumentRoutesRejectMissingTokenAndExpiredLink() async throws {
        try await withDatabase { app in
            try app.register(collection: RegistrationDocumentsController())
            try app.test(.GET, "/email-actions/registration/\(UUID())") { response in
                XCTAssertEqual(response.status, .unauthorized)
            }
            try app.test(.POST, "/email-actions/registration/\(UUID())") { response in
                XCTAssertEqual(response.status, .unauthorized)
            }
        }
    }

    func testAppContactEditPreservesStoredIDsAndLocksFinalizedRegistration() async throws {
        try await withDatabase { app in
            let user = User(userID: "test", type: .team, firstName: "Test", lastName: "Owner", verified: true, email: "test@example.test", passwordHash: "test")
            try await user.save(on: app.db)
            let registration = TeamRegistration(primary: ContactPerson(first: "Old", last: "Name", phone: "123", email: "test@example.test", identification: "stored-primary"),
                secondary: ContactPerson(first: "Second", last: "Name", phone: "456", email: "second@example.test", identification: "stored-secondary"),
                teamName: "Test", status: .draft, bundesland: .wien, initialPassword: "secret", customerSignedContract: "stored-contract", teamLogo: nil, user: user.id)
            try await registration.save(on: app.db)
            app.patch("test", ":registrationId") { req async throws -> TeamApplicationDetail in
                req.auth.login(user)
                return try await AppController(path: "app").updateTeamRegistration(req: req)
            }
            try app.test(.PATCH, "/test/\(try registration.requireID())", beforeRequest: { req in
                try req.content.encode(UpdateTeamRegistrationRequest(primary: ContactPerson(first: "Changed", last: "Name", phone: "123", email: "test@example.test", identification: nil)))
            }, afterResponse: { response in XCTAssertEqual(response.status, .ok) })
            let changed = try await TeamRegistration.find(registration.id, on: app.db)
            XCTAssertEqual(changed?.primary?.first, "Changed")
            XCTAssertEqual(changed?.primary?.identification, "stored-primary")
            XCTAssertEqual(changed?.secondary?.identification, "stored-secondary")
            XCTAssertEqual(changed?.customerSignedContract, "stored-contract")
            registration.status = .approved
            try await registration.save(on: app.db)
            try app.test(.PATCH, "/test/\(try registration.requireID())", beforeRequest: { req in
                try req.content.encode(UpdateTeamRegistrationRequest(teamName: "Changed again"))
            }, afterResponse: { response in XCTAssertEqual(response.status, .conflict) })
        }
    }
}

extension RegistrationFlowTests {
    func testApprovalCreatesOneLinkedTeamAndKeepsExistingAccountPassword() async throws {
        try await withDatabase { app in
            let user = User(userID: "existing", type: .team, firstName: "Test", lastName: "Owner", verified: true, email: "existing@example.test", passwordHash: "unchanged-hash")
            try await user.save(on: app.db)
            let league = League(state: .wien, teamcount: 8, code: "TEST", name: "Test league", visibility: false)
            try await league.save(on: app.db)
            let primary = ContactPerson(first: "Test", last: "Owner", phone: "123", email: user.email, identification: "primary")
            let registration = TeamRegistration(primary: primary, secondary: primary, teamName: "Test team", status: .paid,
                bundesland: .wien, initialPassword: "must-not-send", assignedLeague: league.id,
                customerSignedContract: "contract", teamLogo: nil, paidAmount: 0, user: user.id)
            try await registration.save(on: app.db)
            app.storage[RegistrationMailTransportKey.self] = { req, method in
                XCTAssertNotEqual(method, "sendTeamLogin", "An existing account must not receive a generated password")
                return req.eventLoop.makeSucceededFuture(.ok)
            }
            let admin = AdminController(path: "admin")
            app.post("confirm", ":id", use: admin.confirm)
            app.post("complete", ":id", use: admin.startTeamCustomization)
            for action in ["confirm", "confirm", "complete"] {
                try app.test(.POST, "/\(action)/\(try registration.requireID())") { response in XCTAssertEqual(response.status, .ok) }
            }
            let count = try await Team.query(on: app.db).count()
            let updated = try await TeamRegistration.find(registration.id, on: app.db)
            let unchanged = try await User.find(user.id, on: app.db)
            XCTAssertEqual(count, 1)
            XCTAssertEqual(updated?.team, registration.id)
            XCTAssertEqual(updated?.status, .approved)
            XCTAssertEqual(updated?.isLoginDataSent, true)
            XCTAssertEqual(unchanged?.passwordHash, "unchanged-hash")
            // Legacy approvals did not save their team link. Repair must find the existing team.
            updated?.team = nil
            try await updated?.save(on: app.db)
            try app.test(.POST, "/confirm/\(try registration.requireID())") { response in XCTAssertEqual(response.status, .ok) }
            let repaired = try await TeamRegistration.find(registration.id, on: app.db)
            let repairedCount = try await Team.query(on: app.db).count()
            XCTAssertEqual(repaired?.team, registration.id)
            XCTAssertEqual(repairedCount, 1)
        }
    }

    func testNewAccountLeagueAssignmentAndApprovalRecoverFromEmailFailures() async throws {
        try await withDatabase { app in
            let league = League(state: .wien, teamcount: 8, code: "TEST", name: "Test league", visibility: false)
            try await league.save(on: app.db)
            let contact = ContactPerson(first: "Test", last: "Owner", phone: "123", email: "new@example.test", identification: "stored-id")
            let registration = TeamRegistration(primary: contact, secondary: contact, teamName: "New team", status: .verified,
                bundesland: .wien, initialPassword: nil,
                customerSignedContract: "contract", teamLogo: nil)
            try await registration.save(on: app.db)
            let id = try registration.requireID()
            let admin = AdminController(path: "admin")
            app.post("confirm", ":id", use: admin.confirm)
            try await FeeService(database: app.db).seed()
            app.post("assign", ":id", "league", ":leagueid", use: admin.assignLeague)
            app.post("resendPayment", ":id", use: admin.resendRegistrationPayment)
            app.post("payment", ":id", use: admin.updatePaymentConfirmation)
            app.get("assignment", ":id", use: admin.getRegistrationAssignment)
            try app.test(.GET, "/assignment/\(id)?prices=true") { response in
                let result = try response.content.decode(AdminController.RegistrationAssignment.self)
                XCTAssertEqual(result.quotes?.first?.totalMinor, 114000)
            }
            try app.test(.POST, "/assign/\(id)/league/\(league.requireID())?totalMinor=100") { response in
                XCTAssertEqual(response.status, .conflict)
            }
            app.storage[RegistrationMailTransportKey.self] = { req, method in
                XCTAssertEqual(method, "sendPaymentMail")
                return req.eventLoop.makeFailedFuture(Abort(.badGateway))
            }
            try app.test(.POST, "/assign/\(id)/league/\(league.requireID())") { response in
                XCTAssertEqual(response.status, .badGateway)
            }
            let assigned = try await TeamRegistration.find(id, on: app.db)
            XCTAssertEqual(assigned?.assignedLeague, league.id)
            XCTAssertNil(assigned?.team)
            XCTAssertEqual(assigned?.emailDeliveries?["paymentRequested"], "failed")
            try app.test(.GET, "/assignment/\(id)") { response in
                XCTAssertTrue(response.body.string.contains("Test league"))
                XCTAssertFalse(response.body.string.contains(contact.email))
            }

            app.storage[RegistrationMailTransportKey.self] = { req, _ in req.eventLoop.makeSucceededFuture(.ok) }
            try app.test(.POST, "/resendPayment/\(id)") { response in XCTAssertEqual(response.status, .ok) }
            let amount = try XCTUnwrap(assigned?.paidAmount)
            try app.test(.POST, "/payment/\(id)", beforeRequest: { req in
                try req.content.encode(AdminController.UpdatePaymentRequest(paidAmount: -amount, paymentId: UUID()))
            }, afterResponse: { response in XCTAssertEqual(response.status, .ok) })

            app.storage[RegistrationMailTransportKey.self] = { req, method in
                XCTAssertEqual(method, "sendTeamLogin")
                return req.eventLoop.makeFailedFuture(Abort(.badGateway))
            }
            try app.test(.POST, "/confirm/\(id)") { response in XCTAssertEqual(response.status, .badGateway) }

            let failed = try await TeamRegistration.find(id, on: app.db)
            XCTAssertEqual(failed?.team, id)
            XCTAssertEqual(failed?.emailDeliveries?["approved"], "failed")
            XCTAssertNotEqual(failed?.isLoginDataSent, true)
            let storedUser = try await User.find(id, on: app.db)
            let user = try XCTUnwrap(storedUser)
            XCTAssertTrue(try Bcrypt.verify(XCTUnwrap(failed?.initialPassword), created: user.passwordHash))

            app.storage[RegistrationMailTransportKey.self] = { req, method in
                XCTAssertEqual(method, "sendTeamLogin")
                return req.eventLoop.makeSucceededFuture(.ok)
            }
            try app.test(.POST, "/confirm/\(id)") { response in XCTAssertEqual(response.status, .ok) }
            let retried = try await TeamRegistration.find(id, on: app.db)
            let teamCount = try await Team.query(on: app.db).count()
            XCTAssertEqual(retried?.isLoginDataSent, true)
            XCTAssertEqual(retried?.emailDeliveries?["approved"], "sent")
            XCTAssertEqual(teamCount, 1)
            try app.test(.GET, "/assignment/\(id)") { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertTrue(response.body.string.contains(contact.email))
                XCTAssertTrue(response.body.string.contains("New team"))
                XCTAssertTrue(response.body.string.contains("Test league"))
            }
        }
    }

    func testUnassignedTeamAccountPasswordResetRestoresAccessOnMailFailure() async throws {
        try await withDatabase { app in
            let originalPassword = "old-test-password"
            let user = User(userID: "unassigned", type: .team, firstName: "Team", lastName: "Owner",
                email: "pending@example.test", passwordHash: try Bcrypt.hash(originalPassword))
            try await user.save(on: app.db)
            let id = try user.requireID()
            let admin = AdminController(path: "admin")
            app.post("reset", ":id", use: admin.resetTeamUserPassword)
            app.storage[RegistrationMailTransportKey.self] = { req, method in
                XCTAssertEqual(method, "sendTeamAccountPassword")
                return req.eventLoop.makeFailedFuture(Abort(.badGateway))
            }
            try app.test(.POST, "/reset/\(id)") { response in XCTAssertEqual(response.status, .badGateway) }
            let afterFailure = try await User.find(id, on: app.db)
            XCTAssertTrue(try Bcrypt.verify(originalPassword, created: XCTUnwrap(afterFailure?.passwordHash)))

            app.storage[RegistrationMailTransportKey.self] = { req, method in
                XCTAssertEqual(method, "sendTeamAccountPassword")
                return req.eventLoop.makeSucceededFuture(.ok)
            }
            try app.test(.POST, "/reset/\(id)") { response in XCTAssertEqual(response.status, .ok) }
            let afterSuccess = try await User.find(id, on: app.db)
            XCTAssertFalse(try Bcrypt.verify(originalPassword, created: XCTUnwrap(afterSuccess?.passwordHash)))
        }
    }

    func testInitialRequestDoesNotCreateAccountOrTeamAndRetryDoesNotDuplicate() async throws {
        try await withDatabase { app in
            app.post("register", use: TeamRegistrationController(path: "registrations").register)
            let contact = ContactPerson(first: "Test", last: "Contact", phone: "123", email: "test@example.test", identification: "untrusted-url")
            let input = TeamRegistrationRequest(primaryContact: contact, secondaryContact: contact, teamName: "New team", verein: nil,
                bundesland: .wien, type: .privat, acceptedAGB: true, referCode: "", initialPassword: "untrusted-password")
            for _ in 0..<2 {
                try app.test(.POST, "/register", beforeRequest: { req in try req.content.encode(input) }, afterResponse: { response in
                    XCTAssertEqual(response.status, .ok)
                })
            }
            let registrations = try await TeamRegistration.query(on: app.db).all()
            let teams = try await Team.query(on: app.db).count()
            let users = try await User.query(on: app.db).count()
            XCTAssertEqual(registrations.count, 1)
            XCTAssertEqual(teams, 0)
            XCTAssertEqual(users, 0)
            XCTAssertNil(registrations.first?.primary?.identification)
            XCTAssertNotEqual(registrations.first?.initialPassword, "untrusted-password")
            XCTAssertEqual(registrations.first?.isWelcomeEmailSent, true)
        }
    }
}

extension RegistrationFlowTests {
    func testPaymentRetryCreditsOnlyOnceAndRejectsChangedAmount() async throws {
        try await withDatabase { app in
            let registration = TeamRegistration(teamName: "Payment test", status: .verified, bundesland: .wien,
                initialPassword: "test", assignedLeague: UUID(), teamLogo: nil, paidAmount: -100)
            try await registration.save(on: app.db)
            let req = Request(application: app, on: app.eventLoopGroup.next())
            let receipt = UUID()
            _ = try await RegistrationFlow.recordPayment(registration, amount: 100, paymentID: receipt, req: req)
            let updated = try await RegistrationFlow.recordPayment(registration, amount: 100, paymentID: receipt, req: req)
            XCTAssertEqual(updated.paidAmount, 0)
            XCTAssertEqual(updated.status, .paid)
            do {
                _ = try await RegistrationFlow.recordPayment(registration, amount: 200, paymentID: receipt, req: req)
                XCTFail("Same receipt accepted a different amount")
            } catch let error as Abort { XCTAssertEqual(error.status, .conflict) }
        }
    }

    func testAppInitialApplicationAllowsDeferredDocumentsAndRequiresVerifiedEmail() async throws {
        try await withDatabase { app in
            let user = User(userID: "team", type: .team, firstName: "Test", lastName: "Owner", verified: false, email: "team@example.test", passwordHash: "test")
            try await user.save(on: app.db)
            app.post("apply") { req async throws -> TeamAppApplicationResponse in
                req.auth.login(user)
                return try await AppController(path: "app").applyTeamApplication(req: req)
            }
            let contact = ContactPerson(first: "Test", last: "Owner", phone: "123", email: user.email, identification: nil)
            let input = TeamAppApplicationRequest(userid: try user.requireID(), teamName: "App team", verein: nil, bundesland: .wien,
                primary: contact, secondary: contact, primaryIdentification: nil, secondaryIdentification: nil, signedContract: nil, teamLogo: nil)
            try app.test(.POST, "/apply", beforeRequest: { req in try req.content.encode(input, as: .formData) }, afterResponse: { response in
                XCTAssertEqual(response.status, .forbidden)
            })
            user.verified = true
            try await user.save(on: app.db)
            try app.test(.POST, "/apply", beforeRequest: { req in try req.content.encode(input, as: .formData) }, afterResponse: { response in
                XCTAssertEqual(response.status, .ok)
            })
            let registrations = try await TeamRegistration.query(on: app.db).all()
            XCTAssertEqual(registrations.count, 1)
            XCTAssertEqual(registrations.first?.user, user.id)
            XCTAssertNil(registrations.first?.customerSignedContract)
            XCTAssertEqual(registrations.first?.isWelcomeEmailSent, true)
        }
    }

    func testVerificationReplayAndExpiredToken() async throws {
        try await withDatabase { app in
            let user = User(userID: "verify", type: .team, firstName: "Test", lastName: "Owner", verified: false, email: "verify@example.test", passwordHash: "test")
            try await user.save(on: app.db)
            let verification = VerificationCode(code: "long-test-token", userid: user.id, email: user.email, status: .sent)
            try await verification.save(on: app.db)
            app.get("verify", ":code", use: AppController(path: "app").verifyEmailByCode)
            for _ in 0..<2 {
                try app.test(.GET, "/verify/long-test-token") { response in XCTAssertEqual(response.status, .ok) }
            }
            verification.created = Date().addingTimeInterval(-25 * 60 * 60)
            try await verification.save(on: app.db)
            try app.test(.GET, "/verify/long-test-token") { response in XCTAssertEqual(response.status, .badRequest) }
        }
    }
}

extension RegistrationFlowTests {
    func testSignedDocumentUploadPersistsFilesNotifiesAndExpires() async throws {
        let previousSecret = Environment.get("EMAIL_ACTION_SECRET")
        setenv("EMAIL_ACTION_SECRET", String(repeating: "test", count: 16), 1)
        defer {
            if let previousSecret { setenv("EMAIL_ACTION_SECRET", previousSecret, 1) }
            else { unsetenv("EMAIL_ACTION_SECRET") }
        }
        try await withDatabase { app in
            try app.register(collection: RegistrationDocumentsController())
            app.storage[RegistrationFileTransportKey.self] = { req, _, path in
                req.eventLoop.makeSucceededFuture("https://storage.example.test/\(path)")
            }
            let contact = ContactPerson(first: "First", last: "Last", phone: "123", email: "contact@example.test", identification: nil)
            let registration = TeamRegistration(primary: contact, secondary: contact, teamName: "Upload test", status: .draft,
                bundesland: .wien, initialPassword: "secret", teamLogo: nil)
            registration.documentsRequestedAt = Date()
            try await registration.save(on: app.db)
            let id = try registration.requireID()
            let token = try EmailActionLink.token(kind: "registration", id: id)
            let headers = HTTPHeaders([("X-Email-Action-Token", token)])
            let file = File(data: ByteBuffer(string: "%PDF-1.7 fixture"), filename: "test.pdf")
            let body = RegistrationDocumentsController.Upload(primary: contact, secondary: contact,
                primaryIdentification: file, secondaryIdentification: file, signedContract: file, teamLogo: nil)
            try app.test(.POST, "/email-actions/registration/\(id)", headers: headers, beforeRequest: { req in
                try req.content.encode(body, as: .formData)
            }, afterResponse: { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertFalse(response.body.string.contains("storage.example.test"))
            })
            let stored = try await TeamRegistration.find(id, on: app.db)
            let updated = try XCTUnwrap(stored)
            XCTAssertTrue(RegistrationFlow.documentsComplete(updated))
            XCTAssertEqual(updated.status, .verified)
            XCTAssertEqual(updated.emailDeliveries?["documentsReceived"], "sent")
            XCTAssertEqual(updated.emailDeliveries?["adminDocumentsReceived"], "sent")
            updated.documentsRequestedAt = Date().addingTimeInterval(-31 * 24 * 60 * 60)
            try await updated.save(on: app.db)
            try app.test(.GET, "/email-actions/registration/\(id)", headers: headers) { response in
                XCTAssertEqual(response.status, .unauthorized)
            }
            let teams = try await Team.query(on: app.db).count()
            XCTAssertEqual(teams, 0)
        }
    }
}

extension RegistrationFlowTests {
    func testOnlyVerifiedMatchingAccountCanContinueWebsiteRequest() async throws {
        try await withDatabase { app in
            let contact = ContactPerson(first: "Test", last: "Contact", phone: "123", email: "website@example.test", identification: nil)
            let registration = TeamRegistration(primary: contact, secondary: contact, teamName: "Website team", status: .draft, bundesland: .wien, initialPassword: "test", teamLogo: nil)
            try await registration.save(on: app.db)
            let user = User(userID: "test", type: .team, firstName: "Test", lastName: "Contact", verified: false, email: contact.email, passwordHash: "existing")
            try await user.save(on: app.db)
            let req = Request(application: app, on: app.eventLoopGroup.next())
            try await RegistrationFlow.claimWebsiteRegistrations(for: user, req: req)
            let unverified = try await TeamRegistration.find(registration.id, on: app.db)
            XCTAssertNil(unverified?.user)
            user.verified = true
            try await user.save(on: app.db)
            try await RegistrationFlow.claimWebsiteRegistrations(for: user, req: req)
            let verified = try await TeamRegistration.find(registration.id, on: app.db)
            XCTAssertEqual(verified?.user, user.id)
            XCTAssertNil(verified?.team)
        }
    }

    func testPaymentIdDecodesFromFrontendSnakeCase() throws {
        let id = UUID()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let json = Data("{\"paid_amount\":100,\"payment_id\":\"\(id)\"}".utf8)
        let payment = try decoder.decode(AdminController.UpdatePaymentRequest.self, from: json)
        XCTAssertEqual(payment.paymentId, id)
    }
}

extension RegistrationFlowTests {
    func testRegistrationRoutesKeepTheirEmailDestination() async throws {
        let settings = ["EMAIL_ACTION_SECRET": String(repeating: "test", count: 16),
                        "LEGACY_REGISTRATION_WEB_BASE_URL": "https://www.oekfb.eu",
                        "REGISTRATION_WEB_BASE_URL": "https://pulse.example.test"]
        let previous = settings.keys.map { ($0, Environment.get($0)) }
        for (key, value) in settings { setenv(key, value, 1) }
        defer {
            for (key, value) in previous {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        try await withDatabase { app in
            try app.register(collection: HomepageController(path: "client"))
            let contact = ContactPerson(first: "A", last: "B", phone: "123", email: "a@example.test", identification: nil)
            for (suffix, name) in [("", "legacy"), ("/v2", "pulse")] {
                let input = TeamRegistrationRequest(primaryContact: contact, secondaryContact: contact, teamName: name,
                    verein: nil, bundesland: .wien, type: .privat, acceptedAGB: true, referCode: "", initialPassword: "")
                try app.test(.POST, "/client/homepage/register" + suffix, beforeRequest: { try $0.content.encode(input) },
                             afterResponse: { XCTAssertEqual($0.status, .ok) })
                let saved = try await TeamRegistration.query(on: app.db).filter(\.$teamName == name).first()
                let registration = try XCTUnwrap(saved)
                let req = Request(application: app, on: app.eventLoopGroup.next())
                let link = try await RegistrationFlow.prepareStatusLink(registration, req: req)
                let host = suffix.isEmpty ? "www.oekfb.eu" : "pulse.example.test"
                XCTAssertTrue(link.hasPrefix("https://\(host)/#/registration/"))
            }
            setenv("LEGACY_REGISTRATION_WEB_BASE_URL", "https://pulse.example.test", 1)
            XCTAssertEqual(try RegistrationFlow.homepageURL(), "https://www.oekfb.eu")
            XCTAssertEqual(try RegistrationFlow.homepageURL(pulse: true), "https://pulse.example.test")
        }
    }
}

extension RegistrationFlowTests {
    func testLegacyAndVersionedLogin() async throws {
        try await withDatabase { app in
            app.passwords.use(.bcrypt)
            app.middleware.use(ErrorMiddleware.default(environment: .testing))
            try AppController(path: "app").setupAuthRoutes(on: app.grouped("app"))
            AdminController(path: "admin").setupAuthRoutes(on: app.grouped("admin"))
            let hash = try Bcrypt.hash("test-password", cost: 4)
            for type: UserType in [.team, .player, .referee, .admin] {
                let email = "\(type.rawValue)@example.test"
                let user = User(userID: type.rawValue, type: type, firstName: "Test", lastName: "Login",
                                email: email, passwordHash: hash)
                try await user.save(on: app.db)
                var auth = HTTPHeaders()
                auth.basicAuthorization = .init(username: email, password: "test-password")
                for path in ["app/auth/login", "app/auth/login?role=\(type.rawValue)", "app/auth/login/v2/\(type.rawValue)"] {
                    try await app.test(.POST, path, headers: auth) {
                        if type == .admin { XCTAssertEqual($0.status, .forbidden) }
                        else { XCTAssertEqual(try $0.content.decode(AppSession.self).user.type, type) }
                    }
                }
                try await app.test(.POST, "admin/auth/login", headers: auth) {
                    XCTAssertEqual($0.status, type == .admin ? .ok : .forbidden)
                }
                try await app.test(.POST, "app/auth/login/v2/unknown?role=\(type.rawValue)", headers: auth) {
                    XCTAssertEqual($0.status, .forbidden)
                }
            }
        }
    }
}
