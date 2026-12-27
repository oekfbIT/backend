import Fluent
import MongoKitten
import Vapor

extension PlayerPool {
    struct Files: Content {
        let portrait: File
        let identification: File
    }

    struct StoredFiles: Codable {
        let _id: String
        let portrait: String
        let portraitType: String
        let identification: String
        let identificationType: String
    }

    struct Review: Content {
        let id: String
        let first: String
        let last: String
        let birthday: String
        let nationality: String
        let email: String
        let phone: String
        let status: String
        let submittedAt: Date?
        let paidAt: Date?
        let amountMinor: Int?
        let candidates: [Candidate]
        let decisionReason: String?
        let decisionEmailSentAt: Date?

        init(_ row: Registration) {
            id = row._id; first = row.first; last = row.last; birthday = row.birthday; nationality = row.nationality
            email = row.email; phone = row.phone; status = row.status == "approving" ? "pending" : row.status; submittedAt = row.submittedAt; paidAt = row.paidAt
            amountMinor = row.checkout?.amountMinor; candidates = row.candidates ?? []
            decisionReason = row.decisionReason; decisionEmailSentAt = row.decisionEmailSentAt
        }
    }

    struct ReviewDocument: Content {
        let mimeType: String
        let base64: String
    }

    struct Decision: Content {
        let approved: Bool
        let reason: String?
        let reviewedCandidates: Bool?
        var identificationReviewed: Bool?
        var reasonCode: PlayerEligibilityRejectionReason?
    }

    static func nameTokens(_ name: String) -> Set<String> {
        Set(name.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "de_AT"))
            .replacingOccurrences(of: "ß", with: "ss").split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    static func birthParts(_ date: String) -> [Int] {
        let parts = date.prefix { $0 != "T" }.split { !$0.isNumber }
        let numbers = parts.compactMap { Int($0) }
        return parts.count == 3 && parts.last?.count == 4 ? Array(numbers.reversed()) : numbers
    }

    static func findCandidates(_ row: Registration, db: Database) async throws -> [Candidate] {
        let name = row.first + " " + row.last
        let nameParts = nameTokens(name)
        let dateParts = birthParts(row.birthday)
        let year = String(row.birthday.prefix(4))
        let surname = NSRegularExpression.escapedPattern(for: row.last)
        let players = try await Player.query(on: db)
            .field(\.$id).field(\.$name).field(\.$birthday).field(\.$nationality)
            .field(\.$email).field(\.$eligibility).field(\.$blockdate)
            .group(.or) { query in
                query.filter(\.$nameLower == name.lowercased())
                query.filter(\.$email == row.email)
                query.filter(\.$name ~~ ("(?i)" + surname))
                query.filter(\.$birthday ~~ ("(^|[. /-])" + year + "($|[. /T-])"))
            }
            .sort(\.$id).all()
        let profiles: [Candidate] = try players.compactMap { player in
            var matches: [String] = []
            let candidateName = nameTokens(player.name)
            let candidateDate = birthParts(player.birthday)
            let sameName = candidateName == nameParts
            let sameBirthday = candidateDate == dateParts
            let sameYear = candidateDate.first == dateParts.first
            let sameEmail = player.email?.lowercased() == row.email
            let sameCountry = sameNationality(player.nationality, row.nationality)
            let partialName = sameYear && !candidateName.isDisjoint(with: nameParts)
            guard sameName || sameEmail || partialName || (sameBirthday && sameCountry) else { return nil }
            if sameName { matches.append("Name") }
            else if partialName { matches.append("Ähnlicher Name") }
            if sameBirthday { matches.append("Geburtsdatum") }
            else if sameYear { matches.append("Geburtsjahr") }
            if sameCountry { matches.append("Nationalität") }
            if sameEmail { matches.append("E-Mail") }
            return Candidate(id: try player.requireID(), name: player.name, birthday: player.birthday,
                nationality: player.nationality, eligibility: player.eligibility, blockedUntil: player.blockdate, matches: matches)
        }
        let requests = try await store(db).find([
            "_id": ["$ne": row._id] as Document, "status": "pending", "birthday": row.birthday,
        ], as: Registration.self).sort(["_id": 1]).allResults().get()
        return profiles + requests.compactMap { other in
            guard let id = UUID(uuidString: other._id),
                  (other.first.caseInsensitiveCompare(row.first) == .orderedSame
                   && other.last.caseInsensitiveCompare(row.last) == .orderedSame)
                  || sameNationality(other.nationality, row.nationality) else { return nil }
            return Candidate(id: id, name: other.first + " " + other.last, birthday: other.birthday,
                nationality: other.nationality, eligibility: .Warten, blockedUntil: nil,
                matches: ["Geburtsdatum", "Offener Spielerpool-Antrag"])
        }
    }

    @Sendable static func submit(_ req: Request) async throws -> HTTPStatus {
        let row = try await owner(req)
        if row.status == "pending" || row.status == "approved" { return .noContent }
        guard row.status == "draft", row.verifiedAt != nil, row.paidAt != nil else {
            throw Abort(.forbidden, reason: "Bitte zuerst die E-Mail bestätigen und die Registrierungsgebühr bezahlen.")
        }
        let upload = try req.content.decode(Files.self)
        try UploadValidation.validate(upload.portrait, allowed: [.jpeg, .png], maximumBytes: 4 * 1024 * 1024)
        try UploadValidation.validate(upload.identification, allowed: [.jpeg, .png, .pdf], maximumBytes: 4 * 1024 * 1024)
        let files = StoredFiles(_id: row._id,
            portrait: Data(upload.portrait.data.readableBytesView).base64EncodedString(),
            portraitType: upload.portrait.contentType!.description,
            identification: Data(upload.identification.data.readableBytesView).base64EncodedString(),
            identificationType: upload.identification.contentType!.description)
        let candidates = try await findCandidates(row, db: req.db)
        let service = DisciplineService(db: req.db)
        // Keep the first accepted upload on retries. The request becomes reviewable only after both files are stored.
        try MongoCommentaryStore.check(try await service.collection(documents).upsert(
            ["$setOnInsert": try BSONEncoder().encode(files)], where: ["_id": row._id]).get())
        let candidateDocs = try candidates.map { try BSONEncoder().encode($0) }
        if try await service.set(registrations, where: ["_id": row._id, "status": "draft"],
            changes: ["$set": ["status": "pending", "submittedAt": Date(), "candidates": candidateDocs] as Document]) == false,
           try await lookup(row._id, on: req.db).status != "pending" {
            throw Abort(.conflict)
        }
        return .noContent
    }

    @Sendable static func queue(_ req: Request) async throws -> [Review] {
        let state = req.query[String.self, at: "status"] ?? "pending"
        guard ["pending", "approved", "rejected"].contains(state) else { throw Abort(.badRequest) }
        let page = max(1, min(10_000, req.query[Int.self, at: "page"] ?? 1))
        let filter: Document = state == "pending" ? ["status": ["$in": ["pending", "approving"]] as Document] : ["status": state]
        let rows = try await store(req.db).find(filter, as: Registration.self)
            .sort(["submittedAt": -1, "_id": 1]).skip((page - 1) * 50).limit(50).allResults().get()
        return rows.map(Review.init)
    }

    static func storedFiles(_ id: String, on db: Database) async throws -> StoredFiles {
        guard let files = try await DisciplineService(db: db).collection(documents)
            .findOne(["_id": id], as: StoredFiles.self).get() else { throw Abort(.notFound) }
        return files
    }

    @Sendable static func document(_ req: Request) async throws -> ReviewDocument {
        let id = try req.parameters.require("id")
        let row = try await lookup(id, on: req.db)
        guard ["pending", "approving"].contains(row.status) else { throw Abort(.notFound) }
        let files = try await storedFiles(id, on: req.db)
        switch try req.parameters.require("kind") {
        case "portrait": return ReviewDocument(mimeType: files.portraitType, base64: files.portrait)
        case "identification": return ReviewDocument(mimeType: files.identificationType, base64: files.identification)
        default: throw Abort(.notFound)
        }
    }

    @Sendable static func decide(_ req: Request) async throws -> Review {
        let id = try req.parameters.require("id", as: UUID.self)
        let key = id.uuidString
        let decision = try req.content.decode(Decision.self)
        let row = try await lookup(key, on: req.db)
        let service = DisciplineService(db: req.db)

        if decision.approved {
            if row.status == "approved" { return Review(row) }
            guard ["pending", "approving"].contains(row.status), row.paidAt != nil, row.verifiedAt != nil else {
                throw Abort(.conflict)
            }
            if row.status == "pending" {
                guard decision.identificationReviewed == true else {
                    throw Abort(.badRequest, reason: "Bitte bestätige, dass du den Ausweis geprüft hast.")
                }
                _ = try await storedFiles(key, on: req.db)
                let candidates = try await findCandidates(row, db: req.db)
                if candidates != (row.candidates ?? []) {
                    _ = try await service.set(registrations, where: ["_id": key, "status": "pending"],
                        changes: ["$set": ["candidates": try candidates.map { try BSONEncoder().encode($0) }] as Document])
                    throw Abort(.conflict, reason: "Mögliche Duplikate wurden aktualisiert. Bitte die Liste neu laden und prüfen.")
                }
                guard candidates.isEmpty || decision.reviewedCandidates == true else {
                    throw Abort(.conflict, reason: "Bitte bestätige, dass du die möglichen Duplikate geprüft hast.")
                }
                let reviewer = try req.auth.require(User.self).requireID()
                guard try await service.set(registrations, where: ["_id": key, "status": "pending"],
                    changes: ["$set": ["status": "approving", "decidedAt": Date(), "decidedBy": reviewer.uuidString] as Document]) else {
                    throw Abort(.conflict)
                }
            }

            // The approval claim prevents a competing rejection. Fixed IDs make each remaining write resumable.
            if try await Player.find(id, on: req.db) == nil {
                let files = try await storedFiles(key, on: req.db)
                guard let data = Data(base64Encoded: files.portrait) else { throw Abort(.conflict) }
                let filename = files.portraitType == "image/png" ? "portrait.png" : "portrait.jpg"
                let image = try await PlayerAccounts.upload(File(data: ByteBuffer(data: data), filename: filename),
                    path: "players/\(id)/pool-portrait", req: req)
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withFullDate]
                let player = Player(id: id, sid: try await PlayerAccounts.unusedSID(on: req.db), image: image,
                    team_oeid: nil, email: row.email, name: row.first + " " + row.last, number: "",
                    birthday: String(row.birthday.prefix(4)), teamID: nil,
                    nationality: nationalityCode(row.nationality) ?? row.nationality, position: "Feldspieler",
                    eligibility: .Spielberechtigt, registerDate: formatter.string(from: Date()), identification: nil, status: true)
                player.poolRegistration = true
                do { try await player.create(on: req.db) }
                catch {
                    guard try await Player.find(id, on: req.db)?.poolRegistration == true else { throw error }
                }
            }
            let links = try service.collection(PlayerAccounts.links)
            try MongoCommentaryStore.check(try await links.upsert(
                ["$setOnInsert": ["userId": key] as Document], where: ["_id": key]).get())
            guard try await links.findOne(["_id": key, "userId": key]).get() != nil else { throw Abort(.conflict) }
            guard try await service.set(registrations, where: ["_id": key, "status": "approving"],
                changes: ["$set": ["status": "approved"] as Document]) else {
                return try await Review(lookup(key, on: req.db))
            }
            do {
                try await EmailController().sendPoolNotice(req, to: row.email, subject: "Spielerpool-Freigabe",
                    body: "Deine Registrierung wurde freigegeben. Du kannst im Transfermarkt nach einer Mannschaft suchen.")
            } catch { req.logger.warning("Player pool approval notification failed.") }
        } else {
            let reason = try decision.reasonCode?.message ?? PlayerEligibilityRejectionReason.requireExplanation(decision.reason ?? "")
            if row.status == "pending" {
                let reviewer = try req.auth.require(User.self).requireID()
                guard try await service.set(registrations, where: ["_id": key, "status": "pending"],
                    changes: ["$set": ["status": "rejected", "decisionReason": reason,
                                      "decidedAt": Date(), "decidedBy": reviewer.uuidString] as Document]) else { throw Abort(.conflict) }
            } else if row.status == "rejected" && row.decisionReason == reason {
                if row.decisionEmailSentAt != nil { return Review(row) }
            } else { throw Abort(.conflict) }

            let now = Date()
            let claim: Document = ["_id": key, "decisionEmailSentAt": Null(), "$or": [
                ["decisionEmailAttempt": Null()] as Document,
                ["decisionEmailAttempt": ["$lt": now.addingTimeInterval(-120)] as Document] as Document,
            ]]
            if try await service.set(registrations, where: claim, changes: ["$set": ["decisionEmailAttempt": now] as Document]) {
                do {
                    try await EmailController().sendPoolNotice(req, to: row.email, subject: "Spielerpool-Registrierung abgelehnt", body: reason)
                    _ = try await service.set(registrations, where: ["_id": key], changes: ["$set": ["decisionEmailSentAt": Date()] as Document])
                } catch {
                    _ = try? await service.set(registrations, where: ["_id": key, "decisionEmailAttempt": now],
                        changes: ["$unset": ["decisionEmailAttempt": 1] as Document])
                }
            }
        }
        return try await Review(lookup(key, on: req.db))
    }
}
