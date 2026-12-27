import Foundation
import Vapor
import Fluent

// Serializes account mutations within this server, including email delivery.
// Mongo standalone deployments do not support database transactions.
private actor TeamAccountGate {
    static let shared = TeamAccountGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

extension AdminController {
    struct TeamAccountUser: Content {
        let id: UUID
        let userID: String
        let firstName: String
        let lastName: String
        let email: String
        let tel: String?
        let verified: Bool?
        let type: UserType

        init(_ user: User) throws {
            id = try user.requireID()
            userID = user.userID
            firstName = user.firstName
            lastName = user.lastName
            email = user.email
            tel = user.tel
            verified = user.verified
            type = user.type
        }
    }

    struct TeamAccountTeam: Content {
        let id: UUID
        let name: String
        let sid: String?
    }

    struct TeamAccountResponse: Content {
        let user: TeamAccountUser?
        let teams: [TeamAccountTeam]
        var assignedUserId: UUID? = nil
        var previousUserDeleted: Bool = false
        var cleanupPending: Bool = false
    }

    struct AssignTeamAccountRequest: Content {
        let userId: UUID
        let expectedUserId: UUID?
    }

    struct ResetTeamAccountResponse: Content {
        let emailSent: Bool
        let cleanupPending: Bool
    }

    struct ResetTeamAccountRequest: Content {
        let expectedUserId: UUID
    }

    struct CreateTeamAccountRequest: Content {
        let expectedUserId: UUID?
        let firstName: String
        let lastName: String
        let email: String
        let password: String
    }

    struct UpdateTeamCredentialsRequest: Content {
        let expectedUserId: UUID
        let email: String?
        let password: String?
    }

    func setupTeamAccountRoutes(on root: RoutesBuilder) {
        root.get("teams", "logins", use: getAllTeamUsers)
        root.get("users", "selection", use: searchTeamAccounts)
        root.get("teams", ":id", "user", use: getTeamAccount)
        root.put("teams", ":id", "user", use: assignTeamAccount)
        root.post("teams", ":id", "user", "reset-password", use: resetTeamAccountPassword)
        let editor = root.grouped(PermissionMiddleware(.teamsUpdate)).grouped("teams", ":id", "user")
        editor.grouped(PermissionMiddleware(.usersCreate)).post(use: createTeamAccount)
        editor.grouped(PermissionMiddleware(.usersUpdate)).patch(use: updateTeamCredentials)
    }

    // Paginate before building DTOs. Never encode User or User.Public here.
    func searchTeamAccounts(req: Request) async throws -> Page<TeamAccountUser> {
        let query = (try? req.query.get(String.self, at: "q"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let page = max(1, (try? req.query.get(Int.self, at: "page")) ?? 1)
        let per = min(50, max(1, (try? req.query.get(Int.self, at: "per")) ?? 10))
        let users = User.query(on: req.db).filter(\.$type == .team)
        // Match all words across names/email; exact UUID lookup also supported.
        for word in query.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
            users.group(.or) { group in
                group.filter(\.$email ~~ Self.teamAccountSearchPattern(word))
                group.filter(\.$firstName ~~ Self.teamAccountSearchPattern(word))
                group.filter(\.$lastName ~~ Self.teamAccountSearchPattern(word))
                group.filter(\.$userID ~~ Self.teamAccountSearchPattern(word))
                if let id = UUID(uuidString: word) { group.filter(\.$id == id) }
            }
        }
        let result = try await users.sort(\.$email).sort(\.$id)
            .paginate(PageRequest(page: page, per: per))
        return Page(items: try result.items.map(TeamAccountUser.init), metadata: result.metadata)
    }

    func getTeamAccount(req: Request) async throws -> TeamAccountResponse {
        let team = try await accountTeam(req)
        return try await accountResponse(userId: team.$user.id, db: req.db)
    }

    func assignTeamAccount(req: Request) async throws -> TeamAccountResponse {
        let body = try req.content.decode(AssignTeamAccountRequest.self)
        await TeamAccountGate.shared.acquire()
        do {
            let result = try await assignTeamAccount(req: req, body: body)
            await TeamAccountGate.shared.release()
            return result
        } catch {
            await TeamAccountGate.shared.release()
            throw error
        }
    }

    private func assignTeamAccount(req: Request, body: AssignTeamAccountRequest) async throws -> TeamAccountResponse {
        let team = try await accountTeam(req, expectedUserId: body.expectedUserId)
        guard let selected = try await User.find(body.userId, on: req.db), selected.type == .team else {
            throw Abort(.badRequest, reason: "Bitte einen bestehenden Mannschaftsbenutzer auswählen.")
        }
        if team.$user.id == body.userId {
            return try await accountResponse(userId: body.userId, db: req.db)
        }
        let result = try await accountResponse(userId: body.userId, db: req.db)
        return try await replaceTeamAccount(req: req, team: team, userId: body.userId, account: result)
    }

    private func replaceTeamAccount(req: Request, team: Team, userId: UUID, account: TeamAccountResponse) async throws -> TeamAccountResponse {
        let previousId = team.$user.id
        let entries = try await ClubMembership.teams(team.requireID(), on: req.db)
        let affected = entries.isEmpty ? [team] : entries
        var result = try TeamAccountResponse(user: account.user, teams: (account.teams + affected.map(accountTeamSummary))
            .sorted { $0.name < $1.name })
        if entries.isEmpty {
            team.$user.id = userId
            team.usrpass = nil
            try await team.save(on: req.db)
        } else {
            try await req.db.transaction { db async throws -> Void in
                let current = try await ClubMembership.teams(team.requireID(), on: db)
                guard current.count == affected.count, current.allSatisfy({ $0.$user.id == previousId }) else {
                    throw ClubMembership.conflict
                }
                for entry in current {
                    entry.$user.id = userId
                    entry.usrpass = nil
                    try await entry.save(on: db)
                }
            }
        }

        var deleted = false
        var cleanupPending = false
        if let previousId {
            do {
                if let previous = try await User.find(previousId, on: req.db), previous.type == .team {
                    let teams = try await Team.query(on: req.db).filter(\.$user.$id == previousId).count()
                    let referees = try await Referee.query(on: req.db).filter(\.$user.$id == previousId).count()
                    if teams == 0 && referees == 0 {
                        try await Token.query(on: req.db).filter(\.$user.$id == previousId).delete()
                        try await UserVerificationToken.query(on: req.db).filter(\.$userID == previousId).delete()
                        try await previous.delete(on: req.db)
                        deleted = true
                    }
                }
            } catch {
                // Assignment succeeded. Report cleanup separately so the UI does not retry the move.
                cleanupPending = true
                req.logger.error("Previous team account cleanup failed for \(previousId)")
            }
        }
        result.previousUserDeleted = deleted
        result.cleanupPending = cleanupPending
        return result
    }

    func createTeamAccount(req: Request) async throws -> TeamAccountResponse {
        let body = try req.content.decode(CreateTeamAccountRequest.self)
        let firstName = body.firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastName = body.lastName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !firstName.isEmpty, !lastName.isEmpty else {
            throw Abort(.badRequest, reason: "Bitte Vor- und Nachnamen eingeben.")
        }
        let hash = try hashTeamAccountPassword(body.password)
        await TeamAccountGate.shared.acquire()
        do {
            let team = try await accountTeam(req, expectedUserId: body.expectedUserId)
            let email = try await availableTeamAccountEmail(body.email, db: req.db)
            let user = User(id: UUID(), userID: String.randomString(length: 10), type: .team,
                            firstName: firstName, lastName: lastName, email: email, passwordHash: hash)
            let account = TeamAccountResponse(user: try TeamAccountUser(user), teams: [])
            let userId = try user.requireID()
            try await user.create(on: req.db)
            do {
                let result = try await replaceTeamAccount(req: req, team: team, userId: userId, account: account)
                await TeamAccountGate.shared.release()
                return result
            } catch {
                do {
                    if try await Team.query(on: req.db).filter(\.$user.$id == userId).count() == 0 {
                        try await user.delete(on: req.db)
                    }
                } catch {
                    req.logger.error("Could not clean up unassigned team account \(userId)")
                }
                throw error
            }
        } catch {
            await TeamAccountGate.shared.release()
            throw error
        }
    }

    func updateTeamCredentials(req: Request) async throws -> TeamAccountResponse {
        let body = try req.content.decode(UpdateTeamCredentialsRequest.self)
        guard body.email != nil || body.password != nil else {
            throw Abort(.badRequest, reason: "Bitte eine E-Mail-Adresse oder ein Passwort eingeben.")
        }
        let hash = try body.password.map(hashTeamAccountPassword)
        await TeamAccountGate.shared.acquire()
        do {
            _ = try await accountTeam(req, expectedUserId: body.expectedUserId)
            let account = try await updateTeamCredentials(req: req, body: body, hash: hash)
            await TeamAccountGate.shared.release()
            return account
        } catch {
            await TeamAccountGate.shared.release()
            throw error
        }
    }

    private func updateTeamCredentials(req: Request, body: UpdateTeamCredentialsRequest, hash: String?) async throws -> TeamAccountResponse {
        let userId = body.expectedUserId
        guard let user = try await User.find(userId, on: req.db), user.type == .team else {
            throw Abort(.badRequest, reason: "Kein Mannschaftsbenutzer zugeordnet.")
        }
        let teams = try await Team.query(on: req.db).filter(\.$user.$id == userId).sort(\.$teamName).all()
        let summaries = try teams.map(accountTeamSummary)
        let email: String
        if let requestedEmail = body.email {
            email = try await availableTeamAccountEmail(requestedEmail, excluding: userId, db: req.db)
        } else {
            email = user.email
        }
        let previous = user.email
        let emailChanged = email != user.email
        user.email = email
        if emailChanged { user.verified = false }
        if let hash { user.passwordHash = hash }
        let snapshot = try TeamAccountUser(user)
        if emailChanged {
            try await UserVerificationToken.query(on: req.db).filter(\.$userID == userId).delete()
        }
        try await user.save(on: req.db)
        let cleanupPending = await cleanUpTeamCredentials(req: req, userId: userId, clearPassword: hash != nil)
        await AccountNotice.credentials(previous: previous, current: email, passwordChanged: hash != nil, req: req)
        return TeamAccountResponse(user: snapshot, teams: summaries, cleanupPending: cleanupPending)
    }

    private func availableTeamAccountEmail(_ value: String, excluding userId: UUID? = nil, db: Database) async throws -> String {
        let email = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard email.utf8.count <= 254, !Validator<String>.email.validate(email).isFailure else {
            throw Abort(.badRequest, reason: "Bitte eine gültige E-Mail-Adresse eingeben.")
        }
        let pattern = "(?i)^" + NSRegularExpression.escapedPattern(for: email) + "$"
        let query = User.query(on: db).filter(\.$email ~~ pattern)
        if let userId { query.filter(\.$id != userId) }
        guard try await query.first() == nil else {
            throw Abort(.conflict, reason: "Diese E-Mail-Adresse wird bereits verwendet.")
        }
        return email
    }

    private func hashTeamAccountPassword(_ password: String) throws -> String {
        guard password.count >= 6, password.utf8.count <= 72, !password.utf8.contains(0) else {
            throw Abort(.badRequest, reason: "Das Passwort muss mindestens 6 Zeichen und darf höchstens 72 UTF-8-Bytes enthalten.")
        }
        return try Bcrypt.hash(password)
    }

    // The Mongo driver embeds contains filters directly into a regular expression.
    static func teamAccountSearchPattern(_ text: String) -> String {
        "(?i)" + NSRegularExpression.escapedPattern(for: text)
    }

    static func generateTeamAccountPassword() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
        var random = SystemRandomNumberGenerator()
        return String((0..<10).map { _ in alphabet.randomElement(using: &random)! })
    }

    func resetTeamAccountPassword(req: Request) async throws -> ResetTeamAccountResponse {
        let body = try req.content.decode(ResetTeamAccountRequest.self)
        return try await resetTeamUserPassword(req: req, userId: body.expectedUserId) {
            _ = try await self.accountTeam(req, expectedUserId: body.expectedUserId)
        }
    }

    func resetTeamUserPassword(req: Request) async throws -> ResetTeamAccountResponse {
        let userId = try req.parameters.require("id", as: UUID.self)
        return try await resetTeamUserPassword(req: req, userId: userId) {}
    }

    private func resetTeamUserPassword(req: Request, userId: UUID,
                                       validateAssignment: () async throws -> Void) async throws -> ResetTeamAccountResponse {
        await TeamAccountGate.shared.acquire()
        do {
            try await validateAssignment()
            guard let user = try await User.find(userId, on: req.db), user.type == .team else {
                throw Abort(.badRequest, reason: "Kein Mannschaftsbenutzer gefunden.")
            }
            let password = Self.generateTeamAccountPassword()
            let previousHash = user.passwordHash
            user.passwordHash = try Bcrypt.hash(password)
            try await user.save(on: req.db)
            do {
                _ = try await EmailController().sendTeamAccountPassword(req: req, recipient: user.email, password: password).get()
            } catch {
                // Restore access when SMTP reports failure.
                user.passwordHash = previousHash
                try await user.save(on: req.db)
                throw Abort(.badGateway, reason: "E-Mail konnte nicht versendet werden. Das bisherige Passwort bleibt gültig.")
            }
            let cleanupPending = await cleanUpTeamCredentials(req: req, userId: userId)
            await TeamAccountGate.shared.release()
            return ResetTeamAccountResponse(emailSent: true, cleanupPending: cleanupPending)
        } catch {
            await TeamAccountGate.shared.release()
            throw error
        }
    }

    private func cleanUpTeamCredentials(req: Request, userId: UUID, clearPassword: Bool = true) async -> Bool {
        var pending = false
        do {
            try await Token.query(on: req.db).filter(\.$user.$id == userId).delete()
        } catch {
            pending = true
            req.logger.error("Could not revoke sessions for team account \(userId)")
        }
        if clearPassword {
            do {
                try await Team.query(on: req.db).filter(\.$user.$id == userId)
                    .set(\.$usrpass, to: nil).update()
            } catch {
                pending = true
                req.logger.error("Could not clear legacy passwords for team account \(userId)")
            }
        }
        return pending
    }

    private func accountTeam(_ req: Request, expectedUserId: UUID?) async throws -> Team {
        let team = try await accountTeam(req)
        guard team.$user.id == expectedUserId else {
            throw Abort(.conflict, reason: "Die Zuordnung wurde geändert. Bitte neu laden.")
        }
        return team
    }

    private func accountTeamSummary(_ team: Team) throws -> TeamAccountTeam {
        TeamAccountTeam(id: try team.requireID(), name: team.teamName, sid: team.sid)
    }

    private func accountTeam(_ req: Request) async throws -> Team {
        guard let id = req.parameters.get("id", as: UUID.self) else { throw Abort(.badRequest) }
        guard let team = try await Team.find(id, on: req.db) else { throw Abort(.notFound) }
        return team
    }

    private func accountResponse(userId: UUID?, db: Database) async throws -> TeamAccountResponse {
        guard let userId, let user = try await User.find(userId, on: db) else {
            return TeamAccountResponse(user: nil, teams: [], assignedUserId: userId)
        }
        let teams = try await Team.query(on: db).filter(\.$user.$id == userId).sort(\.$teamName).all()
        return TeamAccountResponse(user: try TeamAccountUser(user), teams: try teams.map(accountTeamSummary))
    }
}
