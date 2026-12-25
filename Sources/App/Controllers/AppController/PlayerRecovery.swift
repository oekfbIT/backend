import Crypto
import Fluent
import MongoKitten
import Vapor

enum PlayerRecovery {
    static let schema = "player_recovery_cases"
    private static let maximumBytes = 4 * 1024 * 1024
    private static let reasons = Set(["sid_mismatch", "identity_mismatch", "unreadable_proof", "contact_invalid", "duplicate"])

    struct Input: Content {
        let first_name: String
        let last_name: String
        let birth_date: String
        let nationality: String
        let email: String
        let phone: String
        let sid: String
        let submission_key: UUID
        let proof: String
    }

    struct Receipt: Content {
        let received: Bool
        let trackingToken: String?
    }

    struct TrackingRequest: Content { let token: String }

    struct Progress: Content {
        let status: String
        let submittedAt: Date
        let decidedAt: Date?
    }

    struct Case: Content {
        let id: String
        let first_name: String
        let last_name: String
        let birth_date: String
        let nationality: String
        let email: String
        let phone: String
        let sid: String
        let created_date: Date
        let status: String
        var reason: String?
        var player_id: UUID?
        var decided_at: Date?
    }

    struct Page: Content {
        let rows: [Case]
        let total: Int
        let pending: Int
        let more: Bool
        let approved: Int
        let rejected: Int
    }

    struct Proof: Content {
        let bytes: String
        let type: String
    }

    struct Profile: Content {
        let id: UUID
        let name: String
        let birthday: String
    }

    struct Decision: Content {
        let decision: String
        let reason: String?
        let player_id: UUID?
        let confirmed: Bool?
    }

    private static func collection(_ req: Request) throws -> MongoCollection {
        try DisciplineService(db: req.db).collection(schema)
    }

    private static func key() throws -> SymmetricKey {
        guard let value = Environment.get("PLAYER_RECOVERY_PROOF_KEY_V1"),
              let data = Data(base64Encoded: value), data.count == 32 else {
            throw Abort(.serviceUnavailable, reason: "Die sichere Nachweisspeicherung ist vorübergehend nicht verfügbar.")
        }
        return SymmetricKey(data: data)
    }

    private static func trackingKey() throws -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: try key(),
            info: Data("player-recovery-tracking-v1".utf8), outputByteCount: 32)
    }

    private static func receipt(for id: String) throws -> Receipt {
        let code = HMAC<SHA256>.authenticationCode(for: Data(id.utf8), using: try trackingKey())
        return Receipt(received: true, trackingToken: id + "." + Data(code).base64EncodedString())
    }

    @Sendable static func progress(_ req: Request) async throws -> Progress {
        let token = try req.content.decode(TrackingRequest.self).token
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard token.utf8.count == 109, parts.count == 2,
              parts[0].range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
              let tag = Data(base64Encoded: String(parts[1])),
              HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Data(parts[0].utf8), using: try trackingKey()) else {
            throw Abort(.notFound, reason: "Anfrage nicht gefunden.")
        }
        let rows = try collection(req)
        guard let row = try await rows.find(["_id": String(parts[0])])
            .project(["proof_ciphertext_v1": 0, "proof_type": 0, "submission_proof_hash": 0])
            .limit(1).decode(Case.self).firstResult().get() else {
            throw Abort(.notFound, reason: "Anfrage nicht gefunden.")
        }
        return Progress(status: row.status, submittedAt: row.created_date, decidedAt: row.decided_at)
    }

    private static func context(id: String, type: String) -> Data {
        Data("player-recovery:v1:\(id):\(type)".utf8)
    }

    private static func fileType(_ bytes: Data) throws -> String {
        if bytes.starts(with: [0xff, 0xd8, 0xff]) { return "image/jpeg" }
        if bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { return "image/png" }
        if bytes.starts(with: [0x25, 0x50, 0x44, 0x46, 0x2d]) { return "application/pdf" }
        throw Abort(.unsupportedMediaType, reason: "Bitte lade eine JPG-, PNG- oder PDF-Datei hoch.")
    }

    @Sendable static func submit(_ req: Request) async throws -> Response {
        let input = try req.content.decode(Input.self, using: JSONDecoder())
        let first = input.first_name.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = input.last_name.trimmingCharacters(in: .whitespacesAndNewlines)
        let sid = input.sid.trimmingCharacters(in: .whitespacesAndNewlines)
        let nationality = input.nationality.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = try PlayerAccounts.address(input.email)
        let phone = try PlayerAccounts.phone(input.phone)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard (1...100).contains(first.count), first.contains(where: \.isLetter),
              (1...100).contains(last.count), last.contains(where: \.isLetter),
              (1...100).contains(nationality.count),
              sid.range(of: #"^[A-Za-z0-9-]{1,24}$"#, options: .regularExpression) != nil,
              let birthday = formatter.date(from: input.birth_date),
              formatter.string(from: birthday) == input.birth_date,
              input.birth_date >= "1900-01-01", birthday <= Date() else {
            throw Abort(.badRequest, reason: "Bitte prüfe deine persönlichen Angaben und die Spieler-ID.")
        }
        let id = PlayerAccounts.digest("\(input.submission_key.uuidString)\n\(email)\n\(sid)")
        let rows = try collection(req)
        guard input.proof.utf8.count <= ((maximumBytes + 2) / 3) * 4,
              let bytes = Data(base64Encoded: input.proof), (16...maximumBytes).contains(bytes.count) else {
            throw Abort(.badRequest, reason: "Bitte lade einen gültigen Nachweis bis 4 MB hoch.")
        }
        let fingerprintKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: try key(),
            info: Data("player-recovery-submission-v1".utf8), outputByteCount: 32)
        let hash = Data(HMAC<SHA256>.authenticationCode(for: bytes, using: fingerprintKey)).base64EncodedString()
        let existing = try await rows.find(["_id": id]).project(["submission_proof_hash": 1]).limit(1).firstResult().get()
        if let existing {
            guard let storedHash = existing["submission_proof_hash"] as? String else {
                return try await Receipt(received: true, trackingToken: nil).encodeResponse(status: .accepted, for: req)
            }
            guard storedHash == hash else { throw Abort(.conflict, reason: "Die Anfrage wurde bereits gesendet.") }
            return try await receipt(for: id).encodeResponse(status: .accepted, for: req)
        }
        let recent = try await rows.count(["email": email, "created_date": ["$gte": Date().addingTimeInterval(-3600)] as Document]).get()
        guard recent < 3 else { throw Abort(.tooManyRequests, reason: "Zu viele Anfragen. Bitte versuche es später erneut.") }
        let type = try fileType(bytes)
        let sealed = try AES.GCM.seal(bytes, using: key(), authenticating: context(id: id, type: type))
        guard let encrypted = sealed.combined else { throw Abort(.internalServerError) }
        let entry = Case(id: id, first_name: first, last_name: last, birth_date: input.birth_date,
            nationality: nationality, email: email, phone: phone, sid: sid, created_date: Date(), status: "pending")
        var document = try BSONEncoder().encode(entry)
        document["_id"] = id
        document["proof_ciphertext_v1"] = encrypted.base64EncodedString()
        document["proof_type"] = type
        document["submission_proof_hash"] = hash
        try MongoCommentaryStore.check(try await rows.upsert(["$setOnInsert": document], where: ["_id": id]).get())
        guard let saved = try await rows.find(["_id": id]).project(["submission_proof_hash": 1]).limit(1).firstResult().get(),
              saved["submission_proof_hash"] as? String == hash else { throw Abort(.conflict) }
        return try await receipt(for: id).encodeResponse(status: .accepted, for: req)
    }

    @Sendable private static func list(_ req: Request) async throws -> Page {
        let rows = try collection(req)
        let offset = max(0, min(100_000, req.query[Int.self, at: "offset"] ?? 0))
        async let total = rows.count([:]).get()
        async let pending = rows.count(["status": "pending"]).get()
        async let approved = rows.count(["status": "approved"]).get()
        async let rejected = rows.count(["status": "rejected"]).get()
        let state = req.query[String.self, at: "status"]
        let filter: Document = state.flatMap { ["pending", "approved", "rejected"].contains($0) ? ["status": $0] : nil } ?? [:]
        let results = try await rows.find(filter).project(["proof_ciphertext_v1": 0, "proof_type": 0, "submission_proof_hash": 0])
            .sort(["created_date": -1, "_id": 1]).skip(offset).limit(26).decode(Case.self).allResults().get()
        return try await Page(rows: Array(results.prefix(25)), total: total, pending: pending,
            more: results.count > 25, approved: approved, rejected: rejected)
    }

    private static func entry(_ req: Request) async throws -> (String, Document) {
        let id = try req.parameters.require("id")
        guard id.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
              let row = try await collection(req).findOne(["_id": id]).get() else {
            throw Abort(.notFound, reason: "Anfrage nicht gefunden.")
        }
        return (id, row)
    }

    @Sendable private static func proof(_ req: Request) async throws -> Proof {
        let (id, row) = try await entry(req)
        guard row["status"] as? String == "pending",
              let type = row["proof_type"] as? String,
              let value = row["proof_ciphertext_v1"] as? String, let data = Data(base64Encoded: value) else {
            throw Abort(.notFound, reason: "Nachweis nicht verfügbar.")
        }
        let sealed = try AES.GCM.SealedBox(combined: data)
        let bytes = try AES.GCM.open(sealed, using: key(), authenticating: context(id: id, type: type))
        return Proof(bytes: bytes.base64EncodedString(), type: type)
    }

    private static func profile(_ row: Document, on db: Database) async throws -> Profile {
        guard let sid = row["sid"] as? String else { throw Abort(.notFound) }
        let players = try await Player.query(on: db).filter(\.$sid == sid).limit(2).all()
        guard players.count == 1, let player = players.first else {
            throw Abort(.notFound, reason: "Zu dieser SID wurde kein eindeutiges Profil gefunden.")
        }
        return Profile(id: try player.requireID(), name: player.name, birthday: player.birthday)
    }

    @Sendable private static func lookup(_ req: Request) async throws -> [String: Profile] {
        let (_, row) = try await entry(req)
        return ["player": try await profile(row, on: req.db)]
    }

    @Sendable private static func decide(_ req: Request) async throws -> [String: Bool] {
        let (id, row) = try await entry(req)
        let input = try req.content.decode(Decision.self, using: JSONDecoder())
        guard row["status"] as? String == "pending" else {
            throw Abort(.conflict, reason: "Anfrage wurde bereits bearbeitet.")
        }
        var values: Document = ["status": input.decision, "decided_at": Date()]
        switch input.decision {
        case "approved":
            let player = try await profile(row, on: req.db)
            guard input.confirmed == true, input.player_id == player.id else {
                throw Abort(.badRequest, reason: "Bitte Identität und Profil zuerst abgleichen.")
            }
            values["player_id"] = player.id.uuidString
        case "rejected":
            guard let reason = input.reason, reasons.contains(reason) else {
                throw Abort(.badRequest, reason: "Bitte wähle einen Ablehnungsgrund.")
            }
            values["reason"] = reason
        default:
            throw Abort(.badRequest, reason: "Bitte wähle eine Entscheidung.")
        }
        values["decided_by"] = try req.auth.require(User.self).requireID().uuidString
        let saved = try await DisciplineService(db: req.db).set(schema,
            where: ["_id": id, "status": "pending", "proof_ciphertext_v1": ["$exists": true] as Document],
            changes: ["$set": values, "$unset": ["proof_ciphertext_v1": 1, "proof_type": 1] as Document])
        guard saved else { throw Abort(.conflict, reason: "Anfrage wurde bereits bearbeitet oder der Nachweis fehlt.") }
        return ["saved": true, "cleanup": true]
    }

    static func registerAdmin(on admin: RoutesBuilder) {
        let routes = admin.grouped("player-recovery").grouped(ProtectedResponseMiddleware())
        let readers = routes.grouped(PermissionMiddleware(.playersRead))
        let reviewers = routes.grouped(PermissionMiddleware(.playersUpdate))
        readers.get(use: list)
        reviewers.get(":id", "proof", use: proof)
        reviewers.get(":id", "lookup", use: lookup)
        reviewers.post(":id", "decide", use: decide)
    }
}
