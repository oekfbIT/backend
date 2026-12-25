import Fluent
import MongoKitten
import Vapor

enum PlayerPool {
    static let registrations = "player_pool_registrations"
    static let documents = "player_pool_documents"

    struct Registration: Codable {
        let _id: String
        let first: String
        let last: String
        let nationality: String
        let birthday: String
        let email: String
        let phone: String
        let created: Date
        let status: String
        var privacyAcceptedAt: Date?
        var verificationSentAt: Date?
        var verifiedAt: Date?
        var checkout: Checkout?
        var paidAt: Date?
        var paymentIntent: String?
        var submittedAt: Date?
        var candidates: [Candidate]?
        var decisionReason: String?
        var decisionEmailSentAt: Date?
    }

    struct Candidate: Content, Equatable {
        let id: UUID
        let name: String
        let birthday: String
        let nationality: String
        let eligibility: PlayerEligibility
        let blockedUntil: Date?
        let matches: [String]
    }

    struct Status: Content {
        let status: String
        let verified: Bool
        let verificationSentAt: Date?
        let first: String
        let email: String
        let amountMinor: Int
        let paidAt: Date?
        let checkoutUrl: String?
        let decisionReason: String?
        let poolOnly: Bool
    }

    static func register(_ app: Application, _ protected: RoutesBuilder) {
        app.grouped("player-account", "pool").grouped(ProtectedResponseMiddleware())
            .on(.POST, body: .collect(maxSize: "8kb"), use: create)
        let account = protected.grouped("player-account", "pool")
        account.get(use: status)
        account.post("send-code", use: sendCode)
        account.on(.POST, "verify", body: .collect(maxSize: "1kb"), use: verify)
        account.post("checkout", use: startCheckout)
        account.on(.POST, "portrait-preview", body: .collect(maxSize: "5mb"), use: previewPortrait)
        account.on(.POST, "submit", body: .collect(maxSize: "9mb"), use: submit)

        let admin = protected.grouped(AdminOnlyMiddleware()).grouped("admin", "player-pool")
        let read = admin.grouped(PermissionMiddleware(.playersRead))
        read.get(use: queue)
        read.get(":id", "document", ":kind", use: document)
        admin.grouped(PermissionMiddleware(.playersUpdate))
            .on(.POST, ":id", "decision", body: .collect(maxSize: "16kb"), use: decide)
    }

    struct Input: Content {
        let first: String
        let last: String
        let nationality: String
        let birthday: String
        let email: String
        let phone: String
        let password: String
        var privacyAccepted: Bool?
    }

    static func store(_ db: Database) throws -> MongoCollection {
        try DisciplineService(db: db).collection(registrations)
    }

    @Sendable static func previewPortrait(_ req: Request) async throws -> Response {
        let row = try await owner(req)
        guard row.paidAt != nil, row.status == "draft" else { throw Abort(.forbidden) }
        let input = try req.content.decode(SavePlayerPortraitRequest.self)
        guard let file = input.playerImage else { throw Abort(.badRequest) }
        try UploadValidation.validate(file, allowed: [.jpeg, .png], maximumBytes: 4 * 1024 * 1024)
        return try await PlayerImageService.preview(input, req: req)
    }

    static func lookup(_ id: String, on db: Database) async throws -> Registration {
        guard let row = try await store(db).findOne(["_id": id], as: Registration.self).get() else {
            throw Abort(.notFound, reason: "Kein Antrag im Spielerpool.")
        }
        return row
    }

    static func owner(_ req: Request) async throws -> Registration {
        let user = try req.auth.require(User.self)
        guard user.type == .player else { throw Abort(.forbidden) }
        return try await lookup(user.requireID().uuidString, on: req.db)
    }

    static func trimmed(_ value: String, max: Int) throws -> String {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= max, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Abort(.badRequest, reason: "Bitte die eingegebenen Daten prüfen.")
        }
        return value
    }

    private static let countryCodes = Set(Locale.isoRegionCodes).union(["XK"])

    private static let countryNameCodes: [String: String] = {
        let locales = [Locale(identifier: "de_AT"), Locale(identifier: "en")]
        var names: [String: String] = [:]
        for code in countryCodes.sorted() {
            for locale in locales {
                if let name = locale.localizedString(forRegionCode: code) {
                    names[countryNameKey(name)] = code
                }
            }
        }
        names["kosovo"] = "XK"
        names["grossbritannien"] = "GB"
        names["tschechische republik"] = "CZ"
        return names
    }()

    private static func countryNameKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "de_AT"))
    }

    static func nationalityCode(_ value: String) -> String? {
        let code = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if countryCodes.contains(code) { return code }
        return countryNameCodes[countryNameKey(value)]
    }

    static func sameNationality(_ first: String, _ second: String) -> Bool {
        if let code = nationalityCode(first) { return code == nationalityCode(second) }
        return first.caseInsensitiveCompare(second) == .orderedSame
    }

    @Sendable static func create(_ req: Request) async throws -> HTTPStatus {
        let input = try req.content.decode(Input.self)
        guard input.privacyAccepted == true else {
            throw Abort(.badRequest, reason: "Bitte die Datenschutzerklärung akzeptieren.")
        }
        let first = try trimmed(input.first, max: 80), last = try trimmed(input.last, max: 80)
        let country = try trimmed(input.nationality, max: 80)
        guard let nationality = nationalityCode(country) else {
            throw Abort(.badRequest, reason: "Bitte eine gültige Nationalität auswählen.")
        }
        let email = try PlayerAccounts.address(input.email), phone = try PlayerAccounts.phone(input.phone)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyy-MM-dd"
        guard let date = format.date(from: input.birthday), format.string(from: date) == input.birthday,
              date >= Date(timeIntervalSince1970: -946771200), date < Date(),
              input.password.count >= 10, input.password.utf8.count <= 72 else {
            throw Abort(.badRequest, reason: "Geburtsdatum oder Passwort prüfen. Das Passwort benötigt mindestens 10 Zeichen.")
        }
        let user: User
        if let existing = try await User.query(on: req.db).filter(\.$email == email).first() {
            guard existing.type == .player, existing.poolApplicant == true,
                  try await req.password.async.verify(input.password, created: existing.passwordHash) else {
                throw Abort(.conflict, reason: "Diese E-Mail-Adresse ist bereits vergeben.")
            }
            user = existing
        } else {
            let hash = try await req.password.async.hash(input.password)
            user = User(id: UUID(), userID: String.randomString(length: 10), type: .player, firstName: first,
                lastName: last, verified: false, email: email, tel: phone, passwordHash: hash)
            user.poolApplicant = true
            try await user.create(on: req.db)
        }
        let id = try user.requireID().uuidString
        let now = Date()
        let draft = Registration(_id: id, first: user.firstName, last: user.lastName, nationality: nationality,
            birthday: input.birthday, email: email, phone: user.tel ?? phone, created: now, status: "draft",
            privacyAcceptedAt: now)
        try MongoCommentaryStore.check(try await store(req.db).upsert(
            ["$setOnInsert": try BSONEncoder().encode(draft)], where: ["_id": id]).get())
        return .created
    }

    @Sendable static func sendCode(_ req: Request) async throws -> HTTPStatus {
        let row = try await owner(req)
        guard row.verifiedAt == nil else { return .noContent }
        let initial = req.query[Bool.self, at: "initial"] == true
        let now = Date()
        let pin = String(format: "%08d", Int.random(in: 0...99_999_999))
        let digest = PlayerAccounts.digest(row._id + pin)
        var filter: Document = ["_id": row._id, "verifiedAt": Null()]
        if initial {
            filter["verificationSentAt"] = Null()
        } else {
            filter["$or"] = Document(array: [
                ["verificationSentAt": Null()] as Document,
                ["verificationSentAt": ["$lt": now.addingTimeInterval(-60)] as Document] as Document,
            ])
        }

        let collection = try store(req.db)
        let claimed = try await collection.findOneAndUpdate(where: filter, to: ["$set": [
            "verificationSentAt": now, "verificationDigest": digest, "verificationTries": 0,
        ] as Document]).execute().get()
        guard claimed.ok == 1 else { throw claimed }
        guard let previous = claimed.value else {
            if initial { return .noContent }
            throw Abort(.tooManyRequests, reason: "Bitte warte eine Minute, bevor du einen neuen Code anforderst.")
        }

        do {
            try await EmailController().sendPoolNotice(req, to: row.email, subject: "E-Mail bestätigen",
                body: "Dein Bestätigungscode lautet \(pin). Er ist 15 Minuten gültig.")
        } catch {
            // Restore the prior code and cooldown if this delivery failed.
            let previousFields: Document = [
                "verificationSentAt": previous["verificationSentAt"] ?? Null(),
                "verificationDigest": previous["verificationDigest"] ?? Null(),
                "verificationTries": previous["verificationTries"] ?? Null(),
            ]
            do {
                _ = try await DisciplineService(db: req.db).set(registrations,
                    where: ["_id": row._id, "verifiedAt": Null(), "verificationDigest": digest],
                    changes: ["$set": previousFields])
            } catch {
                req.logger.warning("Could not restore player pool verification state after mail failure.")
            }
            throw Abort(.badGateway, reason: "Der Code konnte nicht per E-Mail gesendet werden. Bitte versuche es erneut.")
        }
        return .noContent
    }

    struct Code: Content { let code: String }
    @Sendable static func verify(_ req: Request) async throws -> HTTPStatus {
        let row = try await owner(req)
        let user = try req.auth.require(User.self)
        if row.verifiedAt != nil {
            if user.verified != true {
                user.verified = true
                try await user.update(on: req.db)
            }
            return .noContent
        }
        let pin = try req.content.decode(Code.self).code
        let filter: Document = ["_id": row._id, "verifiedAt": Null(),
            "verificationSentAt": ["$gt": Date().addingTimeInterval(-900)] as Document,
            "verificationTries": ["$lt": 5] as Document]
        let collection = try store(req.db)
        guard let attempt = try await collection.findOneAndUpdate(where: filter,
            to: ["$inc": ["verificationTries": 1] as Document]).execute().get().value,
              let expected = attempt["verificationDigest"] as? String,
              pin.range(of: "^[0-9]{8}$", options: .regularExpression) != nil,
              PlayerAccounts.digest(row._id + pin) == expected else {
            throw Abort(.badRequest, reason: "Der Code ist ungültig oder abgelaufen. Fordere bei Bedarf einen neuen Code an.")
        }
        guard try await DisciplineService(db: req.db).set(registrations,
            where: ["_id": row._id, "verifiedAt": Null(), "verificationDigest": expected],
            changes: ["$set": ["verifiedAt": Date()] as Document, "$unset": ["verificationDigest": 1] as Document]) else {
            throw Abort(.conflict)
        }
        user.verified = true
        try await user.update(on: req.db)
        return .noContent
    }
}
