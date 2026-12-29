import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor

struct SuspensionRecord: Content {
    static let collection = "player_suspensions"
    let id: String
    let playerId: UUID
    let caseId: UUID?
    let source: String
    let startsAt: Date?
    let endsAt: Date?
    var matchCount: Int? = nil
    var teamId: UUID? = nil
    var leagueId: UUID? = nil
    var remainingMatches: Int? = nil
    var cancelledAt: Date? = nil
    var reviewVersion: Int? = nil
    var matchIds: [UUID]? = nil

    enum CodingKeys: String, CodingKey {
        case id = "_id"
        case playerId, caseId, source, startsAt, endsAt, matchCount, teamId, leagueId, remainingMatches, cancelledAt, reviewVersion, matchIds
    }
}

struct DisciplinarySuspensions {
    let db: Database

    private func collection(_ name: String) throws -> MongoCollection {
        guard let mongo = db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }
        return mongo.raw[name]
    }

    func record(_ item: SuspensionRecord) async throws {
        let result = try await collection(SuspensionRecord.collection)
            .upsert(["$setOnInsert": try BSONEncoder().encode(item)], where: ["_id": item.id]).get()
        try MongoCommentaryStore.check(result)
    }

    func updateCaseRecord(_ item: SuspensionRecord, version: Int) async throws {
        let records = try collection(SuspensionRecord.collection)
        var item = item
        item.reviewVersion = version
        try await record(item)
        var fields = try BSONEncoder().encode(item)
        fields["_id"] = nil
        var cleared = Document()
        for key in ["endsAt", "matchCount", "teamId", "leagueId", "cancelledAt", "matchIds"] where fields[key] == nil {
            cleared[key] = ""
        }
        var update: Document = ["$set": fields]
        if !cleared.isEmpty { update["$unset"] = cleared }
        let result = try await records.updateOne(where: [
            "_id": item.id,
            "$or": [["reviewVersion": ["$exists": false] as Document] as Document,
                    ["reviewVersion": ["$lt": version] as Document] as Document]
        ], to: update).get()
        try MongoCommentaryStore.check(result)
    }

    func importLegacy(_ player: Player) async throws {
        let id = try player.requireID()
        guard player.blockdate != nil || player.eligibility == .Gesperrt && player.staffBlockdate == nil && player.staffMatchSuspended != true else { return }
        if let end = player.blockdate,
           try await collection(SuspensionRecord.collection).findOne([
                "playerId": id.uuidString, "endsAt": end,
                "source": ["$in": ["yellowCard", "redCard", "yellowRedCard"]] as Document
           ]).get() != nil {
            return
        }
        let suffix = player.blockdate.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "undated"
        try await record(.init(id: "legacy:\(id):\(suffix)", playerId: id, caseId: nil, source: "legacy",
                               startsAt: nil, endsAt: player.blockdate))
    }

    func registerAutomatic(_ player: Player, matchId: UUID, source: String, endsAt: Date) async throws {
        let id = try player.requireID()
        try await record(.init(id: "\(source):\(matchId):\(id)", playerId: id, caseId: nil,
                               source: source, startsAt: Date(), endsAt: endsAt))
        if player.eligibility == .Gesperrt, player.blockdate == nil,
           (player.staffBlockdate == nil && player.staffMatchSuspended != true) || player.staffOwnsEligibility != true { return }
        player.blockdate = max(player.blockdate ?? .distantPast, endsAt)
        player.eligibility = .Gesperrt
        try await player.update(on: db)
    }

    func publicHistoryRecords(leagueID: UUID, playerIDs: [UUID], caseIDs: [UUID], includeFormerMembers: Bool) async throws -> [SuspensionRecord] {
        var scopes: [Document] = [["playerId": ["$in": playerIDs.map(\.uuidString)] as Document]]
        if includeFormerMembers {
            scopes.append(["leagueId": leagueID.uuidString])
            scopes.append(["caseId": ["$in": caseIDs.map(\.uuidString)] as Document])
            // Old automatic records stored their source fixture in the record ID
            // rather than a league/team ID. Project only those whose origin is
            // in the requested public league.
            scopes.append(["source": ["$in": ["yellowCard", "redCard", "yellowRedCard"]] as Document])
        }
        return try await collection(SuspensionRecord.collection)
            .find(["cancelledAt": Null(), "$or": scopes], as: SuspensionRecord.self).allResults().get()
    }

    func history(for playerId: UUID) async throws -> [SuspensionRecord] {
        let records = try await collection(SuspensionRecord.collection)
            .find(["playerId": playerId.uuidString], as: SuspensionRecord.self)
            .sort(["startsAt": -1, "endsAt": -1]).allResults().get()
        var history: [SuspensionRecord] = []
        for var record in records {
            record.remainingMatches = try await remaining(for: record)
            history.append(record)
        }
        return history
    }

    func rosterHistoryRecords(playerIDs: [UUID]) async throws -> [SuspensionRecord] {
        guard !playerIDs.isEmpty else { return [] }
        return try await collection(SuspensionRecord.collection)
            .find(["playerId": ["$in": playerIDs.map(\.uuidString)] as Document,
                   "cancelledAt": Null()], as: SuspensionRecord.self).allResults().get()
    }

    func remaining(caseId: UUID, playerId: UUID) async throws -> Int? {
        let id = "case:\(caseId):\(playerId)"
        guard let record = try await collection(SuspensionRecord.collection)
            .findOne(["_id": id], as: SuspensionRecord.self).get() else { return nil }
        return try await remaining(for: record)
    }

    func synchronizeMatchPenalties(for match: Match) async throws {
        let records = try await collection(SuspensionRecord.collection).find([
            "source": "strafsenat", "matchCount": ["$gt": 0] as Document,
            "teamId": ["$in": [match.$homeTeam.id.uuidString, match.$awayTeam.id.uuidString]] as Document
        ], as: SuspensionRecord.self).allResults().get()
        for id in Set(records.map(\.playerId)) { try await synchronize(playerId: id) }
    }

    private func candidates(for ids: [UUID]?, at now: Date) async throws -> [SuspensionRecord] {
        var query: Document = [
            "source": "strafsenat", "cancelledAt": Null(), "startsAt": ["$lte": now] as Document,
            "$or": [["endsAt": ["$gt": now] as Document] as Document, ["matchCount": ["$gt": 0] as Document] as Document]
        ]
        if let ids { query["playerId"] = ["$in": ids.map(\.uuidString)] as Document }
        return try await collection(SuspensionRecord.collection).find(query, as: SuspensionRecord.self).allResults().get()
    }

    func remaining(for record: SuspensionRecord, at now: Date = Date()) async throws -> Int? {
        guard record.cancelledAt == nil, let count = record.matchCount else { return nil }
        if let ids = record.matchIds {
            let fixtures = try await Match.query(on: db).filter(\.$id ~~ ids).all()
            return fixtures.filter { ![.submitted, .done, .cancelled].contains($0.status) }.count
        }
        guard let team = record.teamId, let league = record.leagueId, let start = record.startsAt else { return count }
        let cutoff = min(now, Date())
        guard cutoff >= start else { return count }
        let seasons = try await Season.query(on: db).filter(\.$league.$id == league).all().compactMap(\.id)
        guard !seasons.isEmpty else { return count }
        let matches = try await Match.query(on: db)
            .filter(\.$season.$id ~~ seasons)
            .filter(\.$status ~~ [.submitted, .done])
            .group(.or) { query in
                query.filter(\.$homeTeam.$id == team)
                query.filter(\.$awayTeam.$id == team)
            }
            .group(.or) { query in
                query.filter(\.$firstHalfStartDate >= start)
                query.filter(Match.FieldKeys.date, .greaterThanOrEqual, start)
            }.all()
        let served = Set(matches.compactMap { match -> UUID? in
            guard let kickoff = match.firstHalfStartDate ?? match.details.date, kickoff >= start,
                  let end = match.secondHalfEndDate ?? match.reportSubmittedAt ?? match.details.date,
                  end <= cutoff else { return nil }
            return match.id
        })
        return max(0, count - served.count)
    }

    func active(for ids: [UUID], at now: Date = Date()) async throws -> [SuspensionRecord] {
        guard !ids.isEmpty else { return [] }
        var result: [SuspensionRecord] = []
        for var record in try await candidates(for: ids, at: now) {
            record.remainingMatches = try await remaining(for: record, at: now)
            if record.remainingMatches != 0 { result.append(record) }
        }
        return result
    }

    func playersBlocked(for fixture: UUID, at now: Date = Date()) async throws -> [UUID] {
        let records = try await collection(SuspensionRecord.collection).find([
            "source": "strafsenat", "cancelledAt": Null(), "startsAt": ["$lte": now] as Document,
            "matchIds": fixture.uuidString
        ], as: SuspensionRecord.self).allResults().get()
        return Array(Set(records.map(\.playerId)))
    }

    func playersBlockedForNextFixture(_ ids: [UUID], team: UUID) async throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        let now = Date()
        let selected = try await candidates(for: ids, at: now).filter { $0.matchIds != nil }
        guard !selected.isEmpty, let next = try await nextFixture(for: team, at: now)?.id else { return [] }
        return Set(selected.filter { $0.matchIds?.contains(next) == true }.map(\.playerId))
    }

    func nextFixture(for team: UUID, at now: Date = Date()) async throws -> Match? {
        try await Match.query(on: db)
            .filter(\.$status == .pending)
            .filter(Match.FieldKeys.date, .greaterThanOrEqual, now)
            .group(.or) { query in
                query.filter(\.$homeTeam.$id == team)
                query.filter(\.$awayTeam.$id == team)
            }.sort(Match.FieldKeys.date, .ascending).first()
    }

    func requireEligible(_ ids: [UUID], for match: Match, at date: Date) async throws {
        guard !ids.isEmpty else { return }
        try await PlayerDebtWallet(db: db).requireClear(ids)
        let legacyDate = date.addingTimeInterval(TimeInterval(
            TimeZone(identifier: "Europe/Vienna")?.secondsFromGMT(for: date) ?? 0
        ))
        let blockedPlayers = try await Player.query(on: db)
            .filter(\.$id ~~ ids)
            .filter(\.$eligibility == .Gesperrt)
            .all()
        if let blocked = blockedPlayers.first(where: { player in
            if let end = player.blockdate { return end > legacyDate }
            return player.staffOwnsEligibility != true
        }) {
            throw Abort(.forbidden, reason: "\(blocked.name) ist für dieses Spiel gesperrt.")
        }
        guard try await active(for: ids, at: date).allSatisfy({ record in
            guard let selected = record.matchIds, let id = match.id else { return false }
            return !selected.contains(id)
        }) else {
            throw Abort(.forbidden, reason: "Ein Spieler ist durch den Strafsenat gesperrt.")
        }
    }

    func synchronize(playerId: UUID, now: Date = Date()) async throws {
        let records = try await active(for: [playerId], at: now)
        let fixtures = records.contains { $0.matchIds == nil } ? nil : records.flatMap { $0.matchIds ?? [] }
        try await PendingLineups(db: db).remove(playerId, fixtures: fixtures)
        let end = records.compactMap(\.endsAt).max()
        let matchSuspended = records.contains { $0.matchCount != nil && $0.matchIds == nil }
        let players = try collection(Player.schema)
        let filter: Document = ["_id": playerId.uuidString]
        if end != nil || matchSuspended {
            let eligible: Document = ["_id": playerId.uuidString, "eligibility": PlayerEligibility.Spielberechtigt.rawValue]
            let projection: Document = ["staffBlockdate": end as Primitive? ?? Null(), "staffMatchSuspended": matchSuspended]
            var block = projection
            block["eligibility"] = PlayerEligibility.Gesperrt.rawValue
            block["staffOwnsEligibility"] = true
            try MongoCommentaryStore.check(try await players.updateOne(where: eligible, to: ["$set": block]).get())
            try MongoCommentaryStore.check(try await players.updateOne(where: filter, to: ["$set": projection]).get())
        } else {
            let releasable: Document = [
                "_id": playerId.uuidString, "eligibility": PlayerEligibility.Gesperrt.rawValue,
                "$or": [
                    ["staffOwnsEligibility": true, "blockdate": Null()] as Document,
                    ["blockdate": ["$lte": Date.viennaNow] as Document] as Document
                ]
            ]
            let clear: Document = ["staffBlockdate": "", "staffMatchSuspended": "", "staffOwnsEligibility": ""]
            try MongoCommentaryStore.check(try await players.updateOne(where: releasable, to: [
                "$set": ["eligibility": PlayerEligibility.Spielberechtigt.rawValue] as Document, "$unset": clear
            ]).get())
            try MongoCommentaryStore.check(try await players.updateOne(where: filter, to: ["$unset": clear]).get())
        }
    }

    func synchronizeAll() async throws {
        let now = Date()
        let current = try await candidates(for: nil, at: now)
        let projected = try await Player.query(on: db).group(.or) { query in
            query.filter(\.$staffBlockdate != nil)
            query.filter(\.$staffMatchSuspended == true)
        }.all()
        for id in Set(current.map(\.playerId) + projected.compactMap(\.id)) {
            try await synchronize(playerId: id, now: now)
        }
    }
}

struct DisciplinarySuspensionsMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        guard let mongo = database as? MongoDatabaseRepresentable else { return }
        let suspensions = mongo.raw[SuspensionRecord.collection]
        try await suspensions.createIndex(named: "player_suspension_history",
                                          keys: ["playerId": 1, "source": 1, "endsAt": 1]).get()
        try await suspensions.createIndex(named: "staff_suspension_schedule",
                                          keys: ["source": 1, "endsAt": 1, "startsAt": 1]).get()
        try await mongo.raw[Strafsenat.schema].createIndex(named: "disciplinary_team_inbox",
                                                          keys: ["review.subjects.teamId": 1, "created": -1]).get()
        try await mongo.raw[Strafsenat.schema].createIndex(named: "disciplinary_suspension_recovery",
                                                          keys: ["review.suspensionPending": 1]).get()
        let store = DisciplinarySuspensions(db: database)
        let legacy = try await Player.query(on: database).group(.or) {
            $0.filter(\.$blockdate != nil)
            $0.filter(\.$eligibility == .Gesperrt)
        }.all()
        for player in legacy { try await store.importLegacy(player) }
    }

    func revert(on database: Database) async throws {
        // Preserve suspension and migration history during rollback.
    }
}

/// Additive upgrade for databases where the original backfill has already run.
struct DisciplinaryPenaltiesMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        guard let mongo = database as? MongoDatabaseRepresentable else { return }
        try await mongo.raw[SuspensionRecord.collection].createIndex(named: "staff_match_suspensions",
            keys: ["source": 1, "matchCount": 1, "startsAt": 1]).get()
        try await mongo.raw[SuspensionRecord.collection].createIndex(named: "staff_match_suspensions_by_team",
            keys: ["teamId": 1, "source": 1, "matchCount": 1]).get()
        let store = DisciplinarySuspensions(db: database)
        let legacy = try await Player.query(on: database).group(.or) { query in
            query.filter(\.$blockdate != nil)
            query.filter(\.$eligibility == .Gesperrt)
        }.all()
        for player in legacy { try await store.importLegacy(player) }

        // Recreate a missing suspension from its recorded final decision. Existing
        // records, settlement data and the compatibility fields remain intact.
        struct ClosedDecision: Decodable {
            let id: UUID
            let review: DisciplinaryReview
            enum CodingKeys: String, CodingKey { case id = "_id"; case review }
        }
        let cases = try await mongo.raw[Strafsenat.schema]
            .find(["review.subjects.final.verdict.kind": "suspension"], as: ClosedDecision.self).allResults().get()
        for item in cases {
            for subject in item.review.subjects {
                guard let final = subject.final, final.verdict.kind == .suspension else { continue }
                try await store.record(.init(id: "case:\(item.id):\(subject.playerId)", playerId: subject.playerId,
                    caseId: item.id, source: "strafsenat", startsAt: final.verdict.startsAt ?? final.issuedAt,
                    endsAt: final.verdict.endsAt, matchCount: final.verdict.matchCount,
                    teamId: final.verdict.matchCount == nil ? nil : subject.teamId, leagueId: final.competitionId))
            }
        }
    }

    func revert(on database: Database) async throws {
        // Preserve the penalty and suspension records across an application rollback.
    }
}


struct InitialMatchSuspensionsMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        guard let mongo = database as? MongoDatabaseRepresentable else { return }
        struct Case: Decodable {
            let id: UUID
            let review: DisciplinaryReview
            enum CodingKeys: String, CodingKey { case id = "_id"; case review }
        }
        let service = DisciplineService(db: database)
        let cases = try await mongo.raw[Strafsenat.schema].find([
            "$or": [["review.subjects.provisional.verdict.matchCount": ["$gt": 0] as Document] as Document,
                    ["review.subjects.final.verdict.matchCount": ["$gt": 0] as Document] as Document]
        ], as: Case.self).allResults().get()
        for item in cases { try await service.projectSuspensions(item.id, review: item.review) }
    }

    func revert(on database: Database) async throws {}
}


struct FixtureSuspensionsMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        guard let mongo = database as? MongoDatabaseRepresentable else { return }
        try await mongo.raw[SuspensionRecord.collection].createIndex(named: "staff_selected_fixture",
            keys: ["matchIds": 1, "source": 1, "startsAt": 1]).get()
        try await mongo.raw[Strafsenat.schema].createIndex(named: "pending_disciplinary_replies",
            keys: ["offen": 1, "review.subjects.reply.receivedAt": 1]).get()
    }

    func revert(on database: Database) async throws {}
}
