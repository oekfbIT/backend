import Crypto
import Fluent
import MongoKitten
import Vapor

// Legacy application routes include team and referee tools.
struct ExcludePlayerAccounts: AsyncMiddleware {
    func respond(to req: Request, chainingTo next: AsyncResponder) async throws -> Response {
        guard try req.auth.require(User.self).type != .player else { throw Abort(.forbidden) }
        return try await next.respond(to: req)
    }
}

enum PlayerAccounts {
    static func register(_ app: Application, protected: RoutesBuilder) {
        let open = app.grouped("player-account").grouped(ProtectedResponseMiddleware())
        open.post("preview", use: preview)
        open.on(.POST, "request-activation", body: .collect(maxSize: "4kb"), use: requestActivation)
        open.on(.POST, "activate", body: .collect(maxSize: "11mb"), use: activate)
        let account = protected.grouped("player-account")
        account.get(":id", "invite", use: invitationStatus)
        account.post(":id", "invite", use: invite)
        account.get("me", use: profile)
        account.get("dashboard", use: dashboard)
        account.get("disciplinary-payment", use: disciplinaryPayment)
        account.post("disciplinary-payment", use: startDisciplinaryPayment)
        account.put("lineup", ":id", use: setNumber)
        account.delete("lineup", ":id", use: withdraw)
        account.patch("me", use: update)
        account.post("leave-team", use: leaveTeam)
        account.post("transfers", ":id", "respond", use: respondToTransfer)
        account.post("logout", use: logout)
    }

    static let links = "player_accounts"
    struct Link: Decodable {
        let _id: UUID
        let userId: UUID
        let address: String
        let expires: Date
        let change: Bool
        let teamId: UUID?
        let registration: Bool?
        let selfService: Bool?
    }
    struct Contact: Content { let email: String; let phone: String? }
    struct Activation: Content {
        let token: String
        let first: String?
        let last: String?
        let phone: String?
        let password: String?
        let accepted: Bool?
        let revision: String?
        var details: RegistrationDetails? = nil
    }
    struct RegistrationDetails: Codable {
        let number: String
        let birthday: String
        let nationality: String
        let position: String

        func apply(to player: Player) throws {
            let country = nationality.trimmingCharacters(in: .whitespacesAndNewlines)
            let year = Calendar(identifier: .gregorian).component(.year, from: Date.viennaNow)
            guard (1...99).contains(Int(number) ?? -1), birthday.count == 4,
                  (1940...(year - 10)).contains(Int(birthday) ?? -1),
                  (2...80).contains(country.count), ["Tormann", "Feldspieler"].contains(position) else {
                throw Abort(.badRequest, reason: "Bitte Rückennummer, Geburtsjahr, Nationalität und Position prüfen.")
            }
            player.number = number
            player.birthday = birthday
            player.nationality = country
            player.position = position
        }
    }
    struct RegistrationUpload: Content {
        let payload: String
        let identification: File
    }
    struct Preview: Content { let name: String; let email: String; let change: Bool; let legal: SignupTerms?; let registration: Bool }

    struct SignupTerms: Content {
        struct Section: Content {
            let title: String
            let content: String
        }
        let revision: String
        let documents: [String: [Section]]

        static func current(on db: Database) async throws -> SignupTerms {
            var documents: [String: [Section]] = [:]
            for type in [LegalDocumentType.privacy, .ligaordnung, .regeln] {
                let response = try await LegalDocumentSupport.response(for: type, on: db)
                guard response.sections.contains(where: { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    throw Abort(.serviceUnavailable, reason: "Die Dokumente sind derzeit nicht verfügbar. Bitte später erneut versuchen.")
                }
                documents[type.rawValue] = response.sections.map { Section(title: $0.title, content: $0.content) }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(documents)
            return SignupTerms(revision: PlayerAccounts.digest(String(decoding: data, as: UTF8.self)), documents: documents)
        }
    }
    static var invalid: Abort { Abort(.gone, reason: "Link ungültig oder abgelaufen. Bitte einen neuen Link anfordern.") }

    static func address(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value.count <= 254, !Validator<String>.email.validate(value).isFailure,
              !value.contains(where: { $0.isWhitespace || $0 == ":" }) else {
            throw Abort(.badRequest, reason: "Bitte eine gültige E-Mail-Adresse eingeben.")
        }
        return value
    }

    static func phone(_ raw: String?) throws -> String {
        let value = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: #"^\+?[0-9 ()/-]{6,30}$"#, options: .regularExpression) != nil,
              (6...15).contains(value.filter(\.isNumber).count) else {
            throw Abort(.badRequest, reason: "Bitte eine gültige Telefonnummer eingeben.")
        }
        return value
    }

    static func available(_ email: String, req: Request) async throws {
        guard try await User.query(on: req.db).filter(\.$email == email).first() == nil else {
            throw Abort(.conflict, reason: "Diese E-Mail-Adresse ist bereits vergeben.")
        }
    }

    static func digest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func send(_ req: Request, player: Player, email: String, change: Bool) async throws {
        let user = try req.auth.require(User.self)
        try await issueLink(req, player: player, email: email, change: change,
                            teamID: user.type == .team ? player.$team.id : nil, selfService: false)
    }

    struct ActivationRequest: Content {
        let sid: String
        let email: String
        let fullName: String
        let birthYear: Int?

        func matches(_ player: Player, now: Date = Date()) -> Bool {
            guard !player.isFrozen,
                  player.sid == sid.trimmingCharacters(in: .whitespacesAndNewlines),
                  player.name.trimmingCharacters(in: .whitespacesAndNewlines) == fullName.trimmingCharacters(in: .whitespacesAndNewlines),
                  let saved = player.email, let normalized = try? PlayerAccounts.address(saved),
                  (try? PlayerAccounts.address(email)) == normalized else { return false }
            guard let birthYear else { return true }
            let currentYear = Calendar(identifier: .gregorian).component(.year, from: now)
            guard (1900...currentYear).contains(birthYear) else { return false }
            let yearParts = player.birthday.prefix(while: { $0 != "T" })
                .split(whereSeparator: { !$0.isNumber }).filter { $0.count == 4 }
            return yearParts.count == 1 && Int(String(yearParts[0])) == birthYear
        }
    }

    @Sendable
    static func requestActivation(_ req: Request) async -> HTTPStatus {
        guard let input = try? req.content.decode(ActivationRequest.self) else { return .accepted }
        let sid = input.sid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...24).contains(sid.count), sid.utf8.allSatisfy({ byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
        }), (1...200).contains(input.fullName.trimmingCharacters(in: .whitespacesAndNewlines).count),
              (try? address(input.email)) != nil else { return .accepted }
        // A uniform response must not expose record matches or mail delivery timing.
        Task { await sendRequestedActivation(input, sid: sid, req: req) }
        return .accepted
    }

    static func sendRequestedActivation(_ input: ActivationRequest, sid: String, req: Request) async {
        do {
            let players = try await Player.query(on: req.db).filter(\.$sid == sid).limit(2).all()
            guard players.count == 1, let player = players.first, input.matches(player),
                  let saved = player.email else { return }
            try await issueLink(req, player: player, email: address(saved), change: false,
                                teamID: nil, selfService: true)
        } catch let error as AbortError where error.status == .conflict || error.status == .tooManyRequests {
            // Existing account or an invitation already issued recently.
        } catch {
            req.logger.warning("Player self-service activation could not issue an invitation.")
        }
    }

    private static func issueLink(_ req: Request, player: Player, email: String, change: Bool,
                                  teamID: UUID?, selfService: Bool) async throws {
        let store = DisciplineService(db: req.db)
        let id = try player.requireID()
        try await available(email, req: req)
        // Keep the same randomly allocated User primary key across resends and concurrent claims.
        try await store.insertOnce(links, id: id, fields: ["userId": UUID().uuidString])
        let records = try store.collection(links)
        guard let row = try await records.findOne(["_id": id.uuidString]).get(),
              let key = row["userId"] as? String, let uid = UUID(uuidString: key) else { throw Abort(.internalServerError) }
        if !change, try await User.find(uid, on: req.db) != nil {
            throw Abort(.conflict, reason: "Spielerprofil bereits aktiviert.")
        }
        let token = UUID().uuidString + UUID().uuidString
        var fields: Document = ["digest": digest(token), "address": email, "change": change,
                                "expires": Date().addingTimeInterval(48 * 3600), "sent": Date(),
                                "selfService": selfService]
        if let teamID { fields["teamId"] = teamID.uuidString }
        else { fields["teamId"] = Null() }
        var filter: Document = ["_id": id.uuidString, "$or": [
            ["sent": ["$lt": Date().addingTimeInterval(selfService ? -600 : -60)] as Document] as Document,
            ["sent": Null()] as Document
        ] as [Document]]
        if selfService {
            // Leave an outstanding invitation to a different address under staff control.
            filter["$nor"] = [[
                "digest": ["$ne": Null()] as Document,
                "expires": ["$gt": Date()] as Document,
                "address": ["$ne": email] as Document,
            ] as Document] as Document
        }
        guard try await store.set(links, where: filter, changes: ["$set": fields]) else {
            throw Abort(.tooManyRequests, reason: "Bitte eine Minute warten.")
        }
        do {
            try await EmailController().sendPlayerLink(req, to: email, token: token, change: change)
        } catch {
            _ = try? await store.set(links, where: ["digest": digest(token)], changes: ["$unset": ["digest": 1, "sent": 1] as Document])
            throw error
        }
    }

    private static func invitationPlayer(_ req: Request) async throws -> Player {
        let user = try req.auth.require(User.self)
        let id = try req.parameters.require("id", as: UUID.self)
        let player: Player
        if user.hasPermission(.playersUpdate) {
            guard let found = try await Player.find(id, on: req.db) else { throw Abort(.notFound) }
            player = found
        } else {
            guard user.type == .team else { throw Abort(.forbidden) }
            player = try await ApplicationAccess.requirePlayer(id, req: req)
        }
        return player
    }

    struct InvitationStatus: Content {
        let active: Bool
        let pending: Bool
    }

    @Sendable
    static func invitationStatus(_ req: Request) async throws -> InvitationStatus {
        let player = try await invitationPlayer(req)
        let id = try player.requireID()
        let links = try DisciplineService(db: req.db).collection(Self.links)
        guard let row = try await links.findOne(["_id": id.uuidString]).get() else {
            return InvitationStatus(active: false, pending: false)
        }
        guard let key = row["userId"] as? String, let uid = UUID(uuidString: key) else {
            throw Abort(.internalServerError)
        }
        if try await User.find(uid, on: req.db) != nil {
            return InvitationStatus(active: true, pending: false)
        }
        guard row["digest"] != nil else { return InvitationStatus(active: false, pending: false) }
        let link = try BSONDecoder().decode(Link.self, from: row)
        let valid = !link.change && link.expires > Date() && (link.teamId == nil || link.teamId == player.$team.id)
        return InvitationStatus(active: false, pending: valid)
    }

    @Sendable
    static func invite(_ req: Request) async throws -> HTTPStatus {
        let player = try await invitationPlayer(req)
        let email = try address(req.content.decode(Contact.self).email)
        try await send(req, player: player, email: email, change: false)
        return .noContent
    }

    static func pending(_ req: Request, token: String) async throws -> (Link, Player) {
        guard token.count == 72 else { throw invalid }
        let records = try DisciplineService(db: req.db).collection(links)
        guard let row = try await records.findOne(["digest": digest(token)]).get() else { throw invalid }
        let link = try BSONDecoder().decode(Link.self, from: row)
        guard link.expires > Date(), let player = try await Player.find(link._id, on: req.db),
              link.teamId == nil || link.teamId == player.$team.id else { throw invalid }
        if link.selfService == true {
            guard !player.isFrozen, let saved = player.email, (try? address(saved)) == link.address else { throw invalid }
        }
        return (link, player)
    }

    @Sendable
    static func preview(_ req: Request) async throws -> Preview {
        let (link, player) = try await pending(req, token: req.content.decode(Activation.self).token)
        let legal = link.change ? nil : try await SignupTerms.current(on: req.db)
        return Preview(name: player.name, email: link.address, change: link.change, legal: legal, registration: !link.change && link.registration == true)
    }

    @Sendable
    static func activate(_ req: Request) async throws -> HTTPStatus {
        let input: Activation
        let document: File?
        if req.headers.contentType?.type == "multipart" {
            let upload = try req.content.decode(RegistrationUpload.self)
            guard let decoded = try? JSONDecoder().decode(Activation.self, from: Data(upload.payload.utf8)) else {
                throw Abort(.badRequest)
            }
            input = decoded
            document = upload.identification
        } else {
            input = try req.content.decode(Activation.self)
            document = nil
        }
        let (link, player) = try await pending(req, token: input.token)
        try await available(link.address, req: req)
        let user: User
        var claim: Document = ["$unset": ["digest": 1] as Document]
        if link.change {
            guard let existing = try await User.find(link.userId, on: req.db), existing.type == .player else { throw invalid }
            user = existing
            user.email = link.address
            user.verified = true
        } else {
            guard input.accepted == true else {
                throw Abort(.badRequest, reason: "Bitte Datenschutz, Ligaordnung und Spielregeln bestätigen.")
            }
            let terms = try await SignupTerms.current(on: req.db)
            guard input.revision == terms.revision else {
                throw Abort(.conflict, reason: "Die Dokumente wurden aktualisiert. Bitte die Seite neu laden und erneut prüfen.")
            }
            // Archive each distinct set once, even when many players accept the same text.
            let archive = try DisciplineService(db: req.db).collection("player_signup_terms")
            let snapshot = try BSONEncoder().encode(terms)
            try MongoCommentaryStore.check(try await archive.upsert(["$setOnInsert": snapshot], where: ["_id": terms.revision]).get())
            claim["$set"] = ["legalRevision": terms.revision, "legalAcceptedAt": Date()] as Document
            let first = input.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let last = input.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard (1...80).contains(first.count), (1...80).contains(last.count),
                  let password = input.password, password.count >= 10, password.utf8.count <= 72 else {
                throw Abort(.badRequest, reason: "Vorname, Nachname und Passwort (mindestens 10 Zeichen, maximal 72 Bytes) erforderlich.")
            }
            user = User(id: link.userId, userID: String.randomString(length: 10), type: .player,
                        firstName: first, lastName: last, verified: true, email: link.address,
                        tel: try phone(input.phone), passwordHash: try await req.password.async.hash(password))
            if link.registration == true {
                guard let details = input.details, let document else {
                    throw Abort(.badRequest, reason: "Spielerdaten und Ausweis sind erforderlich.")
                }
                try details.apply(to: player)
                try UploadValidation.validate(document, allowed: [.jpeg, .png, .pdf])
                player.identification = try await upload(document,
                    path: "players/\(link._id.uuidString)/identification-\(UUID().uuidString)", req: req)
                player.name = first + " " + last
                player.nameLower = player.name.lowercased()
            }
        }
        let store = DisciplineService(db: req.db)
        guard try await store.set(links, where: ["_id": link._id.uuidString, "digest": digest(input.token),
            "expires": ["$gt": Date()] as Document], changes: claim) else { throw invalid }
        if link.change { try await user.update(on: req.db) }
        else { try await user.create(on: req.db) }
        player.email = user.email
        try await player.update(on: req.db)
        return .noContent
    }

    static func owner(_ req: Request) async throws -> (User, Player) {
        let user = try req.auth.require(User.self)
        let uid = try user.requireID()
        guard user.type == .player, let row = try await DisciplineService(db: req.db).collection(links)
            .findOne(["userId": uid.uuidString]).get(), let key = row["_id"] as? String,
            let id = UUID(uuidString: key), let player = try await Player.find(id, on: req.db) else { throw Abort(.forbidden) }
        return (user, player)
    }

    @Sendable
    static func update(_ req: Request) async throws -> HTTPStatus {
        let (user, player) = try await owner(req)
        let input = try req.content.decode(Contact.self)
        let email = try address(input.email)
        user.tel = try phone(input.phone)
        if email != user.email { try await send(req, player: player, email: email, change: true) }
        try await user.update(on: req.db)
        return .noContent
    }

    @Sendable
    static func logout(_ req: Request) async throws -> HTTPStatus {
        guard try req.auth.require(User.self).type == .player, let bearer = req.headers.bearerAuthorization else { throw Abort(.forbidden) }
        try await Token.query(on: req.db).filter(\.$value == bearer.token).delete()
        return .noContent
    }
}

extension PlayerAccounts {
    struct Decision: Content {
        let issuedAt: Date
        let final: Bool
        let verdict: DisciplinaryVerdict
    }
    struct Notice: Content { let title: String; let body: String; let sentAt: Date }
    struct Suspension: Content {
        let status: PublicSuspension.Status
        let startsAt: Date?
        let endsAt: Date?
        let remaining: Int?
    }
    struct Account: Content {
        let suspensions: [Suspension]
        let name: String
        let email: String
        let phone: String
        let eligibility: PlayerEligibility
        let blockedUntil: Date?
        let decisions: [Decision]
        let inbox: [Notice]
    }
    static func decisions(_ review: DisciplinaryReview, for id: UUID) -> [Decision] {
        review.subjects.compactMap { subject in
            guard subject.playerId == id, let provisional = subject.provisional else { return nil }
            let decision = subject.final ?? provisional
            return Decision(issuedAt: decision.issuedAt, final: subject.final != nil || subject.closedOnReplyExpiryAt != nil,
                            verdict: decision.verdict)
        }
    }

    @Sendable
    static func profile(_ req: Request) async throws -> Account {
        struct Entry: Decodable { let review: DisciplinaryReview }
        let (user, player) = try await owner(req)
        let id = try player.requireID()
        let store = DisciplineService(db: req.db)
        let entries = try await store.collection(Strafsenat.schema)
            .find(["review.subjects.playerId": id.uuidString], as: Entry.self).sort(["created": -1]).allResults().get()
        let inbox = try await store.collection("player_inbox").find(["playerId": id.uuidString], as: Notice.self)
            .sort(["sentAt": -1]).limit(100).allResults().get()
        let history = DisciplinarySuspensions(db: req.db)
        let records = try await history.rosterHistoryRecords(playerIDs: [id])
        var suspensions: [Suspension] = []
        for record in records.sorted(by: { ($0.startsAt ?? .distantPast) > ($1.startsAt ?? .distantPast) }) {
            let remaining = try await history.remaining(for: record)
            let status = DisciplineRoutes.suspensionHistoryStatus(record, remaining: remaining,
                eligibility: player.eligibility, now: Date(), legacyNow: .viennaNow)
            suspensions.append(.init(status: status, startsAt: record.startsAt,
                                     endsAt: ClientController.publicSuspensionEnd(record), remaining: remaining))
        }
        return Account(suspensions: suspensions, name: player.name, email: user.email, phone: user.tel ?? "", eligibility: player.eligibility,
                       blockedUntil: player.effectiveBlockdate, decisions: entries.flatMap { decisions($0.review, for: id) }, inbox: inbox)
    }
}
