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
        open.on(.POST, "recovery", body: .collect(maxSize: "6mb"), use: PlayerRecovery.submit)
        open.on(.POST, "recovery", "setup", body: .collect(maxSize: "2kb"), use: PlayerRecovery.requestSetup)
        open.on(.POST, "recovery", "status", body: .collect(maxSize: "1kb"), use: PlayerRecovery.progress)
        open.on(.POST, "request-activation", body: .collect(maxSize: "4kb"), use: requestActivation)
        open.on(.POST, "redeem-invitation", body: .collect(maxSize: "2kb"), use: redeemInvitationCode)
        open.on(.POST, "activate", body: .collect(maxSize: "11mb"), use: activate)
        let account = protected.grouped("player-account")
        AccountCenter.register(account, player: true)
        account.get(":id", "invite", use: invitationStatus)
        account.post(":id", "invite", use: invite)
        account.get("me", use: profile)
        account.get("dashboard", use: dashboard)
        account.get("registrations", ":id", "stats", use: registrationStats)
        account.patch("health", use: updateHealth)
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
        let invitedPlayerId: UUID?
        let reviewedRecovery: Bool?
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
    static func validateBirthYear(_ value: String) throws {
        let year = Calendar(identifier: .gregorian).component(.year, from: Date.viennaNow)
        guard value.count == 4, (1940...(year - 10)).contains(Int(value) ?? -1) else {
            throw Abort(.badRequest, reason: "Bitte das Geburtsjahr prüfen.")
        }
    }

    struct RegistrationDetails: Codable {
        let number: String
        let birthday: String
        let nationality: String
        let position: String

        func apply(to player: Player) throws {
            let country = nationality.trimmingCharacters(in: .whitespacesAndNewlines)
            try Player.validateBirthday(birthday)
            try PlayerAccounts.validateBirthYear(String(birthday.prefix(4)))
            guard (1...99).contains(Int(number) ?? -1),
                  (2...80).contains(country.count), ["Tormann", "Feldspieler"].contains(position) else {
                throw Abort(.badRequest, reason: "Bitte Rückennummer, Geburtsdatum, Nationalität und Position prüfen.")
            }
            let existing = player.birthday
            guard existing.isEmpty || existing == birthday || existing == String(birthday.prefix(4)) else {
                throw Abort(.badRequest, reason: "Das Geburtsdatum stimmt nicht mit der Anmeldung überein.")
            }
            player.birthday = birthday
            player.number = number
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
        let nationality: String

        func matches(_ player: Player) -> Bool {
            let country = nationality.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let saved = player.email, let normalized = try? PlayerAccounts.address(saved) else { return false }
            return !player.isFrozen &&
                player.sid == sid.trimmingCharacters(in: .whitespacesAndNewlines) &&
                player.name.trimmingCharacters(in: .whitespacesAndNewlines) == fullName.trimmingCharacters(in: .whitespacesAndNewlines) &&
                !country.isEmpty && country != "Andere / nicht aufgeführt" &&
                player.nationality.trimmingCharacters(in: .whitespacesAndNewlines) == country &&
                (try? PlayerAccounts.address(email)) == normalized
        }
    }

    @Sendable
    static func requestActivation(_ req: Request) async -> Response {
        let response = Response(status: .accepted, headers: ["X-OEKFB-Activation": "nationality-v1"])
        guard let input = try? req.content.decode(ActivationRequest.self) else { return response }
        let sid = input.sid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...24).contains(sid.count), sid.utf8.allSatisfy({ byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
        }), (1...200).contains(input.fullName.trimmingCharacters(in: .whitespacesAndNewlines).count),
              (1...100).contains(input.nationality.trimmingCharacters(in: .whitespacesAndNewlines).count),
              (try? address(input.email)) != nil else { return response }
        // A uniform response must not expose record matches or mail delivery timing.
        Task { await sendRequestedActivation(input, sid: sid, req: req) }
        return response
    }

    static func sendRequestedActivation(_ input: ActivationRequest, sid: String, req: Request) async {
        do {
            let players = try await Player.query(on: req.db).filter(\.$sid == sid).all()
            guard let player = players.first(where: input.matches),
                  let saved = player.email else { return }
            try await issueLink(req, player: player, email: address(saved), change: false,
                                teamID: nil, selfService: true)
        } catch let error as AbortError where error.status == .conflict || error.status == .tooManyRequests {
            // Existing account or an invitation already issued recently.
        } catch {
            req.logger.warning("Player self-service activation could not issue an invitation.")
        }
    }

    static func sendRecoverySetup(_ req: Request, player: Player, email: String) async throws {
        try await issueLink(req, player: player, email: email, change: false,
                            teamID: nil, selfService: false, recovery: true)
    }

    private static func issueLink(_ req: Request, player: Player, email: String, change: Bool,
                                  teamID: UUID?, selfService: Bool, recovery: Bool = false) async throws {
        let store = DisciplineService(db: req.db)
        guard !player.isFrozen else { throw Abort(.conflict) }
        let id = try await accountID(player, on: req.db)
        try await available(email, req: req)
        if !change { try await requireUniqueLogin(player, reviewed: recovery, on: req.db) }
        // Keep the same randomly allocated User primary key across resends and concurrent claims.
        try await store.insertOnce(links, id: id, fields: ["userId": UUID().uuidString])
        let records = try store.collection(links)
        guard let row = try await records.findOne(["_id": id.uuidString]).get(),
              let key = row["userId"] as? String, let uid = UUID(uuidString: key) else { throw Abort(.internalServerError) }
        if !change, try await User.find(uid, on: req.db) != nil {
            throw Abort(.conflict, reason: "Spielerprofil bereits aktiviert.")
        }
        let token = newInvitationToken()
        let code = change ? nil : newInvitationCode()
        var fields: Document = ["digest": digest(token), "address": email, "change": change,
                                "expires": Date().addingTimeInterval(48 * 3600), "sent": Date(),
                                "selfService": selfService]
        fields["invitedPlayerId"] = try player.requireID().uuidString
        fields["reviewedRecovery"] = recovery
        if recovery { fields["registration"] = false }
        if let code {
            fields["codeDigest"] = invitationCodeDigest(code, email: email)
            fields["codeAttempts"] = 0
        }
        if let teamID { fields["teamId"] = teamID.uuidString }
        else { fields["teamId"] = Null() }
        var filter: Document = ["_id": id.uuidString, "$or": [
            ["sent": ["$lt": Date().addingTimeInterval((selfService || recovery) ? -600 : -60)] as Document] as Document,
            ["sent": Null()] as Document
        ] as [Document]]
        if selfService || recovery {
            // Leave an outstanding invitation to a different address under staff control.
            filter["$nor"] = [[
                "digest": ["$ne": Null()] as Document,
                "expires": ["$gt": Date()] as Document,
                "address": ["$ne": email] as Document,
            ] as Document] as Document
        }
        guard try await store.set(links, where: filter, changes: [
            "$set": fields, "$unset": ["codeTokenDigest": 1, "codeTokenExpires": 1] as Document,
        ]) else {
            throw Abort(.tooManyRequests, reason: "Bitte eine Minute warten.")
        }
        do {
            try await EmailController().sendPlayerLink(req, to: email, token: token, change: change, code: code, recovery: recovery)
        } catch {
            _ = try? await store.set(links, where: ["digest": digest(token)], changes: ["$unset": ["digest": 1, "sent": 1, "codeDigest": 1] as Document])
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

    private static func linkedAccountExists(_ row: Document, on db: Database) async throws -> Bool {
        guard let key = row["userId"] as? String, let id = UUID(uuidString: key) else {
            throw Abort(.internalServerError)
        }
        return try await User.find(id, on: db) != nil
    }

    static func requireEditableEmail(_ email: String, for player: Player, on db: Database) async throws {
        if email == player.email { return }
        let id = try await accountID(player, on: db)
        let records = try DisciplineService(db: db).collection(links)
        if let row = try await records.findOne(["_id": id.uuidString]).get(),
           try await linkedAccountExists(row, on: db) {
            throw Abort(.forbidden, reason: "Bei einem aktiven Spielerprofil kann nur der Spieler seine E-Mail-Adresse ändern.")
        }
    }

    @Sendable
    static func invitationStatus(_ req: Request) async throws -> InvitationStatus {
        let player = try await invitationPlayer(req)
        let id = try await accountID(player, on: req.db)
        let links = try DisciplineService(db: req.db).collection(Self.links)
        guard let row = try await links.findOne(["_id": id.uuidString]).get() else {
            return InvitationStatus(active: false, pending: false)
        }
        if try await linkedAccountExists(row, on: req.db) {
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

    static func invitationToken(_ raw: String) throws -> String {
        let copyArtifacts = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\\"))
        let token = raw.trimmingCharacters(in: copyArtifacts)
        guard token.utf8.count == 72 else { throw invalid }
        return token
    }

    static func pending(_ req: Request, token: String) async throws -> (Link, Player, String) {
        let tokenDigest = try digest(invitationToken(token))
        let records = try DisciplineService(db: req.db).collection(links)
        guard let row = try await records.findOne(invitationFilter(digest: tokenDigest)).get() else { throw invalid }
        let link = try BSONDecoder().decode(Link.self, from: row)
        guard link.expires > Date(), let player = try await Player.find(link.invitedPlayerId ?? link._id, on: req.db),
              !player.isFrozen, try await accountID(player, on: req.db) == link._id,
              link.teamId == nil || link.teamId == player.$team.id else { throw invalid }
        if link.selfService == true {
            guard !player.isFrozen, let saved = player.email, (try? address(saved)) == link.address else { throw invalid }
        }
        return (link, player, tokenDigest)
    }

    @Sendable
    static func preview(_ req: Request) async throws -> Preview {
        let (link, player, _) = try await pending(req, token: req.content.decode(Activation.self).token)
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
        let (link, player, tokenDigest) = try await pending(req, token: input.token)
        guard !link.change else { throw invalid }
        if !link.change { try await requireUniqueLogin(player, reviewed: link.reviewedRecovery == true, on: req.db) }
        try await available(link.address, req: req)
        let user: User
        var claim: Document = ["$unset": [
            "digest": 1, "codeDigest": 1, "codeAttempts": 1, "codeTokenDigest": 1, "codeTokenExpires": 1,
        ] as Document]
        var previous: String?
        if link.change {
            guard let existing = try await User.find(link.userId, on: req.db), existing.type == .player else { throw invalid }
            user = existing
            previous = user.email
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
        var filter = invitationFilter(digest: tokenDigest)
        filter["_id"] = link._id.uuidString
        guard try await store.set(links, where: filter, changes: claim) else { throw invalid }
        if link.change { try await user.update(on: req.db) }
        else { try await user.create(on: req.db) }
        player.email = user.email
        try await ClubMembership.savePlayer(player, on: req.db)
        if let previous { await AccountNotice.credentials(previous: previous, current: user.email, req: req) }
        return .noContent
    }

    static func owner(_ req: Request) async throws -> (User, Player) {
        let user = try req.auth.require(User.self)
        let uid = try user.requireID()
        guard user.type == .player, let row = try await DisciplineService(db: req.db).collection(links)
            .findOne(["userId": uid.uuidString]).get(), let key = row["_id"] as? String,
            let id = UUID(uuidString: key), let player = try await Player.find(id, on: req.db) else { throw Abort(.forbidden) }
        if let target = player.frozenHistoryTargetID {
            guard let active = try await registrations(player, on: req.db).first(where: { $0.id == target && !$0.isFrozen })
            else { throw Abort(.forbidden) }
            return (user, active)
        }
        return (user, player)
    }

    @Sendable
    static func update(_ req: Request) async throws -> HTTPStatus {
        let (user, _) = try await owner(req)
        let input = try req.content.decode(Contact.self)
        let email = try address(input.email)
        user.tel = try phone(input.phone)
        guard email == user.email else { throw Abort(.forbidden, reason: "Bestätigungscode erforderlich.") }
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
        var caseId: UUID? = nil
        var incidentType: IncidentType? = nil
        var incidentMinute: Int? = nil
        var incidentMatch: DecisionFixture? = nil
        var blockedFixtures: [DecisionFixture]? = nil
        var replyBy: Date? = nil
        var replyReceivedAt: Date? = nil
    }
    struct DecisionFixture: Content {
        let id: UUID
        let home: String
        let away: String
        let homeLogo: String?
        let awayLogo: String?
        let date: Date?
        let gameday: Int

        init(_ match: Match) throws {
            id = try match.requireID()
            home = match.homeTeam.teamName
            away = match.awayTeam.teamName
            homeLogo = match.homeTeam.logo
            awayLogo = match.awayTeam.logo
            date = match.details.date
            gameday = match.details.gameday
        }
    }
    struct Notice: Content { let title: String; let body: String; let sentAt: Date }
    struct Suspension: Content {
        let status: PublicSuspension.Status
        let startsAt: Date?
        let endsAt: Date?
        let remaining: Int?
        var fixtures: [DecisionFixture]? = nil
        var projected: Bool? = nil
    }
    struct Account: Content {
        let suspensions: [Suspension]
        let name: String
        let image: String?
        let email: String
        let phone: String
        let eligibility: PlayerEligibility
        let blockedUntil: Date?
        let decisions: [Decision]
        let inbox: [Notice]
    }
    static func decisions(_ review: DisciplinaryReview, for id: UUID) -> [Decision] {
        review.subjects.compactMap { subject in
            guard subject.playerId == id, subject.closedOnDepartureAt == nil, let provisional = subject.provisional else { return nil }
            let decision = subject.final ?? provisional
            return Decision(issuedAt: decision.issuedAt, final: subject.final != nil || subject.closedOnReplyExpiryAt != nil,
                            verdict: decision.verdict, incidentType: review.incidentType, incidentMinute: review.minute,
                            replyBy: subject.replyBy, replyReceivedAt: subject.reply?.receivedAt)
        }
    }

    @Sendable
    static func profile(_ req: Request) async throws -> Account {
        struct Entry: Decodable {
            let id: UUID
            let matchID: UUID
            let review: DisciplinaryReview
            enum CodingKeys: String, CodingKey { case id = "_id"; case matchID, review }
        }
        let (user, player) = try await owner(req)
        let id = try player.requireID()
        let store = DisciplineService(db: req.db)
        let entries = try await store.collection(Strafsenat.schema)
            .find(["review.subjects.playerId": id.uuidString], as: Entry.self).sort(["created": -1]).allResults().get()
        var cases = entries.flatMap { entry in
            decisions(entry.review, for: id).map { decision in
                var decision = decision
                decision.caseId = entry.id
                return (decision, entry.matchID)
            }
        }
        let history = DisciplinarySuspensions(db: req.db)
        let records = try await history.rosterHistoryRecords(playerIDs: [id])
        let matchIDs = Set(cases.flatMap { ($0.0.verdict.matchIds ?? []) + [$0.1] } + records.flatMap { $0.matchIds ?? [] })
        var fixtures: [UUID: DecisionFixture] = [:]
        if !matchIDs.isEmpty {
            let matches = try await Match.query(on: req.db).filter(\.$id ~~ Array(matchIDs))
                .with(\.$homeTeam).with(\.$awayTeam).all()
            fixtures = Dictionary(uniqueKeysWithValues: try matches.map { match in
                let fixture = try DecisionFixture(match)
                return (fixture.id, fixture)
            })
            for index in cases.indices {
                cases[index].0.incidentMatch = fixtures[cases[index].1]
                cases[index].0.blockedFixtures = cases[index].0.verdict.matchIds?.compactMap { fixtures[$0] }
            }
        }
        let inbox = try await store.collection("player_inbox").find(["playerId": id.uuidString], as: Notice.self)
            .sort(["sentAt": -1]).limit(100).allResults().get()
        let now = Date()
        var suspensions: [Suspension] = []
        for record in records.sorted(by: { ($0.startsAt ?? .distantPast) > ($1.startsAt ?? .distantPast) }) {
            let remaining = try await history.remaining(for: record, at: now)
            let status = DisciplineRoutes.suspensionHistoryStatus(record, remaining: remaining,
                eligibility: player.eligibility, now: now, legacyNow: .viennaNow)
            var affected = record.matchIds?.compactMap { fixtures[$0] }
            var projected = false
            if affected == nil, status != .past, let teamID = player.$team.id, record.teamId == nil || record.teamId == teamID,
               let startsAt = record.startsAt, remaining != nil || record.endsAt != nil {
                let matches = Match.query(on: req.db).filter(\.$status == .pending)
                    .filter(Match.FieldKeys.date, .greaterThanOrEqual, max(now, startsAt))
                    .group(.or) { $0.filter(\.$homeTeam.$id == teamID).filter(\.$awayTeam.$id == teamID) }
                    .with(\.$homeTeam).with(\.$awayTeam)
                    .sort(Match.FieldKeys.date, .ascending)
                if let leagueID = record.leagueId {
                    let seasons = try await Season.query(on: req.db).filter(\.$league.$id == leagueID).all(\.$id)
                    matches.filter(\.$season.$id ~~ seasons)
                }
                if let endsAt = record.endsAt { matches.filter(Match.FieldKeys.date, .lessThan, endsAt) }
                let preview = remaining.map { matches.range(0..<max(0, $0)) } ?? matches
                affected = try await preview.all().map(DecisionFixture.init)
                projected = affected?.isEmpty == false
            }
            suspensions.append(.init(status: status, startsAt: record.startsAt,
                                     endsAt: ClientController.publicSuspensionEnd(record), remaining: remaining,
                                     fixtures: affected, projected: projected))
        }
        return Account(suspensions: suspensions, name: player.name, image: player.image, email: user.email, phone: user.tel ?? "", eligibility: player.eligibility,
                       blockedUntil: player.effectiveBlockdate, decisions: cases.map { $0.0 }, inbox: inbox)
    }
}
