import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor

struct DisciplinaryVerdict: Content, Equatable {
    enum Kind: String, Codable { case warning, fine, suspension, dismissed }
    let kind: Kind
    let reason: String
    let amountCents: Int?
    let startsAt: Date?
    let endsAt: Date?
    var matchCount: Int? = nil
    var matchIds: [UUID]? = nil

    func effectiveProvisionally(at issuedAt: Date) throws -> Self {
        guard kind == .suspension, let startsAt, let endsAt else { return self }
        guard endsAt > issuedAt else { throw Abort(.badRequest, reason: "Das Ende der Sperre muss in der Zukunft liegen.") }
        return .init(kind: kind, reason: reason, amountCents: amountCents, startsAt: min(startsAt, issuedAt), endsAt: endsAt)
    }

    func validate() throws {
        guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, reason.count <= 6000 else {
            throw Abort(.badRequest, reason: "Bitte eine Begründung eingeben (max. 6.000 Zeichen).")
        }
        let validAmount = amountCents.map { $0 > 0 } ?? true
        let validSuspension: Bool
        if let matchCount {
            validSuspension = (1...999).contains(matchCount) && startsAt == nil && endsAt == nil &&
                (matchIds.map { Set($0).count == matchCount && $0.count == matchCount } ?? true)
        } else if let startsAt, let endsAt {
            validSuspension = startsAt < endsAt && matchIds == nil
        } else {
            validSuspension = false
        }
        let noSuspension = matchIds == nil && matchCount == nil && startsAt == nil && endsAt == nil
        let valid: Bool
        switch kind {
        case .fine: valid = validAmount && amountCents != nil && noSuspension
        case .suspension: valid = validAmount && validSuspension
        case .warning, .dismissed: valid = amountCents == nil && noSuspension
        }
        guard valid else { throw Abort(.badRequest, reason: "Bitte Geldstrafe und Sperrdauer prüfen.") }
    }
}

struct DisciplinaryDecision: Content {
    let verdict: DisciplinaryVerdict
    let issuedAt: Date
    let authorId: UUID
    var competitionId: UUID? = nil
}

struct DisciplinaryReply: Content {
    let text: String
    let receivedAt: Date
    let authorId: UUID
}

struct DisciplinarySubject: Content {
    let playerId: UUID
    let teamId: UUID
    let name: String
    let number: Int
    let side: MatchAssignment
    var recipientUserId: UUID? = nil
    var provisional: DisciplinaryDecision? = nil
    var replyBy: Date? = nil
    var reply: DisciplinaryReply? = nil
    var final: DisciplinaryDecision? = nil
    var closedOnReplyExpiryAt: Date? = nil
    var previousFinals: [DisciplinaryDecision]? = nil
    var assessedFineCents: Int? = nil
    var fineBookings: [DisciplinaryFineBooking]? = nil
    var closedOnDepartureAt: Date? = nil
    var personalFine: Bool? = nil
}

extension DisciplinarySubject {
    mutating func closeOnDeparture(at now: Date, actor: UUID) {
        guard final == nil else { return }
        let amount = provisional?.verdict.amountCents.flatMap { $0 > 0 ? $0 : nil }
        let verdict = DisciplinaryVerdict(kind: amount == nil ? .dismissed : .fine,
            reason: "Verfahren durch Mannschaftsaustritt abgeschlossen.", amountCents: amount,
            startsAt: nil, endsAt: nil)
        personalFine = amount != nil
        assessFine(verdict, at: now)
        final = .init(verdict: verdict, issuedAt: now, authorId: provisional?.authorId ?? actor)
        closedOnDepartureAt = now
        replyBy = nil
    }
}

enum IncidentType: String, Codable { case altercation, abusiveLanguage, dangerousPlay, other }

struct DisciplinaryReview: Content {
    var version = 0
    var conclusion = ""
    var suspensionPending = false
    let recordingId: UUID?
    let incidentType: IncidentType?
    let minute: Int?
    var subjects: [DisciplinarySubject]
}

struct DisciplineService {
    let db: Database

    func collection(_ name: String) throws -> MongoCollection {
        guard let mongo = db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }
        return mongo.raw[name]
    }

    func set(_ name: String, where filter: Document, changes: Document) async throws -> Bool {
        let reply = try await collection(name).findOneAndUpdate(where: filter, to: changes).execute().get()
        guard reply.ok == 1 else { throw reply }
        return reply.value != nil
    }

    func insertOnce(_ name: String, id: UUID, fields: Document) async throws {
        let collection = try collection(name)
        do {
            let reply = try await collection.upsert(["$setOnInsert": fields], where: ["_id": id.uuidString]).get()
            try MongoCommentaryStore.check(reply)
        } catch {
            guard try await collection.findOne(["_id": id.uuidString]).get() != nil else { throw error }
        }
    }

    func review(_ id: UUID) async throws -> DisciplinaryReview? {
        guard let record = try await collection(Strafsenat.schema).findOne(["_id": id.uuidString]).get() else {
            throw Abort(.notFound)
        }
        guard let workflow = record["review"] as? Document else { return nil }
        return try BSONDecoder().decode(DisciplinaryReview.self, from: workflow)
    }

    @discardableResult
    func change<Result>(_ id: UUID, mutate: (inout DisciplinaryReview) throws -> Result) async throws -> Result {
        for _ in 0..<8 {
            guard var review = try await review(id) else { throw Abort(.conflict, reason: "Dieser Fall hat keine Einzelentscheidungen.") }
            let version = review.version
            let result = try mutate(&review)
            review.version += 1
            if try await set(Strafsenat.schema, where: ["_id": id.uuidString, "review.version": version], changes: [
                "$set": ["review": try BSONEncoder().encode(review), "offen": !review.subjects.allSatisfy { $0.final != nil }] as Document
            ]) { return result }
        }
        throw Abort(.conflict, reason: "Der Fall wurde gleichzeitig geändert. Bitte erneut versuchen.")
    }

    func competitionForMatchSuspension(_ id: UUID) async throws -> UUID? {
        guard let record = try await Strafsenat.find(id, on: db),
              let match = try await Match.find(record.$match.id, on: db) else { return nil }
        return try await match.$season.get(on: db)?.$league.id
    }

    func projectSuspensions(_ id: UUID, review: DisciplinaryReview) async throws {
        let store = DisciplinarySuspensions(db: db)
        for subject in review.subjects {
            if subject.personalFine == true, try await PlayerDebtWallet(db: db).hasPendingPersonalFine(for: subject.playerId) {
                try await PendingLineups(db: db).remove(subject.playerId)
            }
            let initial = subject.provisional
            let provisionalSuspension = initial?.verdict.kind == .suspension ? initial : nil
            let effective = subject.final ?? provisionalSuspension
            guard let effective else { continue }
            let cancelled = effective.verdict.kind != .suspension
            guard let decision = cancelled ? (subject.previousFinals?.last { $0.verdict.kind == .suspension } ?? provisionalSuspension) : effective else { continue }
            let verdict = decision.verdict
            var competition = decision.competitionId ?? initial?.competitionId
            if verdict.matchCount != nil && competition == nil {
                competition = try await competitionForMatchSuspension(id)
            }
            try await store.updateCaseRecord(.init(id: "case:\(id):\(subject.playerId)", playerId: subject.playerId,
                caseId: id, source: "strafsenat",
                startsAt: verdict.startsAt ?? initial?.issuedAt ?? decision.issuedAt,
                endsAt: verdict.endsAt, matchCount: verdict.matchCount,
                teamId: verdict.matchCount == nil ? nil : subject.teamId, leagueId: competition,
                cancelledAt: cancelled ? effective.issuedAt : nil, matchIds: verdict.matchIds), version: review.version)
            try await store.synchronize(playerId: subject.playerId)
        }
    }

    func syncSuspensions(_ id: UUID) async throws {
        guard let review = try await review(id), review.suspensionPending else { return }
        try await projectSuspensions(id, review: review)
        // If more decisions were issued during the sync, leave their recovery flag set.
        _ = try await set(Strafsenat.schema, where: ["_id": id.uuidString, "review.version": review.version], changes: [
            "$set": ["review.suspensionPending": false] as Document, "$inc": ["review.version": 1] as Document
        ])
    }

    func closeExpiredReplies(at now: Date = Date(), logger: Logger) async throws {
        struct Pending: Decodable {
            let id: UUID
            enum CodingKeys: String, CodingKey { case id = "_id" }
        }
        struct AlreadyHandled: Error {}
        let expired = try await collection(Strafsenat.schema).find([
            "offen": true,
            "review.subjects": ["$elemMatch": [
                "$or": [["replyBy": ["$lte": now] as Document] as Document, ["personalFine": true] as Document],
                "final": Null(), "provisional": ["$ne": Null()] as Document
            ] as Document] as Document
        ], as: Pending.self).allResults().get()

        for item in expired {
            do {
                try await change(item.id) { review in
                    var changed = false
                    for index in review.subjects.indices {
                        let subject = review.subjects[index]
                        guard subject.final == nil,
                              let provisional = subject.provisional else { continue }
                        // Older departures marked the fine personal but left the case open.
                        if subject.personalFine == true {
                            review.subjects[index].closeOnDeparture(at: now, actor: provisional.authorId)
                            if provisional.verdict.kind == .suspension { review.suspensionPending = true }
                            changed = true
                            continue
                        }
                        guard let deadline = subject.replyBy, deadline <= now else { continue }
                        review.subjects[index].assessFine(provisional.verdict, at: now)
                        review.subjects[index].final = .init(verdict: provisional.verdict, issuedAt: now,
                            authorId: provisional.authorId, competitionId: provisional.competitionId)
                        review.subjects[index].closedOnReplyExpiryAt = now
                        if provisional.verdict.kind == .suspension { review.suspensionPending = true }
                        changed = true
                    }
                    guard changed else { throw AlreadyHandled() }
                }
                try await syncSuspensions(item.id)
                try await syncFines(item.id)
            } catch is AlreadyHandled {
                continue
            } catch {
                logger.error("Could not close expired disciplinary decisions", metadata: [
                    "caseID": .string(item.id.uuidString), "error": .string(String(describing: error))
                ])
            }
        }
    }

    func recoverSuspensions() async throws {
        struct Pending: Decodable {
            let id: UUID
            enum CodingKeys: String, CodingKey { case id = "_id" }
        }
        let pending = try await collection(Strafsenat.schema)
            .find(["review.suspensionPending": true], as: Pending.self).allResults().get()
        for item in pending { try await syncSuspensions(item.id) }
    }
}
