//
//  AdminController+RegistrationRoutes.swift
//
//  Admin Team Registrations (pattern-matched to your other AdminController extensions)
//
//  Mounted under AdminController authed + AdminOnlyMiddleware() group.
//
//  Endpoints:
//  - GET    /admin/registrations                          -> [TeamRegistration]
//  - GET    /admin/registrations/:id                      -> TeamRegistration
//  - PATCH  /admin/registrations/:id                      -> TeamRegistration   (multipart)
//
//  - POST   /admin/registrations/register                 -> HTTPStatus         (multipart; draft creation + welcome email)
//  - POST   /admin/registrations/confirm/:id              -> HTTPStatus
//  - POST   /admin/registrations/assign/:id/league/:lid   -> HTTPStatus
//  - POST   /admin/registrations/reject/:id               -> HTTPStatus
//  - POST   /admin/registrations/updatePayment/:id        -> HTTPStatus
//  - POST   /admin/registrations/completeRegistration/:id -> HTTPStatus
//
//  Important Fixes:
//  - customerSignedContract/adminSignedContract/teamLogo now support File upload (pdf/image)
//    and are stored as URL strings in DB after Firebase upload.
//  - primary/secondary identification are handled as optional File uploads,
//    and stored into ContactPerson.identification URL.
//

import Foundation
import Vapor
import Fluent

// Shared registration prices are provided by FeeService.

// MARK: - Admin Registration Routes
extension AdminController {

    func setupRegistrationRoutes(on root: RoutesBuilder) {
        let regs = root.grouped("registrations")
        let readable = regs.grouped(PermissionMiddleware(.ordersRead))
        let manageable = regs.grouped(PermissionMiddleware(.ordersManage))

        // CRUD-ish
        readable.get(use: getAllRegistrations)
        readable.get(":id", use: getRegistrationByID)
        readable.get(":id", "assignment", use: getRegistrationAssignment)

        // multipart patch (optional files)
        manageable.patch(":id", use: patchRegistration)

        // Actions
        manageable.post("resendNotification", ":id", ":event", use: resendRegistrationNotification)
        manageable.post("requestDocuments", ":id", use: requestRegistrationDocuments)
        manageable.post("resendPayment", ":id", use: resendRegistrationPayment)
        manageable.post("resendWelcome", ":id", use: resendRegistrationWelcome)
        manageable.post("register", use: register)
        manageable.post("confirm", ":id", use: confirm)
        manageable.post("assign", ":id", "league", ":leagueid", use: assignLeague)
        manageable.post("reject", ":id", use: reject)
        manageable.post("updatePayment", ":id", use: updatePaymentConfirmation)
        manageable.post("completeRegistration", ":id", use: startTeamCustomization)
    }
}

// MARK: - DTOs
extension AdminController {

    /// Multipart register payload (supports completed data + files)
    struct TeamRegistrationRequest: Content {
        let primaryContact: ContactPerson
        let secondaryContact: ContactPerson?

        let teamName: String
        let verein: String?
        let bundesland: Bundesland
        let initialPassword: String?
        let referCode: String?

        // NEW: Optional uploads
        let teamLogoFile: File?
        let customerSignedContractFile: File?
        let adminSignedContractFile: File?
        let primaryIdentificationFile: File?
        let secondaryIdentificationFile: File?
    }

    struct UpdatePaymentRequest: Content {
        let paidAmount: Double
        let paymentId: UUID?
    }

    /// Multipart patch payload
    /// - optional URLs (string) are still allowed if you want to set directly
    /// - optional Files will upload to Firebase and overwrite URL fields
    struct PatchTeamRegistrationRequest: Content {
        var primary: ContactPerson?
        var secondary: ContactPerson?

        var verein: String?
        var teamName: String?
        var status: TeamRegistrationStatus?
        var bundesland: Bundesland?

        var initialPassword: String?
        var refereerLink: String?
        var assignedLeague: UUID?

        // URL fields (direct set)
        var customerSignedContract: String?
        var adminSignedContract: String?
        var teamLogo: String?

        // NEW: File uploads (preferred)
        var customerSignedContractFile: File?
        var adminSignedContractFile: File?
        var teamLogoFile: File?

        // NEW: Identification file uploads (writes into ContactPerson.identification)
        var primaryIdentificationFile: File?
        var secondaryIdentificationFile: File?

        var paidAmount: Double?
        var user: UUID?
        var team: UUID?

        var isWelcomeEmailSent: Bool?
        var isLoginDataSent: Bool?
        var dateCreated: Date?

        var kaution: Double?
    }
}

// MARK: - Handlers
extension AdminController {

    // GET /admin/registrations
    func getAllRegistrations(req: Request) async throws -> [TeamRegistration] {
        try await TeamRegistration.query(on: req.db)
            .sort(\.$dateCreated, .descending)
            .all()
    }

    // GET /admin/registrations/:id
    func getRegistrationByID(req: Request) async throws -> TeamRegistration {
        try await requireRegistration(req: req, param: "id")
    }

    // The sheet and the actual assignment use the same fee snapshot and cent rounding.
    struct LeagueQuote: Content {
        let id: UUID
        let name: String
        let code: String?
        let teamCount: Int
        let depositMinor: Int
        let totalMinor: Int

        init(_ league: League, fees: FeeSettings) throws {
            id = try league.requireID()
            name = league.name
            code = league.code
            teamCount = max(league.teamcount ?? 0, 1)
            depositMinor = fees.fee(.registrationDeposit).amountMinor
            let factor = teamCount <= 6 ? 2.0 : teamCount <= 9 ? 1.5 : 1.0
            let games = Double(teamCount - 1) * factor
            guard let price = Int(exactly: (games * Double(fees.fee(.registrationPerGame).amountMinor)).rounded()),
                  price <= Int.max - depositMinor else {
                throw Abort(.badRequest, reason: "Ungültige Ligagröße.")
            }
            totalMinor = price + depositMinor
        }
    }

    struct RegistrationAssignment: Content {
        let leagueName: String?
        let teamId: UUID?
        let teamName: String?
        let userId: UUID?
        let loginEmail: String?
        let quotes: [LeagueQuote]?
    }

    func getRegistrationAssignment(req: Request) async throws -> RegistrationAssignment {
        let registration = try await requireRegistration(req: req, param: "id")
        let team = try await Team.find(registration.team, on: req.db)
        let league = try await League.find(team?.$league.id ?? registration.assignedLeague, on: req.db)
        let userId = team == nil ? registration.user : team?.$user.id
        let user = try await User.find(userId, on: req.db)
        var quotes: [LeagueQuote]?
        if req.query[Bool.self, at: "prices"] == true {
            let fees = try await FeeService.forRequest(req)
            let leagues = try await League.query(on: req.db).sort(\.$name, .ascending).all()
            quotes = try leagues.map { try LeagueQuote($0, fees: fees) }
        }
        return RegistrationAssignment(leagueName: league?.name, teamId: team?.id, teamName: team?.teamName,
            userId: user?.id, loginEmail: user?.email, quotes: quotes)
    }

    // PATCH /admin/registrations/:id  (multipart/form-data)
    func patchRegistration(req: Request) async throws -> TeamRegistration {
        let reg = try await requireRegistration(req: req, param: "id")
        try RegistrationFlow.requireEditable(reg)
        let body = try req.content.decode(PatchTeamRegistrationRequest.self)
        try [body.customerSignedContractFile, body.adminSignedContractFile, body.teamLogoFile, body.primaryIdentificationFile, body.secondaryIdentificationFile].compactMap { $0 }.forEach(RegistrationFlow.validateFile)

        // non-file fields
        if let v = body.primary { reg.primary = v }
        if let v = body.secondary { reg.secondary = v }
        if let v = body.verein { reg.verein = v }

        if let v = body.teamName {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { throw Abort(.badRequest, reason: "teamName cannot be empty.") }
            reg.teamName = t
        }

        if let v = body.status, v != reg.status {
            throw Abort(.badRequest, reason: "Bitte die Registrierungsaktionen für Statusänderungen verwenden.")
        }
        if let v = body.bundesland { reg.bundesland = v }

        if let v = body.initialPassword { reg.initialPassword = v }
        if let v = body.refereerLink { reg.refereerLink = v }
        if let v = body.assignedLeague { reg.assignedLeague = v }

        if let v = body.user { reg.user = v }
        if let v = body.team { reg.team = v }

        if body.paidAmount != nil { reg.paidAmount = body.paidAmount }
        if body.kaution != nil { reg.kaution = body.kaution }

        if let v = body.dateCreated { reg.dateCreated = v }

        // direct URL set (still supported)
        if let v = body.customerSignedContract { reg.customerSignedContract = v }
        if let v = body.adminSignedContract { reg.adminSignedContract = v }
        if let v = body.teamLogo { reg.teamLogo = v }

        // ---- File uploads (Firebase) ----
        let hasAnyFile =
            (body.teamLogoFile?.data.readableBytes ?? 0) > 0 ||
            (body.customerSignedContractFile?.data.readableBytes ?? 0) > 0 ||
            (body.adminSignedContractFile?.data.readableBytes ?? 0) > 0 ||
            (body.primaryIdentificationFile?.data.readableBytes ?? 0) > 0 ||
            (body.secondaryIdentificationFile?.data.readableBytes ?? 0) > 0

        if hasAnyFile {
            let firebaseManager = req.application.firebaseManager
            try await firebaseManager.authenticate().get()

            let regId = try reg.requireID()
            let basePath = "registrations/\(regId.uuidString)"

            // teamLogo
            if let f = body.teamLogoFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/teamLogo").get()
                reg.teamLogo = url
            }

            // customer contract (pdf)
            if let f = body.customerSignedContractFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/customerSignedContract").get()
                reg.customerSignedContract = url
            }

            // admin contract (pdf)
            if let f = body.adminSignedContractFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/adminSignedContract").get()
                reg.adminSignedContract = url
            }

            // primary identification -> primary.identification URL
            if let f = body.primaryIdentificationFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/primaryIdentification").get()
                if let primary = reg.primary {
                    reg.primary = primary.withIdentification(url)
                }
            }

            // secondary identification -> secondary.identification URL
            if let f = body.secondaryIdentificationFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/secondaryIdentification").get()
                if let secondary = reg.secondary {
                    reg.secondary = secondary.withIdentification(url)
                }
            }
        }

        if RegistrationFlow.documentsComplete(reg), reg.status == .draft { reg.status = .verified }
        reg.record("updated")
        try await reg.save(on: req.db)
        await RegistrationFlow.documentsReceived(reg, req: req)
        return reg
    }

    // POST /admin/registrations/register  (multipart/form-data)
    // draft creation + welcome email + optional file uploads
    func register(req: Request) async throws -> HTTPStatus {
        let registrationRequest = try req.content.decode(TeamRegistrationRequest.self)
        try RegistrationFlow.validateContact(registrationRequest.primaryContact)
        guard !registrationRequest.teamName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Abort(.badRequest) }
        try [registrationRequest.customerSignedContractFile, registrationRequest.adminSignedContractFile, registrationRequest.teamLogoFile, registrationRequest.primaryIdentificationFile, registrationRequest.secondaryIdentificationFile].compactMap { $0 }.forEach(RegistrationFlow.validateFile)

        let newRegistration = TeamRegistration()
        newRegistration.primary = registrationRequest.primaryContact
        newRegistration.secondary = registrationRequest.secondaryContact
        newRegistration.teamName = registrationRequest.teamName
        newRegistration.verein = registrationRequest.verein
        newRegistration.refereerLink = registrationRequest.referCode
        newRegistration.status = .draft
        newRegistration.paidAmount = 0.0
        newRegistration.bundesland = registrationRequest.bundesland
        newRegistration.initialPassword = String.randomString(length: 20)
        newRegistration.customerSignedContract = nil
        newRegistration.adminSignedContract = nil
        newRegistration.teamLogo = nil
        newRegistration.isWelcomeEmailSent = false
        newRegistration.isLoginDataSent = false
        newRegistration.dateCreated = Date.viennaNow

        // Save first to get stable id for upload paths
        try await newRegistration.save(on: req.db)

        // Optional uploads
        let anyFile =
            (registrationRequest.teamLogoFile?.data.readableBytes ?? 0) > 0 ||
            (registrationRequest.customerSignedContractFile?.data.readableBytes ?? 0) > 0 ||
            (registrationRequest.adminSignedContractFile?.data.readableBytes ?? 0) > 0 ||
            (registrationRequest.primaryIdentificationFile?.data.readableBytes ?? 0) > 0 ||
            (registrationRequest.secondaryIdentificationFile?.data.readableBytes ?? 0) > 0

        if anyFile {
            let firebaseManager = req.application.firebaseManager
            try await firebaseManager.authenticate().get()

            let regId = try newRegistration.requireID()
            let basePath = "registrations/\(regId.uuidString)"

            if let f = registrationRequest.teamLogoFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/teamLogo").get()
                newRegistration.teamLogo = url
            }

            if let f = registrationRequest.customerSignedContractFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/customerSignedContract").get()
                newRegistration.customerSignedContract = url
            }

            if let f = registrationRequest.adminSignedContractFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/adminSignedContract").get()
                newRegistration.adminSignedContract = url
            }

            if let f = registrationRequest.primaryIdentificationFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/primaryIdentification").get()
                newRegistration.primary = newRegistration.primary?.withIdentification(url)
            }

            if let f = registrationRequest.secondaryIdentificationFile, f.data.readableBytes > 0 {
                let url = try await firebaseManager.uploadFile(file: f, to: "\(basePath)/secondaryIdentification").get()
                newRegistration.secondary = newRegistration.secondary?.withIdentification(url)
            }

            try await newRegistration.save(on: req.db)
        }

        _ = try? await RegistrationFlow.sendWelcome(req: req, registration: newRegistration).get()

        return .ok
    }

    // POST /admin/registrations/confirm/:id
    func confirm(req: Request) async throws -> HTTPStatus {
        let reg = try await requireRegistration(req: req, param: "id")
        if reg.team != nil {
            try await sendRegistrationApproval(reg, req: req)
            return .ok
        }
        // Repair registrations approved by the legacy flow, which omitted the team link.
        if [.approved, .teamCustomization].contains(reg.status), let owner = reg.user {
            let existing = try await Team.query(on: req.db).filter(\.$user.$id == owner).filter(\.$teamName == reg.teamName).all()
            guard existing.count <= 1 else {
                throw Abort(.conflict, reason: "Mehrere Mannschaften passen zu dieser Anmeldung. Bitte die Verknüpfung manuell prüfen.")
            }
            if let team = existing.first {
                reg.team = try team.requireID()
                reg.status = .approved
                reg.record("teamApproved")
                try await reg.save(on: req.db)
                try await sendRegistrationApproval(reg, req: req)
                return .ok
            }
            // A previous attempt may have saved approval before failing to create the team.
            reg.status = .paid
        }
        try RegistrationFlow.requireEditable(reg)
        try RegistrationFlow.validateContact(reg.primary)
        try RegistrationFlow.validateContact(reg.secondary)
        guard RegistrationFlow.documentsComplete(reg), let balance = reg.paidAmount, balance.isFinite, balance >= 0,
              let leagueId = reg.assignedLeague else {
            throw Abort(.badRequest, reason: "Vertrag, beide Ausweise, Liga und vollständige Zahlung sind erforderlich.")
        }
        let league = try await requireLeagueByID(leagueId, db: req.db)
        let user = try await resolveUser(for: reg, on: req)
        reg.user = try user.requireID()
        // Stable identity makes retries safe even after a crash between the two saves.
        let teamID = try reg.requireID()
        if try await Team.find(teamID, on: req.db) == nil {
            let team = Team(id: teamID,
                sid: String.randomNum(length: 5), userId: user.id,
                leagueId: leagueId, leagueCode: league.code, points: 0, coverimg: "",
                logo: reg.teamLogo ?? "", teamName: reg.teamName,
                foundationYear: Date.viennaNow.yearString, membershipSince: Date.viennaNow.yearString,
                averageAge: "0", coach: Trainer(name: "", email: "", image: ""),
                trikot: Trikot(home: "", away: ""), balance: balance,
                usremail: user.email, usrpass: nil, usrtel: reg.primary?.phone, kaution: reg.kaution)
            do { try await team.create(on: req.db) }
            catch { guard try await Team.find(teamID, on: req.db) != nil else { throw error } }
        }
        reg.team = teamID
        reg.status = .approved
        reg.record("teamApproved")
        try await reg.save(on: req.db)
        try await sendRegistrationApproval(reg, req: req)
        return .ok
    }

    private func sendRegistrationApproval(_ reg: TeamRegistration, req: Request) async throws {
        guard reg.isLoginDataSent != true else { return }
        guard let userID = reg.user, let user = try await User.find(userID, on: req.db) else { throw Abort(.notFound) }
        let sendsCredentials = userID == reg.id
        try await RegistrationFlow.trackDelivery(reg, event: "approved", req: req) {
            if sendsCredentials {
                guard let password = reg.initialPassword, try Bcrypt.verify(password, created: user.passwordHash) else {
                    throw Abort(.conflict, reason: "Das Startpasswort ist nicht mehr gültig. Bitte das Passwort in der Mannschaftsverwaltung zurücksetzen.")
                }
                _ = try await EmailController().sendTeamLogin(req: req, recipient: user.email, email: user.email, password: password, registration: reg).get()
            } else {
                _ = try await EmailController().sendRegistrationNotice(req: req, recipient: user.email, event: "approved", registration: reg, values: [:]).get()
            }
        }
    }

    // POST /admin/registrations/reject/:id
    func reject(req: Request) async throws -> HTTPStatus {
        let reg = try await requireRegistration(req: req, param: "id")
        guard reg.team == nil else { throw Abort(.conflict, reason: "Die Mannschaft wurde bereits angelegt.") }
        reg.record("teamRejected")
        reg.status = .rejected
        try await reg.save(on: req.db)
        try await RegistrationFlow.notify(reg, event: "rejected", req: req)
        return .ok
    }

    // POST /admin/registrations/assign/:id/league/:leagueid
    func assignLeague(req: Request) async throws -> HTTPStatus {
        let fees = try await FeeService.forRequest(req)
        let reg = try await requireRegistration(req: req, param: "id")
        guard let leagueID = req.parameters.get("leagueid", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid leagueid.")
        }

        try RegistrationFlow.requireEditable(reg)
        guard RegistrationFlow.documentsComplete(reg) else {
            throw Abort(.conflict, reason: "Bitte zuerst den unterschriebenen Vertrag und beide Ausweise vollständig einreichen lassen.")
        }
        try RegistrationFlow.validateContact(reg.primary)
        try RegistrationFlow.validateContact(reg.secondary)
        guard reg.assignedLeague == nil else {
            throw Abort(.conflict, reason: "Die Liga wurde bereits zugewiesen. Verwenden Sie Zahlungsinformation erneut senden.")
        }
        let league = try await requireLeagueByID(leagueID, db: req.db)

        let quote = try LeagueQuote(league, fees: fees)
        if let expected = req.query[String.self, at: "totalMinor"], Int(expected) != quote.totalMinor {
            throw Abort(.conflict, reason: "Der Preis hat sich geändert. Bitte die Liga erneut auswählen.")
        }

        reg.record("leagueAssigned")
        reg.assignedLeague = leagueID
        reg.kaution = fees.fee(.registrationDeposit).euros
        reg.appliedFees = [fees.fee(.registrationDeposit), fees.fee(.registrationPerGame)]

        reg.paidAmount = -Double(quote.totalMinor) / 100
        try await reg.save(on: req.db)
        try await sendRegistrationPayment(reg, req: req)

        return .ok
    }

    // POST /admin/registrations/updatePayment/:id
    func updatePaymentConfirmation(req: Request) async throws -> HTTPStatus {
        let reg = try await requireRegistration(req: req, param: "id")
        try RegistrationFlow.requireEditable(reg)
        let paymentRequest = try req.content.decode(UpdatePaymentRequest.self)
        // An incoming transfer can precede the documents. Deductions and approval still require them.
        guard reg.assignedLeague != nil, paymentRequest.paidAmount.isFinite, paymentRequest.paidAmount != 0,
              paymentRequest.paidAmount > 0 || RegistrationFlow.documentsComplete(reg) else {
            throw Abort(.badRequest, reason: "Liga und gültiger Zahlungsbetrag erforderlich. Abzüge erst nach vollständigen Unterlagen.")
        }

        let updated = try await RegistrationFlow.recordPayment(reg, amount: paymentRequest.paidAmount,
            paymentID: paymentRequest.paymentId ?? UUID(), req: req)
        try? await RegistrationFlow.notify(updated, event: "paymentReceived", req: req)
        return .ok
    }

    // POST /admin/registrations/completeRegistration/:id
    func startTeamCustomization(req: Request) async throws -> HTTPStatus {
        // Compatibility endpoint: use the same validated, idempotent approval.
        try await confirm(req: req)
    }
}

// MARK: - Helpers
private extension AdminController {

    func requireRegistration(req: Request, param: String) async throws -> TeamRegistration {
        guard let id = req.parameters.get(param, as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid registration ID.")
        }
        guard let reg = try await TeamRegistration.find(id, on: req.db) else {
            throw Abort(.notFound, reason: "Registration not found.")
        }
        return reg
    }

    func requireLeagueByID(_ id: UUID, db: Database) async throws -> League {
        guard let league = try await League.find(id, on: db) else {
            throw Abort(.notFound, reason: "League not found.")
        }
        return league
    }

    // Rule preserved:
    // - If registration.user exists -> use that user (do NOT create new).
    // - Else create a user from primary contact.
    func resolveUser(for registration: TeamRegistration, on req: Request) async throws -> User {
        if let attachedUserId = registration.user {
            guard let user = try await User.find(attachedUserId, on: req.db) else {
                throw Abort(.notFound, reason: "Attached user not found")
            }
            guard user.type == .team else {
                throw Abort(.conflict, reason: "Bitte einen Mannschaftsbenutzer zuordnen.")
            }
            return user
        }

        let primaryEmail = (registration.primary?.email ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !primaryEmail.isEmpty else {
            throw Abort(.badRequest, reason: "Primary contact email is missing")
        }

        let accountID = try registration.requireID()
        if let existing = try await User.find(accountID, on: req.db) { return existing }
        if let existing = try await User.query(on: req.db).filter(\.$email == primaryEmail.lowercased()).first() {
            guard existing.type == .team else {
                throw Abort(.conflict, reason: "Diese E-Mail gehört zu einem anderen Kontotyp. Bitte die Zuordnung prüfen.")
            }
            // Admin approval links the existing account, without changing its credentials.
            return existing
        }
        let password = registration.initialPassword ?? String.randomString(length: 8)
        if registration.initialPassword == nil {
            registration.initialPassword = password
            try await registration.save(on: req.db)
        }

        let userSignup = UserSignup(
            id: String.randomString(length: 5),
            firstName: registration.primary?.first ?? "",
            lastName: registration.primary?.last ?? "",
            email: primaryEmail,
            password: password,
            type: .team,
            tel: registration.primary?.phone
        )

        let user = try User.create(from: userSignup)
        user.id = accountID
        do { try await user.create(on: req.db) }
        catch { guard let existing = try await User.find(accountID, on: req.db) else { throw error }; return existing }
        return user
    }

}

extension AdminController {
    func resendRegistrationWelcome(req: Request) async throws -> HTTPStatus {
        let registration = try await requireRegistration(req: req, param: "id")
        return try await RegistrationFlow.sendWelcome(req: req, registration: registration).get()
    }

    func requestRegistrationDocuments(req: Request) async throws -> HTTPStatus {
        let registration = try await requireRegistration(req: req, param: "id")
        let values = try await RegistrationFlow.prepareDocumentInvitation(registration, req: req)
        try await RegistrationFlow.notify(registration, event: "documentsRequested", req: req, values: values)
        return .ok
    }
}

extension AdminController {
    func resendRegistrationPayment(req: Request) async throws -> HTTPStatus {
        let registration = try await requireRegistration(req: req, param: "id")
        try RegistrationFlow.requireEditable(registration)
        guard RegistrationFlow.documentsComplete(registration), registration.assignedLeague != nil else {
            throw Abort(.badRequest, reason: "Vollständige Unterlagen und Ligazuweisung erforderlich.")
        }
        try await sendRegistrationPayment(registration, req: req)
        return .ok
    }

    private func sendRegistrationPayment(_ registration: TeamRegistration, req: Request) async throws {
        try await RegistrationFlow.trackDelivery(registration, event: "paymentRequested", req: req) {
            _ = try await EmailController().sendPaymentMail(req: req, recipient: registration.primary?.email ?? "", registration: registration).get()
        }
    }
}

extension AdminController {
    func resendRegistrationNotification(req: Request) async throws -> HTTPStatus {
        let registration = try await requireRegistration(req: req, param: "id")
        let event = try req.parameters.require("event")
        switch event {
        case "documentsRequested": return try await requestRegistrationDocuments(req: req)
        case "statusLink": try await RegistrationFlow.notify(registration, event: event, req: req)
        case "paymentRequested": return try await resendRegistrationPayment(req: req)
        case "rejected":
            guard registration.status == .rejected else { throw Abort(.conflict) }
            return try await reject(req: req)
        case "approved":
            guard registration.team != nil else { throw Abort(.conflict) }
            try await sendRegistrationApproval(registration, req: req)
        case "documentsReceived":
            guard RegistrationFlow.documentsComplete(registration) else { throw Abort(.conflict) }
            try await RegistrationFlow.notify(registration, event: event, req: req)
        case "paymentReceived":
            guard registration.emailDeliveries?[event] != nil else { throw Abort(.conflict) }
            try await RegistrationFlow.notify(registration, event: event, req: req)
        case "adminRequestReceived", "adminDocumentsReceived":
            try await RegistrationFlow.notify(registration, event: event, req: req,
                recipient: Environment.get("REGISTRATION_ADMIN_EMAIL") ?? "office@oekfb.eu")
        default: throw Abort(.badRequest, reason: "Unbekannte Benachrichtigung.")
        }
        return .ok
    }
}
