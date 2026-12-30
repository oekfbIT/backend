import Vapor
import Fluent
import MongoKitten

enum AccountOTP {
    struct Change: Content {
        let currentPassword: String
        let email: String?
        let newPassword: String?
        let code: String?
    }
    struct Mailer: StorageKey {
        typealias Value = @Sendable (String, String) throws -> Void
    }
    static let table = "account_change_codes"

    static func handle(_ req: Request, player: Bool, confirm: Bool) async throws -> HTTPStatus {
        let user = try AccountCenter.owner(req, player)
        let id = try user.requireID()
        let input = try req.content.decode(Change.self)
        guard try await req.password.async.verify(input.currentPassword, created: user.passwordHash)
        else { throw Abort(.forbidden, reason: "Das aktuelle Passwort ist falsch.") }
        let previous = user.email
        let recipient: String
        let action: String
        let target: String
        if let password = input.newPassword, input.email == nil {
            guard password.count >= (player ? 10 : 8), password.utf8.count <= 72,
                  password != input.currentPassword else {
                throw Abort(.badRequest, reason: "Bitte wähle ein anderes, gültiges Passwort.")
            }
            recipient = previous
            target = password
            action = "Passwort ändern"
        } else if let email = input.email, input.newPassword == nil {
            recipient = try PlayerAccounts.address(email)
            guard recipient != previous.lowercased() else { throw Abort(.badRequest) }
            try await PlayerAccounts.available(recipient, req: req)
            target = recipient
            action = "E-Mail-Adresse ändern"
        } else { throw Abort(.badRequest) }
        let person = player ? try await PlayerAccounts.owner(req).1 : nil
        let store = DisciplineService(db: req.db)
        let now = Date()
        // Bind the OTP to the original credentials and exact change without persisting the new secret.
        func proof(_ code: String) -> String {
            PlayerAccounts.digest([id.uuidString, previous, user.passwordHash, action, target, code].joined(separator: "\u{0}"))
        }
        if !confirm {
            let code = String(format: "%06d", Int.random(in: 0...999999))
            let hash = try await req.password.async.hash(proof(code))
            try await store.insertOnce(table, id: id, fields: ["sent": Date(timeIntervalSince1970: 0)])
            let filter: Document = ["_id": id.uuidString, "sent": ["$lte": now.addingTimeInterval(-60)] as Document]
            let fields: Document = ["sent": now, "expires": now.addingTimeInterval(600), "hash": hash, "tries": 0]
            guard try await store.set(table, where: filter, changes: ["$set": fields]) else {
                throw Abort(.tooManyRequests, reason: "Bitte warte 60 Sekunden, bevor du einen neuen Code anforderst.")
            }
            do {
                if let send = req.application.storage[Mailer.self] { try send(recipient, code) }
                else {
                    try await EmailController().sendNotice(req, to: recipient, subject: action,
                        body: "Dein Bestätigungscode lautet \(code). Er gilt 10 Minuten. Gib ihn nicht weiter.")
                }
            } catch {
                _ = try? await store.set(table, where: ["_id": id.uuidString, "hash": hash],
                    changes: ["$unset": ["hash": 1] as Document])
                throw Abort(.badGateway, reason: "Code konnte nicht gesendet werden.")
            }
            return .noContent
        }
        let invalid = Abort(.badRequest, reason: "Code ungültig oder abgelaufen. Nach fünf Versuchen ist ein neuer Code nötig.")
        guard let code = input.code, code.count == 6 else { throw invalid }
        var filter: Document = ["_id": id.uuidString, "expires": ["$gt": now] as Document,
                                "tries": ["$lt": 5] as Document]
        let reply = try await store.collection(table).findOneAndUpdate(where: filter,
            to: ["$inc": ["tries": 1] as Document]).execute().get()
        guard let hash = reply.value?["hash"] as? String,
              try await req.password.async.verify(proof(code), created: hash) else { throw invalid }
        filter["hash"] = hash
        filter["tries"] = nil
        filter["expires"] = ["$gt": Date()] as Document
        guard try await store.set(table, where: filter, changes: ["$unset": ["hash": 1] as Document])
        else { throw invalid }
        if let password = input.newPassword {
            user.passwordHash = try await req.password.async.hash(password)
        } else {
            user.email = recipient
            user.verified = true
        }
        try await user.update(on: req.db)
        if input.email != nil {
            if let person {
                person.email = recipient
                try await ClubMembership.savePlayer(person, on: req.db)
            } else {
                try await Team.query(on: req.db).filter(\.$user.$id == id).set(\.$usremail, to: recipient).update()
            }
        }
        await AccountNotice.credentials(previous: previous, current: recipient, passwordChanged: input.newPassword != nil, req: req)
        return .noContent
    }
}
