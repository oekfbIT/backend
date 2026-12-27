import Fluent
import MongoKitten
import Vapor

extension PlayerAccounts {
    // A SID alone is not proof of identity. Historical imports contain collisions.
    static func registrations(_ player: Player, on db: Database) async throws -> [Player] {
        guard let identity = player.playerIdentityID else { return [player] }
        let siblings = try await Player.query(on: db).filter(\.$playerIdentityID == identity)
            .filter(\.$sid == player.sid).filter(\.$id != player.requireID()).sort(\.$id).all()
        return [player] + siblings
    }

    static func unusedSID(on db: Database) async throws -> String {
        for _ in 0..<32 {
            let sid = String(Int.random(in: 100000...999999))
            if try await Player.query(on: db).filter(\.$sid == sid).first() == nil { return sid }
        }
        throw Abort(.conflict)
    }

    // Existing links (including incomplete registrations) retain their original
    // primary key. New invitations across clubs must contend for the same row.
    static func accountID(_ player: Player, on db: Database) async throws -> UUID {
        let group = try await registrations(player, on: db)
        let ids = try group.map { try $0.requireID() }.sorted { $0.uuidString < $1.uuidString }
        let rows = try await DisciplineService(db: db).collection(links)
            .find(["_id": ["$in": ids.map(\.uuidString)] as Document]).limit(2).allResults().get()
        guard rows.count <= 1 else { throw Abort(.conflict, reason: "Mehrere Konten. Bitte den Verband kontaktieren.") }
        if let key = rows.first?["_id"] as? String, let id = UUID(uuidString: key) { return id }
        if let identity = player.playerIdentityID, ids.contains(identity) { return identity }
        return ids[0]
    }

    static func requireUniqueLogin(_ player: Player, reviewed: Bool = false, on db: Database) async throws {
        let sid = player.sid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else { throw Abort(.conflict, reason: "SID fehlt.") }
        let ids = try await Player.query(on: db).filter(\.$sid == sid).all(\.$id)
        let verified = try await registrations(player, on: db)
        let unrelated = Set(ids).subtracting(verified.compactMap(\.id))
        guard !unrelated.isEmpty else { return }
        // Recovery staff can approve one exact record in a legacy collision.
        // Never grant access to another holder of that SID.
        guard reviewed, try await DisciplineService(db: db).collection(links)
            .findOne(["_id": ["$in": unrelated.map(\.uuidString)] as Document]).get() == nil else {
            throw Abort(.conflict, reason: "SID mehrfach vergeben. Bitte die Zuordnung vom Verband prüfen lassen.")
        }
    }

    static func saveCopy(_ copy: Player, from source: Player, on db: Database) async throws {
        guard !source.isFrozen else { throw Abort(.conflict) }
        if copy.sid == source.sid {
            let group = try await registrations(source, on: db)
            let teamIDs = group.filter { !$0.isFrozen }.compactMap { $0.$team.id }
            guard let target = try await Team.find(copy.$team.id, on: db), let league = target.$league.id,
                  !teamIDs.isEmpty, !teamIDs.contains(try target.requireID()),
                  try await Team.query(on: db).filter(\.$id ~~ teamIDs).filter(\.$league.$id == league).first() == nil
            else { throw Abort(.conflict, reason: "Pro Liga ist nur eine Mannschaft möglich.") }
            if source.playerIdentityID == nil {
                source.playerIdentityID = try source.requireID()
                try await source.update(on: db)
            }
            copy.playerIdentityID = source.playerIdentityID
        } else {
            try await requireNewSID(copy.sid, on: db)
        }
        copy.teamJoinedAt = Date()
        try await ClubMembership.create(copy, on: db)
    }

    static func requireNewSID(_ sid: String, on db: Database) async throws {
        guard !sid.isEmpty, try await Player.query(on: db).filter(\.$sid == sid).first() == nil else {
            throw Abort(.conflict, reason: "SID bereits vergeben. Für eine weitere Liga bitte den Spieler kopieren.")
        }
    }

    static func clearUpcoming(_ player: Player, on db: Database) async throws {
        guard let teamID = player.$team.id else { return }
        let id = try player.requireID()
        let matches = try DisciplineService(db: db).collection(Match.schema)
        for (teamKey, side) in [("homeTeam", "homeBlanket"), ("awayTeam", "awayBlanket")] {
            let filter: Document = [teamKey: teamID.uuidString, "status": GameStatus.pending.rawValue,
                "details.date": ["$gt": Date()] as Document, "\(side).players.id": id.uuidString]
            let reply = try await matches.updateMany(where: filter,
                to: ["$pull": ["\(side).players": ["id": id.uuidString] as Document] as Document]).get()
            try MongoCommentaryStore.check(reply)
        }
        if let team = try await Team.find(teamID, on: db), team.captain.flatMap(UUID.init(uuidString:)) == id {
            team.captain = nil
            try await team.update(on: db)
        }
    }

    static func freezeOthers(_ player: Player, on db: Database) async throws {
        let target = try player.requireID()
        for other in try await registrations(player, on: db) where other.id != target && other.frozenHistoryTargetID != target {
            if !other.isFrozen {
                try await clearUpcoming(other, on: db)
                let id = try other.requireID()
                let requests = try await Transfer.query(on: db).filter(\.$player == id).filter(\.$status == .warten).all()
                for request in requests {
                    try await SeasonTransfers.releasePendingReservation(for: request, on: db)
                    request.status = .abgelaufen
                    try await request.update(on: db)
                }
                try await Recruiting.expirePending(for: id, on: db)
            }
            other.frozenHistoryTargetID = target
            try await other.update(on: db)
        }
    }

    static func rosterAccounts(_ roster: [Player], on db: Database) async throws -> [UUID: UUID] {
        let identities = Set(roster.compactMap(\.playerIdentityID))
        let siblings = identities.isEmpty ? [] : try await Player.query(on: db)
            .filter(\.$playerIdentityID ~~ identities.map(Optional.some)).all()
        let ids = Set((roster + siblings).compactMap { $0.id?.uuidString })
        let rows = try await DisciplineService(db: db).collection(links)
            .find(["_id": ["$in": Array(ids)] as Document]).allResults().get()
        var owners: [UUID: UUID] = [:]
        for row in rows {
            guard let key = row["_id"] as? String, let id = UUID(uuidString: key),
                  let user = row["userId"] as? String else { continue }
            owners[id] = UUID(uuidString: user)
        }
        for player in roster {
            guard let identity = player.playerIdentityID, let id = player.id else { continue }
            let users = Set(siblings.filter { $0.playerIdentityID == identity && $0.sid == player.sid }
                .compactMap { $0.id.flatMap { owners[$0] } })
            if users.count == 1 { owners[id] = users.first }
        }
        let idsInRoster = Set(roster.compactMap(\.id))
        return owners.filter { idsInRoster.contains($0.key) }
    }

    static func teamPlayer(_ req: Request, teamID: UUID) async throws -> Player {
        let (_, player) = try await owner(req)
        let group = try await registrations(player, on: req.db)
        guard let selected = group.first(where: { !$0.isFrozen && $0.$team.id == teamID }) else {
            throw Abort(.forbidden)
        }
        return selected
    }

    struct Membership: Content {
        let id: UUID
        let team: Club?
        let league: String?
        let frozen: Bool
    }

    static func memberships(_ player: Player, on db: Database) async throws -> [Membership] {
        let group = try await registrations(player, on: db)
        guard group.count > 1 else { return [] }
        let ids = group.compactMap { $0.$team.id }
        let teams = try await Team.query(on: db).filter(\.$id ~~ ids).with(\.$league).all()
        return try group.map { registration in
            let team = teams.first { $0.id == registration.$team.id }
            return try Membership(id: registration.requireID(), team: team.map(Club.init),
                                  league: team?.league?.name, frozen: registration.isFrozen)
        }
    }

    struct RegistrationSeason: Content {
        struct FixtureID: Content { let id: UUID }
        let seasonName: String
        let leagueName: String?
        let matches: [FixtureID]
    }

    struct RegistrationStats: Content {
        var matches: [RegistrationSeason]?
        let id: UUID
        let stats: PlayerStats
        let seasonStats: PlayerStats
        let events: [AppModels.AppMatchEvent]
        let currentSeasonMatchIds: [UUID]
    }

    @Sendable static func registrationStats(_ req: Request) async throws -> RegistrationStats {
        let id = try req.parameters.require("id", as: UUID.self)
        let (_, owner) = try await owner(req)
        guard let player = try await registrations(owner, on: req.db).first(where: { $0.id == id })
        else { throw Abort(.forbidden) }
        let league = try await player.$team.get(on: req.db)?.$league.id
        let snapshot = try await PlayerStatisticsService.load(playerIDs: [id], on: req.db).get()
        let stats = snapshot.stats(for: id, activeLeagueID: league)
        let current = snapshot.matches.filter {
            $0.season?.primary == true && (league == nil || $0.season?.$league.id == league)
        }
        let seasons = Dictionary(grouping: snapshot.matches, by: { $0.season?.id })
            .compactMap { _, fixtures -> RegistrationSeason? in
                guard let season = fixtures.first?.season else { return nil }
                return RegistrationSeason(seasonName: season.name, leagueName: season.league?.name,
                    matches: fixtures.compactMap(\.id).map { RegistrationSeason.FixtureID(id: $0) })
            }
        return try await RegistrationStats(matches: seasons, id: id, stats: stats.all, seasonStats: stats.season,
            events: MatchEvent.toAppMatchEvents(snapshot.events, on: req), currentSeasonMatchIds: current.compactMap(\.id))
    }
}
