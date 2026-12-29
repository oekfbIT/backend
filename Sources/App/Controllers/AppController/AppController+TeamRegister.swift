//
//  TeamRegistration+EmailVerification.swift
//  oekfbbackend
//
//  Created by Alon Yakoby on 28.01.26.
//

import Foundation
import Vapor
import Fluent


extension AppController {

    func setupPublicTeamRegistrationRoutes(on root: RoutesBuilder) {
        let application = root.grouped("application").grouped(ProtectedResponseMiddleware())
        application.get("contract") { _ -> RegistrationContractResponse in
            RegistrationContractResponse(url: try RegistrationFlow.contractURL().absoluteString)
        }
        application.post("request", use: requestTeamRegistration)
        application.post("resendVerification", use: resendTeamVerification)
        application.grouped("user", "verify").get(":code", use: verifyEmailByCode)
    }

    func setupTeamRegistrationRoutes(on root: RoutesBuilder) {
        let teamregistration = root.grouped("application")

        // ✅ NEW: apply -> create TeamRegistration + upload docs
        teamregistration.post("apply", use: applyTeamApplication)
        // => POST /app/application/apply

        // ✅ registrations by user id
        let registrations = teamregistration.grouped("registrations")

        // existing
        registrations.get("user", ":userId", use: getTeamRegistrationsByUser)

        // ✅ NEW: get by registration id
        registrations.get(":registrationId", use: getTeamRegistrationById)
        // => GET /app/application/registrations/:registrationId

        // ✅ NEW: patch/update by registration id
        registrations.patch(":registrationId", use: updateTeamRegistration)
        // => PATCH /app/application/registrations/:registrationId
    }

    // POST /app/application/apply
    func applyTeamApplication(req: Request) async throws -> TeamAppApplicationResponse {
        let input = try req.content.decode(TeamAppApplicationRequest.self)
        let authenticatedUser = try req.auth.require(User.self)
        let authenticatedUserID = try authenticatedUser.requireID()
        let userId = authenticatedUser.type == .admin ? input.userid : authenticatedUserID

        guard authenticatedUser.type == .admin || input.userid == authenticatedUserID else {
            throw Abort(.forbidden, reason: "You can only submit an application for your own account.")
        }
        let user = authenticatedUser.type == .admin
            ? try await User.find(userId, on: req.db)
            : authenticatedUser
        guard let user else { throw Abort(.unauthorized, reason: "User not found.") }
        guard user.type == .team else {
            throw Abort(.forbidden, reason: "Only team users can apply.")
        }


        guard user.verified == true else {
            throw Abort(.forbidden, reason: "Bitte bestätigen Sie zuerst Ihre E-Mail-Adresse.")
        }
        try RegistrationFlow.validateContact(input.primary)
        try RegistrationFlow.validateContact(input.secondary)
        guard !input.teamName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Abort(.badRequest) }

        try await RegistrationFlow.claimWebsiteRegistrations(for: user, req: req)

        // Prevent multiple active registrations
        if let _ = try await TeamRegistration.query(on: req.db)
            .filter(\.$user == userId)
            .filter(\.$status != .completed)
            .filter(\.$status != .rejected)
            .first()
        {
            throw Abort(.conflict, reason: "Es existiert bereits eine aktive Anmeldung für diesen Benutzer.")
        }

        let files = [input.primaryIdentification, input.secondaryIdentification, input.signedContract, input.teamLogo].compactMap { $0 }
        try files.forEach(RegistrationFlow.validateFile)
        if !files.isEmpty { try await RegistrationFlow.prepareUploads(req: req) }
        let basePath = "teamapplications/\(userId.uuidString)/\(UUID().uuidString)"
        func upload(_ file: File?, name: String) async throws -> String? {
            guard let file else { return nil }
            return try await RegistrationFlow.upload(file, to: "\(basePath)/\(name)", req: req)
        }
        let primaryIdUrl = try await upload(input.primaryIdentification, name: "primary_id")
        let secondaryIdUrl = try await upload(input.secondaryIdentification, name: "secondary_id")
        let contractUrl = try await upload(input.signedContract, name: "signed_contract")
        let logoUrl = try await upload(input.teamLogo, name: "team_logo")

        // ✅ attach identification URLs into ContactPerson objects
        let primary = ContactPerson(
            first: input.primary.first,
            last: input.primary.last,
            phone: input.primary.phone,
            email: input.primary.email,
            identification: primaryIdUrl
        )

        let secondary = ContactPerson(
            first: input.secondary.first,
            last: input.secondary.last,
            phone: input.secondary.phone,
            email: input.secondary.email,
            identification: secondaryIdUrl
        )

        // ✅ create registration
        let registration = TeamRegistration(
            id: nil,
            primary: primary,
            secondary: secondary,
            verein: input.verein,
            teamName: input.teamName,
            status: .draft,
            bundesland: input.bundesland,
            initialPassword: String.randomString(length: 8), // required by your migration
            refereerLink: nil,
            assignedLeague: nil,
            customerSignedContract: contractUrl,
            adminSignedContract: nil,
            teamLogo: logoUrl,
            paidAmount: 0.0,
            user: userId,
            team: nil,
            isWelcomeEmailSent: false,
            isLoginDataSent: false,
            dateCreated: Date.viennaNow,
            kaution: nil
        )

        if RegistrationFlow.documentsComplete(registration) { registration.status = .verified }
        try await registration.save(on: req.db)
        let regId = try registration.requireID()

        _ = try? await RegistrationFlow.sendWelcome(req: req, registration: registration).get()
        await RegistrationFlow.documentsReceived(registration, req: req)

        return TeamAppApplicationResponse(
            registrationId: regId,
            status: registration.status,
            created: registration.dateCreated
        )
    }

    // GET /app/application/registrations/user/:userId
    func getTeamRegistrationsByUser(req: Request) async throws -> [TeamApplicationDetail] {
        guard
            let userIdParam = req.parameters.get("userId"),
            let userId = UUID(uuidString: userIdParam)
        else {
            throw Abort(.badRequest, reason: "Invalid or missing userId.")
        }

        try authorizeApplicationUser(userId, req: req)
        if let user = try await User.find(userId, on: req.db) {
            try await RegistrationFlow.claimWebsiteRegistrations(for: user, req: req)
        }

        return try await TeamRegistration.query(on: req.db)
            .filter(\.$user == userId)
            .filter(\.$status != .completed)
            .sort(\.$dateCreated, .descending) // optional
            .all()
            .map { $0.asApplicationDetail() }
    }

    // POST /app/teamregistration/request
    func requestTeamRegistration(req: Request) async throws -> TeamAppRegistrationResponse {
        let input = try req.content.decode(TeamAppRegistrationRequest.self)

        let email = input.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard email.contains("@"), input.password.count >= 8,
              !input.firstName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !input.lastName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Abort(.badRequest, reason: "Name, gültige E-Mail und Passwort mit mindestens 8 Zeichen erforderlich.")
        }
        let user: User
        if let existing = try await User.query(on: req.db).filter(\.$email == email).first() {
            guard existing.type == .team, existing.verified != true,
                  try Bcrypt.verify(input.password, created: existing.passwordHash) else {
                throw Abort(.conflict, reason: "Dieses Konto existiert bereits. Bitte anmelden oder Passwort zurücksetzen.")
            }
            // A failed/expired verification email can be retried with the same account credentials.
            user = existing
        } else {
            user = User(userID: UUID().uuidString, type: .team, firstName: input.firstName,
                lastName: input.lastName, verified: false, email: email, tel: input.tel,
                passwordHash: try Bcrypt.hash(input.password))
            try await user.save(on: req.db)
        }
        try await sendTeamVerification(user, req: req)
        return TeamAppRegistrationResponse(userId: try user.requireID(), email: email, verified: false)
    }

    struct ResendTeamVerificationRequest: Content { let email: String; let password: String }

    func resendTeamVerification(req: Request) async throws -> HTTPStatus {
        let input = try req.content.decode(ResendTeamVerificationRequest.self)
        let email = input.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let user = try await User.query(on: req.db).filter(\.$email == email).first(),
              user.type == .team, try Bcrypt.verify(input.password, created: user.passwordHash) else {
            throw Abort(.unauthorized, reason: "Bitte prüfen Sie Ihre Zugangsdaten.")
        }
        if user.verified == true { return .ok }
        try await sendTeamVerification(user, req: req)
        return .ok
    }

    private func sendTeamVerification(_ user: User, req: Request) async throws {
        let email = user.email
        let userId = try user.requireID()

        if let previous = try await VerificationCode.query(on: req.db).filter(\.$userid == userId).sort(\.$created, .descending).first(),
           let created = previous.created, created > Date.viennaNow.addingTimeInterval(-60) {
            throw Abort(.tooManyRequests, reason: "Bitte eine Minute warten, bevor Sie den Bestätigungslink erneut anfordern.")
        }

        // Link tokens must not be guessable. Keep the value URL-safe so it can
        // be embedded directly in the client verification route.
        let code = [UInt8].random(count: 32).base64
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let verification = VerificationCode(
            code: code,
            userid: userId,
            email: email,
            status: .sent
        )
        try await verification.save(on: req.db)

        // Send verification LINK (backend GET route)
        let verificationUrl = "\(try RegistrationFlow.homepageURL())/#/app/application/user/verify/\(code)"
        let emailController = EmailController()
        do {
            _ = try await emailController.sendEmailVerificationLink(req: req, recipient: email, verificationUrl: verificationUrl).get()
        } catch {
            try await verification.delete(on: req.db)
            throw error
        }

    }

    // GET /app/user/verify/:code
    func verifyEmailByCode(req: Request) async throws -> HTTPStatus {
        guard let code = req.parameters.get("code") else {
            throw Abort(.badRequest, reason: "Missing verification code.")
        }

        // find ALL verifications that match this code (use latest one)
        let matches = try await VerificationCode.query(on: req.db)
            .filter(\.$code == code)
            .sort(\.$created, .descending)
            .all()

        guard let verification = matches.first,
              (verification.status == .sent || verification.status == .verified),
              let created = verification.created,
              created > Date.viennaNow.addingTimeInterval(-24 * 60 * 60) else {
            throw Abort(.badRequest, reason: "Invalid or expired verification link.")
        }

        // Find the user from the verification
        let user: User? = await {
            if let uid = verification.userid {
                return try? await User.find(uid, on: req.db)
            }
            if let mail = verification.email {
                return try? await User.query(on: req.db).filter(\.$email == mail).first()
            }
            return nil
        }()

        guard let user else {
            throw Abort(.notFound, reason: "User not found for this verification.")
        }

        // already verified -> just return ok
        if user.verified == true {
            return .ok
        }

        // Consume only this verification record. High-entropy tokens are unique,
        // and changing every record with the same value made legacy short-code
        // collisions capable of verifying unrelated accounts.
        user.verified = true
        try await user.save(on: req.db)

        verification.status = .verified
        try await verification.save(on: req.db)

        return .ok
    }

    private func htmlResponse(_ html: String) -> Response {
        var headers = HTTPHeaders()
        headers.add(name: .contentType, value: "text/html; charset=utf-8")
        return Response(status: .ok, headers: headers, body: .init(string: html))
    }
    
    // GET /app/application/registrations/:registrationId
    func getTeamRegistrationById(req: Request) async throws -> TeamApplicationDetail {
        guard
            let regIdParam = req.parameters.get("registrationId"),
            let regId = UUID(uuidString: regIdParam)
        else {
            throw Abort(.badRequest, reason: "Invalid or missing registrationId.")
        }

        guard let registration = try await TeamRegistration.find(regId, on: req.db) else {
            throw Abort(.notFound, reason: "Registration not found.")
        }

        try authorizeApplicationRegistration(registration, req: req)

        return registration.asApplicationDetail()
    }

    // PATCH /app/application/registrations/:registrationId
    func updateTeamRegistration(req: Request) async throws -> TeamApplicationDetail {
        guard
            let regIdParam = req.parameters.get("registrationId"),
            let regId = UUID(uuidString: regIdParam)
        else {
            throw Abort(.badRequest, reason: "Invalid or missing registrationId.")
        }

        guard let registration = try await TeamRegistration.find(regId, on: req.db) else {
            throw Abort(.notFound, reason: "Registration not found.")
        }

        try authorizeApplicationRegistration(registration, req: req)
        let isAdmin = try req.auth.require(User.self).type == .admin
        try RegistrationFlow.requireEditable(registration)

        // Branch by Content-Type
        let contentType = req.headers.contentType

        // ----------------------------
        // 1) MULTIPART (files + fields)
        // ----------------------------
        if contentType?.type == "multipart" {
            let input = try req.content.decode(UpdateTeamRegistrationMultipartRequest.self)

            // 1) patch non-file fields (only if provided)
            if let primaryJSON = input.primary {
                let primary = try decodeContactPersonJSON(primaryJSON, field: "primary")
                var updated = primary
                updated.identification = registration.primary?.identification
                registration.primary = updated
            }
            if let secondaryJSON = input.secondary {
                let secondary = try decodeContactPersonJSON(secondaryJSON, field: "secondary")
                var updated = secondary
                updated.identification = registration.secondary?.identification
                registration.secondary = updated
            }
            if let verein = input.verein { registration.verein = verein }

            if let teamName = input.teamName { registration.teamName = teamName }
            if isAdmin, let status = try parseStatus(input.status) { registration.status = status }
            if let bundesland = try parseBundesland(input.bundesland) { registration.bundesland = bundesland }

            if let refereerLink = input.refereerLink { registration.refereerLink = refereerLink }
            if isAdmin, let assignedLeague = try parseUUID(input.assignedLeague, field: "assignedLeague") {
                registration.assignedLeague = assignedLeague
            }

            if isAdmin, let customerSignedContract = input.customerSignedContract {
                registration.customerSignedContract = customerSignedContract
            }
            if isAdmin, let adminSignedContract = input.adminSignedContract {
                registration.adminSignedContract = adminSignedContract
            }
            if let teamLogo = input.teamLogo {
                registration.teamLogo = teamLogo
            }

            if isAdmin {
                if let paidAmount = input.paidAmount { registration.paidAmount = paidAmount }
                if let user = try parseUUID(input.user, field: "user") { registration.user = user }
                if let team = try parseUUID(input.team, field: "team") { registration.team = team }
                if let isWelcomeEmailSent = input.isWelcomeEmailSent { registration.isWelcomeEmailSent = isWelcomeEmailSent }
                if let isLoginDataSent = input.isLoginDataSent { registration.isLoginDataSent = isLoginDataSent }
                if let kaution = input.kaution { registration.kaution = kaution }
            }

            // 2) upload files if present, update URLs accordingly
            let hasAnyFile =
                input.primaryIdentification != nil ||
                input.secondaryIdentification != nil ||
                input.signedContract != nil ||
                input.teamLogoFile != nil

            try [input.primaryIdentification, input.secondaryIdentification, input.signedContract, input.teamLogoFile].compactMap { $0 }.forEach(RegistrationFlow.validateFile)
            if hasAnyFile {
                try await RegistrationFlow.prepareUploads(req: req)

                // stable path per registration (overwrite-friendly)
                let basePath = "teamapplications/\(regId.uuidString)/\(UUID().uuidString)"

                func uploadIfPresent(_ file: File?, to path: String) async throws -> String? {
                    guard let file else { return nil }
                    return try await RegistrationFlow.upload(file, to: path, req: req)
                }

                if let url = try await uploadIfPresent(input.primaryIdentification, to: "\(basePath)/primary_id") {
                    var p = registration.primary
                    p?.identification = url
                    registration.primary = p
                }

                if let url = try await uploadIfPresent(input.secondaryIdentification, to: "\(basePath)/secondary_id") {
                    var s = registration.secondary
                    s?.identification = url
                    registration.secondary = s
                }

                if let url = try await uploadIfPresent(input.signedContract, to: "\(basePath)/signed_contract") {
                    registration.customerSignedContract = url
                }

                if let url = try await uploadIfPresent(input.teamLogoFile, to: "\(basePath)/team_logo") {
                    registration.teamLogo = url
                }
            }

            guard !registration.teamName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Abort(.badRequest, reason: "Mannschaftsname fehlt.") }
            try RegistrationFlow.validateContact(registration.primary)
            try RegistrationFlow.validateContact(registration.secondary)
            if RegistrationFlow.documentsComplete(registration), registration.status == .draft { registration.status = .verified }
            registration.record("updated")
            try await registration.save(on: req.db)
            await RegistrationFlow.documentsReceived(registration, req: req)
            return registration.asApplicationDetail()
        }

        // ----------------------------
        // 2) JSON (existing behavior)
        // ----------------------------
        let input = try req.content.decode(UpdateTeamRegistrationRequest.self)

        if var primary = input.primary { primary.identification = registration.primary?.identification; registration.primary = primary }
        if var secondary = input.secondary { secondary.identification = registration.secondary?.identification; registration.secondary = secondary }
        if let verein = input.verein { registration.verein = verein }

        if let teamName = input.teamName { registration.teamName = teamName }
        if isAdmin, let status = input.status { registration.status = status }
        if let bundesland = input.bundesland { registration.bundesland = bundesland }

        if let refereerLink = input.refereerLink { registration.refereerLink = refereerLink }
        if isAdmin, let assignedLeague = input.assignedLeague { registration.assignedLeague = assignedLeague }

        if isAdmin, let customerSignedContract = input.customerSignedContract { registration.customerSignedContract = customerSignedContract }
        if isAdmin, let adminSignedContract = input.adminSignedContract { registration.adminSignedContract = adminSignedContract }
        if let teamLogo = input.teamLogo { registration.teamLogo = teamLogo }

        if isAdmin {
            if let paidAmount = input.paidAmount { registration.paidAmount = paidAmount }
            if let user = input.user { registration.user = user }
            if let team = input.team { registration.team = team }
            if let isWelcomeEmailSent = input.isWelcomeEmailSent { registration.isWelcomeEmailSent = isWelcomeEmailSent }
            if let isLoginDataSent = input.isLoginDataSent { registration.isLoginDataSent = isLoginDataSent }
            if let kaution = input.kaution { registration.kaution = kaution }
        }

        guard !registration.teamName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Abort(.badRequest, reason: "Mannschaftsname fehlt.") }
        try RegistrationFlow.validateContact(registration.primary)
        try RegistrationFlow.validateContact(registration.secondary)
        if RegistrationFlow.documentsComplete(registration), registration.status == .draft { registration.status = .verified }
        registration.record("updated")
        try await registration.save(on: req.db)
        await RegistrationFlow.documentsReceived(registration, req: req)
        return registration.asApplicationDetail()
    }

}

private func authorizeApplicationUser(_ userID: UUID, req: Request) throws {
    let user = try req.auth.require(User.self)
    guard user.type == .admin || user.id == userID else {
        throw Abort(.forbidden, reason: "You can only access your own registration.")
    }
}

private func authorizeApplicationRegistration(_ registration: TeamRegistration, req: Request) throws {
    guard let ownerID = registration.user else {
        throw Abort(.forbidden, reason: "This registration has no account owner.")
    }
    try authorizeApplicationUser(ownerID, req: req)
}
struct TeamAppRegistrationRequest: Content {
    let firstName: String
    let lastName: String
    let email: String
    let tel: String?
    let password: String
}

struct TeamAppRegistrationResponse: Content {
    let userId: UUID
    let email: String
    let verified: Bool
}

struct TeamAppApplicationRequest: Content {
    // Form fields
    let userid: UUID
    let teamName: String
    let verein: String?
    let bundesland: Bundesland

    // These come as JSON-strings from the app (LosslessStringConvertible works)
    let primary: ContactPerson
    let secondary: ContactPerson

    // Files
    let primaryIdentification: File?
    let secondaryIdentification: File?
    let signedContract: File?
    let teamLogo: File?
}

struct TeamAppApplicationResponse: Content {
    let registrationId: UUID
    let status: TeamRegistrationStatus
    let created: Date?
}

/// Owner-facing registration data. Identification documents, signed-contract
/// URLs, generated passwords and internal delivery flags remain admin-only.
struct TeamApplicationContact: Content {
    let first: String
    let last: String
    let phone: String
    let email: String
    let identificationUploaded: Bool
}

struct TeamApplicationDetail: Content {
    let id: UUID?
    let primary: TeamApplicationContact?
    let secondary: TeamApplicationContact?
    let verein: String?
    let teamName: String
    let status: TeamRegistrationStatus
    let bundesland: Bundesland
    let refereerLink: String?
    let assignedLeague: UUID?
    let customerSignedContractUploaded: Bool
    let teamLogo: String?
    let paidAmount: Double?
    let user: UUID?
    let team: UUID?
    let dateCreated: Date?
    let kaution: Double?
}

private extension ContactPerson {
    func asApplicationContact() -> TeamApplicationContact {
        TeamApplicationContact(
            first: first,
            last: last,
            phone: phone,
            email: email,
            identificationUploaded: identification?.isEmpty == false
        )
    }
}

private extension TeamRegistration {
    func asApplicationDetail() -> TeamApplicationDetail {
        TeamApplicationDetail(
            id: id,
            primary: primary?.asApplicationContact(),
            secondary: secondary?.asApplicationContact(),
            verein: verein,
            teamName: teamName,
            status: status,
            bundesland: bundesland,
            refereerLink: refereerLink,
            assignedLeague: assignedLeague,
            customerSignedContractUploaded: customerSignedContract?.isEmpty == false,
            teamLogo: teamLogo,
            paidAmount: paidAmount,
            user: user,
            team: team,
            dateCreated: dateCreated,
            kaution: kaution
        )
    }
}

struct UpdateTeamRegistrationRequest: Content {
    var primary: ContactPerson?
    var secondary: ContactPerson?
    var verein: String?

    var teamName: String?
    var status: TeamRegistrationStatus?
    var bundesland: Bundesland?

    var refereerLink: String?
    var assignedLeague: UUID?

    var customerSignedContract: String?
    var adminSignedContract: String?
    var teamLogo: String?

    var paidAmount: Double?
    var user: UUID?
    var team: UUID?

    var isWelcomeEmailSent: Bool?
    var isLoginDataSent: Bool?

    var kaution: Double?
}

// MARK: - Multipart request (strings + files)
//
// IMPORTANT: For multipart/form-data, primary/secondary should be JSON strings.
// Example "primary": {"first":"A","last":"B","phone":"...","email":"...","identification":null}
struct UpdateTeamRegistrationMultipartRequest: Content {
    var primary: String?
    var secondary: String?
    var verein: String?

    var teamName: String?
    var status: String?
    var bundesland: String?

    var refereerLink: String?
    var assignedLeague: String?

    // URLs still allowed as fallback (if client sends)
    var customerSignedContract: String?
    var adminSignedContract: String?
    var teamLogo: String?

    // Files (optional overwrite / fill missing)
    var primaryIdentification: File?
    var secondaryIdentification: File?
    var signedContract: File?
    var teamLogoFile: File?     // avoid name clash with teamLogo string

    var paidAmount: Double?
    var user: String?
    var team: String?

    var isWelcomeEmailSent: Bool?
    var isLoginDataSent: Bool?

    var kaution: Double?
}

private func decodeContactPersonJSON(_ raw: String, field: String) throws -> ContactPerson {
    guard let data = raw.data(using: .utf8) else {
        throw Abort(.badRequest, reason: "Invalid \(field) JSON.")
    }
    do {
        return try JSONDecoder().decode(ContactPerson.self, from: data)
    } catch {
        throw Abort(.badRequest, reason: "Could not decode \(field).")
    }
}

private func parseUUID(_ raw: String?, field: String) throws -> UUID? {
    guard let raw, !raw.isEmpty else { return nil }
    guard let uuid = UUID(uuidString: raw) else {
        throw Abort(.badRequest, reason: "Invalid UUID for \(field).")
    }
    return uuid
}

private func parseBundesland(_ raw: String?) throws -> Bundesland? {
    guard let raw, !raw.isEmpty else { return nil }
    // if Bundesland is RawRepresentable by String:
    if let v = Bundesland(rawValue: raw) {
        return v
    }
    throw Abort(.badRequest, reason: "Invalid bundesland.")
}

private func parseStatus(_ raw: String?) throws -> TeamRegistrationStatus? {
    guard let raw, !raw.isEmpty else { return nil }
    if let v = TeamRegistrationStatus(rawValue: raw) {
        return v
    }
    throw Abort(.badRequest, reason: "Invalid status.")
}

struct RegistrationContractResponse: Content { let url: String }
