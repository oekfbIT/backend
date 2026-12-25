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
    }

    static func store(_ db: Database) throws -> MongoCollection {
        try DisciplineService(db: db).collection(registrations)
    }

    static func checkInsert(_ reply: InsertReply) throws {
        guard reply.ok == 1, reply.insertCount == 1, reply.writeConcernError == nil,
              (reply.writeErrors ?? []).isEmpty else { throw reply }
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

    @Sendable static func create(_ req: Request) async throws -> HTTPStatus {
        let input = try req.content.decode(Input.self)
        let first = try trimmed(input.first, max: 80), last = try trimmed(input.last, max: 80)
        let nationality = try trimmed(input.nationality, max: 80)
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
        try await PlayerAccounts.available(email, req: req)
        let hash = try await req.password.async.hash(input.password)
        let id = UUID()
        try await req.db.transaction { db in
            try await User(id: id, userID: String.randomString(length: 10), type: .player, firstName: first,
                lastName: last, verified: false, email: email, tel: phone, passwordHash: hash).create(on: db)
            try checkInsert(try await store(db).insertEncoded(Registration(_id: id.uuidString, first: first, last: last,
                nationality: nationality, birthday: input.birthday, email: email, phone: phone, created: Date(),
                status: "draft")).get())
        }
        return .created
    }

    @Sendable static func sendCode(_ req: Request) async throws -> HTTPStatus {
        let row = try await owner(req)
        guard row.verifiedAt == nil else { return .noContent }
        let now = Date()
        let pin = String(format: "%08d", Int.random(in: 0...99_999_999))
        let filter: Document = ["_id": row._id, "verifiedAt": Null(), "$or": [
            ["verificationSentAt": Null()] as Document,
            ["verificationSentAt": ["$lt": now.addingTimeInterval(-60)] as Document] as Document,
        ]]
        guard try await DisciplineService(db: req.db).set(registrations, where: filter, changes: ["$set": [
            "verificationSentAt": now, "verificationDigest": PlayerAccounts.digest(row._id + pin), "verificationTries": 0,
        ] as Document]) else { throw Abort(.tooManyRequests, reason: "Bitte warte eine Minute, bevor du einen neuen Code anforderst.") }
        try await EmailController().sendPoolNotice(req, to: row.email, subject: "E-Mail bestätigen",
            body: "Dein Bestätigungscode lautet \(pin). Er ist 15 Minuten gültig.")
        return .noContent
    }

    struct Code: Content { let code: String }
    @Sendable static func verify(_ req: Request) async throws -> HTTPStatus {
        let row = try await owner(req)
        guard row.verifiedAt == nil else { return .noContent }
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
        let user = try req.auth.require(User.self)
        try await req.db.transaction { db in
            guard try await DisciplineService(db: db).set(registrations,
                where: ["_id": row._id, "verifiedAt": Null(), "verificationDigest": expected],
                changes: ["$set": ["verifiedAt": Date()] as Document, "$unset": ["verificationDigest": 1] as Document]) else {
                throw Abort(.conflict)
            }
            user.verified = true
            try await user.update(on: db)
        }
        return .noContent
    }
}
