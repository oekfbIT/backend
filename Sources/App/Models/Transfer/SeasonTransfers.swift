import Fluent
import Vapor

struct TransferRequest: Content {
    let team: UUID
    let player: UUID
}

// The primary key reserves a player's place in a season even when two requests
// arrive before either transaction can see the other's transfer.
final class SeasonTransferReservation: Model {
    static let schema = "season_transfer_reservations"

    @ID(custom: .id, generatedBy: .user) var id: String?
    @Field(key: "transferID") var transferID: UUID

    init() {}

    init(seasonID: UUID, playerID: UUID, transferID: UUID) {
        id = Self.key(seasonID: seasonID, playerID: playerID)
        self.transferID = transferID
    }

    static func pendingKey(playerID: UUID) -> String {
        "pending:\(playerID)"
    }

    static func key(seasonID: UUID, playerID: UUID) -> String {
        "\(seasonID):\(playerID)"
    }
}

struct SeasonTransferRulesMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(SeasonTransferReservation.schema)
            .field(.id, .string, .identifier(auto: false))
            .field("transferID", .uuid, .required)
            .unique(on: "transferID")
            .create()
        try await database.schema(Transfer.schema).field("seasonID", .uuid).update()
        try await database.schema(Season.schema)
            .field("transferOpen", .bool)
            .field("yellowCardSuspensionEnabled", .bool)
            .update()

        try await database.schema(Player.schema)
            .field("yellowCardSuspensionSeasonID", .uuid)
            .field("yellowCardSuspensionUntil", .datetime)
            .update()

        let wasOpen = try await TransferSettings.query(on: database).first()?.isTransferOpen ?? false
        try await Season.query(on: database)
            .filter(\.$primary == true)
            .filter(\.$transferOpen == nil)
            .set(\.$transferOpen, to: wasOpen)
            .update()

        // Assign legacy records once so future primary-season switches cannot
        // reinterpret an old pending request as a request for the new season.
        for season in try await SeasonTransfers.activeSeasons(on: database).all() {
            try await season.syncDateRange(on: database)
            guard let leagueID = season.$league.id, let start = season.startDate else { continue }
            let previousEnd = try await Season.query(on: database)
                .filter(\.$league.$id == leagueID)
                .filter(\.$endDate < start)
                .sort(\.$endDate, .descending)
                .first()?.endDate
            let teamIDs = try await SeasonTransfers.teamIDs(in: season, on: database)
            guard !teamIDs.isEmpty else { continue }

            let history = Transfer.query(on: database)
                .filter(\.$seasonID == nil)
                .filter(\.$team ~~ Array(teamIDs))
                .filter(\.$origin ~~ Array(teamIDs))
            if let previousEnd {
                history.filter(\.$created > previousEnd)
            } else {
                history.filter(\.$created >= start)
            }
            try await history.set(\.$seasonID, to: season.requireID()).update()
        }
    }

    func revert(on database: Database) async throws {
        try await database.schema(SeasonTransferReservation.schema).delete()
    }
}

struct AdminTransferOverrideMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(Transfer.schema).field("adminOverride", .bool).update()
    }

    func revert(on database: Database) async throws {
        try await database.schema(Transfer.schema).deleteField("adminOverride").update()
    }
}

enum SeasonTransfers {
    static let legacyOptionsLimit = 200
    static let optionsPageSize = 50

    enum MarketSort: String, Codable {
        case name, firstName, firstNameDesc, lastName, lastNameDesc, goals, appearances

        func orderedNames(_ candidates: [(UUID, String)]) -> [UUID] {
            let surname = self == .lastName || self == .lastNameDesc
            let descending = self == .firstNameDesc || self == .lastNameDesc
            let locale = Locale(identifier: "de_AT")
            let keys = candidates.map { id, name -> (UUID, String) in
                let words = name.split(whereSeparator: { $0.isWhitespace })
                let word = (surname ? words.last : words.first) ?? ""
                return (id, String(word).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale))
            }
            return keys.sorted { descending ? $0.1 > $1.1 : $0.1 < $1.1 }.map { $0.0 }
        }
    }

    private static func currentProfiles(on db: Database) async throws -> [UUID: UUID] {
        // Historic events can still point at an earlier linked player profile.
        let profiles = try await Player.query(on: db).filter(\.$frozenHistoryTargetID != nil)
            .field(\.$id).field(\.$frozenHistoryTargetID).all()
        var current: [UUID: UUID] = [:]
        for profile in profiles {
            if let id = profile.id { current[id] = profile.frozenHistoryTargetID }
        }
        return current
    }

    static func lineupAppearances(leagueID: UUID?, on db: Database) async throws -> [UUID: Int] {
        let matches = Match.query(on: db).filter(\.$status !~ [.pending, .cancelled])
        if let leagueID {
            let seasons = try await Season.query(on: db).filter(\.$league.$id == leagueID).all(\.$id)
            guard !seasons.isEmpty else { return [:] }
            matches.filter(\.$season.$id ~~ seasons)
        }
        let current = try await currentProfiles(on: db)
        var counts: [UUID: Int] = [:]
        // Keep only a batch of lineups in memory, never load events or related teams.
        let batchSize = 500
        var cursor: UUID?
        while true {
            let batch = matches.copy().field(\.$id).field(\.$homeBlanket).field(\.$awayBlanket)
            if let cursor { batch.filter(\.$id > cursor) }
            let rows = try await batch.sort(\.$id).limit(batchSize).all()
            for match in rows {
                let roster = (match.homeBlanket?.players ?? []) + (match.awayBlanket?.players ?? [])
                let ids = Set(roster.map { current[$0.id] ?? $0.id })
                for id in ids { counts[id, default: 0] += 1 }
            }
            guard rows.count == batchSize, let last = rows.last else { break }
            cursor = try last.requireID()
        }
        return counts
    }

    static func allTimeGoals(leagueID: UUID?, on db: Database) async throws -> [UUID: Int] {
        let query = Season.query(on: db)
        if let leagueID { query.filter(\.$league.$id == leagueID) }
        let seasons = try await query.all(\.$id)
        guard !seasons.isEmpty else { return [:] }
        let matches = try await Match.query(on: db).filter(\.$season.$id ~~ seasons)
            .filter(\.$status != .pending).filter(\.$status != .cancelled).all(\.$id).compactMap { $0 }
        guard !matches.isEmpty else { return [:] }

        let current = try await currentProfiles(on: db)
        var counts: [UUID: Int] = [:]
        let batchSize = 2000
        for offset in stride(from: 0, to: matches.count, by: batchSize) {
            let batch = Array(matches.dropFirst(offset).prefix(batchSize))
            let scorers = try await MatchEvent.query(on: db)
                .filter(\.$match.$id ~~ batch).filter(\.$type == .goal)
                .filter(\.$ownGoal != true).all(\.$player.$id)
            for case let id? in scorers { counts[current[id] ?? id, default: 0] += 1 }
        }
        return counts
    }

    // Input is already ordered by name and ID. Stable sorting preserves both tie breakers.
    static func rankedIDs(_ ids: [UUID], goals: [UUID: Int], after: UUID?, limit: Int) throws -> [UUID] {
        let ranked = ids.sorted { goals[$0, default: 0] > goals[$1, default: 0] }
        return try pageIDs(ranked, after: after, limit: limit)
    }

    static func pageIDs(_ ranked: [UUID], after: UUID?, limit: Int) throws -> [UUID] {
        guard let after else { return Array(ranked.prefix(limit)) }
        guard let index = ranked.firstIndex(of: after) else { throw Abort(.badRequest, reason: "Bitte Suche neu starten.") }
        return Array(ranked.dropFirst(index + 1).prefix(limit))
    }

    struct OptionsCursor: Content {
        let name: String
        let id: UUID
    }

    static func activeSeasons(on db: Database) -> QueryBuilder<Season> {
        Season.query(on: db).filter(\.$primary == true).filter(\.$league.$id != nil)
    }

    static func isOpen(on db: Database) async throws -> Bool {
        try await TransferSettings.query(on: db).first()?.isTransferOpen ?? false
    }

    static func setOpen(_ open: Bool, on db: Database) async throws {
        let settings = try await TransferSettings.query(on: db).first() ?? TransferSettings(
            isTransferOpen: false, fromDate: "", to: "", name: nil, created: nil, minAppVersion: ""
        )
        if open && (!settings.isTransferOpen || settings.transferWindowOpenedAt == nil) {
            settings.transferWindowOpenedAt = Date()
        }
        if !open { settings.transferWindowOpenedAt = nil }
        settings.isTransferOpen = open
        try await settings.save(on: db)
    }

    static func canRecruit(for team: Team, on db: Database) async throws -> Bool {
        if try await isOpen(on: db) { return true }
        return try await !options(for: team, limit: 1, on: db).isEmpty
    }

    static func primarySeason(for team: Team, on db: Database) async throws -> Season? {
        guard let leagueID = team.$league.id else { return nil }
        return try await activeSeasons(on: db).filter(\.$league.$id == leagueID).first()
    }

    static func teamIDs(in season: Season, on db: Database) async throws -> Set<UUID> {
        guard let leagueID = season.$league.id else { return [] }
        let ids = try await Team.query(on: db).filter(\.$league.$id == leagueID).all(\.$id)
        return Set(ids.compactMap { $0 })
    }

    private static let eligibleStatuses: [PlayerEligibility] = [.Gesperrt, .Spielberechtigt]

    private static func unavailableTransfers(at date: Date, on db: Database) -> QueryBuilder<Transfer> {
        let season = TransferCalendar.season(containing: date)
        return Transfer.query(on: db).group(.or) { unavailable in
            unavailable.filter(\.$status == .warten)
            unavailable.group(.and) { completed in
                completed.filter(\.$status == .angenommen)
                completed.group(.or) { dates in
                    dates.group(.and) { actual in
                        actual.filter(\.$completedAt >= season.start)
                        actual.filter(\.$completedAt < season.end)
                    }
                    dates.group(.and) { legacy in
                        legacy.filter(\.$completedAt == nil)
                        legacy.group(.or) {
                            $0.filter(\.$created == nil)
                            $0.group(.and) {
                                $0.filter(\.$created >= season.start)
                                $0.filter(\.$created < season.end)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func transferIDs(_ player: Player, on db: Database) async throws -> [UUID] {
        let linked = try await PlayerAccounts.registrations(player, on: db).compactMap(\.id)
        let history = try await PlayerStatisticsService.profileHistoryIDs(for: player.requireID(), on: db).get()
        return Array(Set(linked + history))
    }

    static func profileStatus(for player: Player, windowOpen: Bool, on db: Database) async throws -> (used: Bool, transferable: Bool) {
        let now = Date()
        let ids = try await transferIDs(player, on: db)
        let blocking = try await unavailableTransfers(at: now, on: db).filter(\.$player ~~ ids).all()
        let used = blocking.contains { $0.status == .angenommen }
        guard blocking.isEmpty, !player.isFrozen, eligibleStatuses.contains(player.eligibility),
              player.$team.id != nil || player.lastDepartureID != nil || player.poolRegistration == true
        else { return (used, false) }
        if windowOpen { return (false, true) }
        if player.$team.id == nil && player.lastDepartureID != nil { return (false, false) }
        let recent = try await recentParticipants(at: now, on: db)
        return (false, recent.isDisjoint(with: ids))
    }

    private static func includingCurrentProfiles(_ ids: Set<UUID>, on db: Database) async throws -> Set<UUID> {
        guard !ids.isEmpty else { return ids }
        let targets = try await Player.query(on: db)
            .filter(\.$id ~~ Array(ids)).filter(\.$frozenHistoryTargetID != nil)
            .all(\.$frozenHistoryTargetID)
        let current = ids.union(targets.compactMap { $0 })
        // Legacy players may have no identity field. Fluent's single-field all() force-unwraps missing values.
        let identities = try await Player.query(on: db).filter(\.$id ~~ Array(current))
            .field(\.$playerIdentityID).all().compactMap(\.playerIdentityID)
        guard !identities.isEmpty else { return current }
        let related = try await Player.query(on: db).filter(\.$playerIdentityID ~~ identities.map(Optional.some)).all(\.$id)
        return current.union(related.compactMap { $0 })
    }

    static func options(
        for target: Team, after: OptionsCursor? = nil, limit: Int = legacyOptionsLimit, search: String = "",
        includeDeparted: Bool = false, leagueID: UUID? = nil, withoutTeam: Bool? = nil,
        eligibility: PlayerEligibility? = nil, nationality: String? = nil,
        sort: MarketSort = .name, goals: [UUID: Int] = [:], minimumGoals: Int? = nil,
        appearances: [UUID: Int] = [:], minimumAppearances: Int? = nil,
        on db: Database
    ) async throws -> [Player] {
        let open = try await isOpen(on: db)
        if withoutTeam == true && leagueID != nil { return [] }
        let now = Date()
        let targetID = try target.requireID()
        let unavailable = try await unavailableTransfers(at: now, on: db).all(\.$player)
        let recent = try await open ? [] : recentParticipants(at: now, on: db)
        let used = try await includingCurrentProfiles(Set(unavailable).union(recent), on: db)
        let players = Player.query(on: db)
        let includeUnassigned = includeDeparted && open
        let marketTeamID: UUID?
        if withoutTeam != nil || leagueID != nil {
            let marketTeams = try await Team.query(on: db)
                .filter(\.$teamName ~~ #"(?i)^\s*(?:ÖKFB|OEKFB)[\s–-]*Transfer[\s–-]*Marke?t\s*$"#)
                .limit(2).all(\.$id).compactMap { $0 }
            guard marketTeams.count <= 1 else {
                throw Abort(.conflict, reason: "Das ÖKFB-Transfermarktteam ist nicht eindeutig.")
            }
            marketTeamID = marketTeams.first
        } else {
            marketTeamID = nil
        }
        if withoutTeam == true {
            let marketRoster = marketTeamID.flatMap { $0 == targetID ? nil : $0 }
            guard marketRoster != nil || includeUnassigned else { return [] }
            players.group(.or) { candidates in
                if let marketRoster { candidates.filter(\.$team.$id == marketRoster) }
                if includeUnassigned {
                    candidates.group(.and) {
                        $0.filter(\.$team.$id == nil)
                        $0.group(.or) {
                            $0.filter(\.$lastDepartureID != nil).filter(\.$poolRegistration == true)
                        }
                    }
                }
            }
        } else if let leagueID {
            let teams = Team.query(on: db).filter(\.$league.$id == leagueID).filter(\.$id != targetID)
            if let marketTeamID { teams.filter(\.$id != marketTeamID) }
            let teamIDs = try await teams.all(\.$id).compactMap { $0 }
            guard !teamIDs.isEmpty else { return [] }
            players.filter(\.$team.$id ~~ teamIDs)
        } else if includeUnassigned && withoutTeam != false {
            players.group(.or) { candidates in
                candidates.group(.and) {
                    $0.filter(\.$team.$id != nil)
                    $0.filter(\.$team.$id != targetID)
                }
                candidates.group(.and) {
                    $0.filter(\.$team.$id == nil)
                    $0.group(.or) {
                        $0.filter(\.$lastDepartureID != nil).filter(\.$poolRegistration == true)
                    }
                }
            }
        } else {
            players.filter(\.$team.$id != nil).filter(\.$team.$id != targetID)
            if let marketTeamID { players.filter(\.$team.$id != marketTeamID) }
        }
        players.filter(\.$eligibility ~~ eligibleStatuses).filter(\.$frozenHistoryTargetID == nil)
        for entry in try await ClubMembership.teams(targetID, on: db) where entry.id != targetID {
            let excluded = try entry.requireID()
            players.filter(\.$team.$id != excluded)
        }
        if let eligibility { players.filter(\.$eligibility == eligibility) }
        if let nationality { players.filter(\.$nationality == nationality) }
        if !used.isEmpty {
            players.filter(\.$id !~ Array(used))
        }
        if !search.isEmpty {
            let pattern = "(?i)" + NSRegularExpression.escapedPattern(for: search)
            players.group(.or) { group in
                group.filter(\.$name ~~ pattern)
                group.filter(\.$sid ~~ pattern)
                group.filter(\.$number ~~ pattern)
                group.filter(\.$nationality ~~ pattern)
            }
        }
        if let minimumGoals {
            let ids = goals.compactMap { $0.value >= minimumGoals ? $0.key : nil }
            guard !ids.isEmpty else { return [] }
            players.filter(\.$id ~~ ids)
        }
        if let minimumAppearances {
            let ids = appearances.compactMap { $0.value >= minimumAppearances ? $0.key : nil }
            guard !ids.isEmpty else { return [] }
            players.filter(\.$id ~~ ids)
        }
        if sort != .name {
            // Use the full name and ID as stable tie breakers before paging.
            let candidates = players.copy().sort(\.$name).sort(\.$id)
            let page: [UUID]
            if sort == .goals || sort == .appearances {
                let ids = try await candidates.all(\.$id).compactMap { $0 }
                page = try rankedIDs(ids, goals: sort == .appearances ? appearances : goals, after: after?.id, limit: limit)
            } else {
                let names = try await candidates.field(\.$id).field(\.$name).all()
                let ordered = sort.orderedNames(try names.map { (try $0.requireID(), $0.name) })
                page = try pageIDs(ordered, after: after?.id, limit: limit)
            }
            guard !page.isEmpty else { return [] }
            let rows = try await players.filter(\.$id ~~ page).all()
            let byID = Dictionary(uniqueKeysWithValues: try rows.map { (try $0.requireID(), $0) })
            return page.compactMap { byID[$0] }
        }
        if let after {
            players.group(.or) { group in
                group.filter(\.$name > after.name)
                group.group(.and) { sameName in
                    sameName.filter(\.$name == after.name)
                    sameName.filter(\.$id > after.id)
                }
            }
        }
        return try await players.sort(\.$name)
            .sort(\.$id).limit(limit).all()
    }

    static func search(_ players: [Player], on db: Database) async throws -> [Player] {
        let now = Date()
        let candidates = players.filter { !$0.isFrozen && $0.$team.id != nil && eligibleStatuses.contains($0.eligibility) }
        let ids = candidates.compactMap(\.id)
        guard !ids.isEmpty else { return [] }
        let unavailable = try await unavailableTransfers(at: now, on: db).all(\.$player)
        let recent = try await isOpen(on: db) ? [] : recentParticipants(at: now, on: db)
        let used = try await includingCurrentProfiles(Set(unavailable).union(recent), on: db)
        return candidates.filter { $0.id.map { !used.contains($0) } ?? false }
    }

    private static func recentParticipants(at date: Date, on db: Database) async throws -> Set<UUID> {
        let cutoff = TransferCalendar.calendar.date(byAdding: .month, value: -6, to: date) ?? date
        let matches = try await Match.query(on: db)
            .filter(["details", "date"], .greaterThan, cutoff)
            .filter(["details", "date"], .lessThanOrEqual, date)
            .filter(\.$status !~ [.pending, .cancelled])
            .all()
        let matchIDs = matches.compactMap(\.id)
        var participants = Set(matches.flatMap {
            ($0.homeBlanket?.players ?? []).map(\.id) + ($0.awayBlanket?.players ?? []).map(\.id)
        })
        if !matchIDs.isEmpty {
            let events = try await MatchEvent.query(on: db).filter(\.$match.$id ~~ matchIDs).all()
            participants.formUnion(events.compactMap { $0.$player.id })
        }
        return participants
    }

    private static func requireWindow(for player: Player, at date: Date, departed: Bool = false, on db: Database) async throws {
        if try await isOpen(on: db) { return }
        if departed {
            throw Abort(.forbidden, reason: "Nach einem Vereinsaustritt ist ein Wechsel erst im nächsten offenen Transferfenster möglich.")
        }
        let profileIDs = try await transferIDs(player, on: db)
        guard try await recentParticipants(at: date, on: db).isDisjoint(with: profileIDs) else {
            throw Abort(.forbidden, reason: "Außerhalb der Transferzeit können nur freie Spieler wechseln.")
        }
    }

    static func create(playerID: UUID, targetID: UUID, req: Request, admin: Bool = false, database: Database? = nil, expectedOrigin: UUID? = nil, includeDeparted: Bool = false) async throws -> Transfer {
        let transfer = try await createTransfer(playerID: playerID, targetID: targetID, req: req, admin: admin, database: database,
                                 expectedOrigin: expectedOrigin, includeDeparted: includeDeparted, fromApplication: false)
        if admin && database == nil { await MembershipNotice.transfer(transfer, req: req) }
        return transfer
    }

    private static func createTransfer(playerID: UUID, targetID: UUID, req: Request, admin: Bool, database: Database?,
                                       expectedOrigin: UUID?, includeDeparted: Bool, fromApplication: Bool) async throws -> Transfer {
        try await (database ?? req.db).transaction { db in
            guard let player = try await Player.find(playerID, on: db),
                  let target = try await Team.find(targetID, on: db) else {
                throw Abort(.notFound, reason: "Spieler oder Mannschaft nicht gefunden.")
            }
            let originID = player.$team.id
            let origin: Team?
            if let originID { origin = try await Team.find(originID, on: db) }
            else { origin = nil }
            let departureID = includeDeparted && originID == nil ? player.lastDepartureID : nil
            guard origin != nil || departureID != nil || (includeDeparted && originID == nil && player.poolRegistration == true) else {
                throw Abort(.notFound, reason: "Spieler oder Mannschaft nicht gefunden.")
            }
            guard expectedOrigin == nil || expectedOrigin == originID else {
                throw Abort(.conflict, reason: "Der Spieler ist nicht mehr bei der ursprünglichen Mannschaft.")
            }
            guard originID != targetID, try await !PlayerAccounts.registrations(player, on: db).contains(where: { !$0.isFrozen && $0.$team.id == targetID }) else {
                throw Abort(.badRequest, reason: "Der Spieler ist bereits bei dieser Mannschaft.")
            }
            guard !player.isFrozen else { throw Abort(.conflict, reason: "Das Profil ist eingefroren.") }
            if !admin {
                try ApplicationAccess.authorize(team: target, req: req)
                guard eligibleStatuses.contains(player.eligibility) else {
                    throw Abort(.conflict, reason: "Der Spieler ist noch nicht für einen Transfer freigegeben.")
                }
            }

            let now = Date()
            let season = try await primarySeason(for: target, on: db)
            if fromApplication {
                guard try await isOpen(on: db) else { throw Abort(.forbidden, reason: "Das Transferfenster ist geschlossen.") }
            } else if !admin {
                try await requireWindow(for: player, at: now, departed: departureID != nil, on: db)
            }
            if admin {
                let pending = try await Transfer.query(on: db)
                    .filter(\.$player == playerID)
                    .filter(\.$status == .warten)
                    .all()
                for request in pending {
                    try await releasePendingReservation(for: request, on: db)
                    request.status = .abgelaufen
                    try await request.update(on: db)
                }
            } else {
                let profileIDs = try await transferIDs(player, on: db)
                let blockingTransfer = try await unavailableTransfers(at: now, on: db)
                    .filter(\.$player ~~ profileIDs).first()
                guard blockingTransfer == nil else {
                    throw Abort(.conflict, reason: "Für diesen Spieler ist bereits ein Transfer offen oder abgeschlossen.")
                }
            }

            let transferID = UUID()
            let transfer = Transfer(
                id: transferID, team: targetID, player: playerID,
                status: admin || fromApplication ? .angenommen : .warten, playerName: player.name,
                playerImage: player.image ?? "", teamName: target.teamName, teamImage: target.logo,
                origin: originID, originName: origin?.teamName ?? "Transfermarkt", originImage: origin?.logo
            )
            transfer.seasonID = season?.id
            transfer.departureID = departureID
            if admin {
                transfer.adminOverride = true
                transfer.completedAt = now
                let claim = TransferSeasonClaim(playerID: playerID, date: now, transferID: transferID)
                if try await TransferSeasonClaim.find(claim.id, on: db) == nil {
                    try await claim.create(on: db)
                }
            } else if fromApplication {
                transfer.completedAt = now
                try await TransferSeasonClaim(playerID: playerID, date: now, transferID: transferID).create(on: db)
            } else {
                let reservation = SeasonTransferReservation()
                reservation.id = SeasonTransferReservation.pendingKey(playerID: playerID)
                reservation.transferID = transferID
                try await reservation.create(on: db)
            }
            if admin || fromApplication { try await placeInDestinationSquad(player, for: transfer, on: db) }
            try await transfer.create(on: db)
            // When self-service is enabled, serialize requests with departures via the player document.
            if PlayerTransferRollout.enabled || includeDeparted { player.membershipRevision = UUID() }
            if admin || PlayerTransferRollout.enabled || includeDeparted { try await player.update(on: db) }
            if admin { try await Recruiting.expirePending(for: playerID, on: db) }
            return transfer
        }
    }

    static func request(playerID: UUID, targetID: UUID, req: Request, includeDeparted: Bool = false) async throws -> Transfer {
        let transfer = try await create(playerID: playerID, targetID: targetID, req: req, includeDeparted: includeDeparted)
        await AccountNotice.send(AccountNotice.player(playerID, req: req), title: "Neue Transferanfrage",
            body: "\(transfer.teamName) möchte dich in den Kader aufnehmen.",
            type: "transfer.request", path: "/player-account/Anfragen", req: req)
        do {
            if let email = try await Player.find(playerID, on: req.db)?.email, !email.isEmpty {
                try EmailController().sendTransferRequest(req: req, recipient: email, transfer: transfer)
                    .whenFailure { error in req.logger.warning("Failed to send transfer email: \(error)") }
            }
        } catch {
            req.logger.warning("Failed to send transfer email: \(error)")
        }
        return transfer
    }

    static func withdraw(id: UUID, req: Request) async throws {
        _ = try await respond(id: id, accept: false, req: req, authorizeDestination: true)
    }

    static func respond(
        id: UUID, accept: Bool, req: Request, fromEmail: Bool = false, playerOwnerID: UUID? = nil
    ) async throws -> Transfer {
        try await respond(id: id, accept: accept, req: req, fromEmail: fromEmail, authorizeDestination: false, playerOwnerID: playerOwnerID)
    }

    static func completeApplication(playerID: UUID, teamID: UUID, req: Request, on db: Database) async throws -> Transfer {
        try await createTransfer(playerID: playerID, targetID: teamID, req: req, admin: false, database: db,
                                 expectedOrigin: nil, includeDeparted: true, fromApplication: true)
    }

    private static func respond(
        id: UUID, accept: Bool, req: Request, fromEmail: Bool = false, authorizeDestination: Bool, playerOwnerID: UUID? = nil
    ) async throws -> Transfer {
        let result: Transfer = try await req.db.transaction { db in
            guard let transfer = try await Transfer.find(id, on: db) else { throw Abort(.notFound) }
            if !fromEmail {
                if let playerOwnerID {
                    guard transfer.player == playerOwnerID else { throw Abort(.forbidden) }
                } else if authorizeDestination {
                    guard let participant = try await Team.find(transfer.team, on: db) else { throw Abort(.forbidden) }
                    try ApplicationAccess.authorize(team: participant, req: req)
                } else {
                    guard try req.auth.require(User.self).type == .admin else {
                        throw Abort(.forbidden, reason: "Die Entscheidung über den Transfer liegt beim Spieler.")
                    }
                }
            }
            if fromEmail && !accept && transfer.status == .angenommen {
                return try await revoke(transfer, on: db)
            }
            guard transfer.status == .warten else {
                throw Abort(.conflict, reason: "Die Anfrage ist bereits abgeschlossen.")
            }

            if accept {
                guard let player = try await Player.find(transfer.player, on: db),
                      player.$team.id == transfer.origin,
                      let target = try await Team.find(transfer.team, on: db) else {
                    throw Abort(.conflict, reason: "Die Mannschaften des Transfers stimmen nicht mehr überein.")
                }
                if let originID = transfer.origin {
                    guard try await Team.find(originID, on: db) != nil else {
                        throw Abort(.conflict, reason: "Die Mannschaften des Transfers stimmen nicht mehr überein.")
                    }
                } else {
                    guard transfer.departureID == player.lastDepartureID, transfer.departureID != nil || player.poolRegistration == true else {
                        throw Abort(.conflict, reason: "Die Mannschaften des Transfers stimmen nicht mehr überein.")
                    }
                }
                let now = Date()
                try await requireWindow(for: player, at: now, departed: transfer.departureID != nil, on: db)
                guard !player.isFrozen, eligibleStatuses.contains(player.eligibility) else {
                    throw Abort(.conflict, reason: "Der Spieler ist noch nicht für einen Transfer freigegeben.")
                }
                let profileIDs = try await transferIDs(player, on: db)
                let acceptedTransfer = try await unavailableTransfers(at: now, on: db)
                    .filter(\.$status == .angenommen).filter(\.$player ~~ profileIDs).first()
                guard acceptedTransfer == nil else {
                    throw Abort(.conflict, reason: "Der Spieler wurde in dieser Saison bereits transferiert.")
                }
                let claim = TransferSeasonClaim(playerID: transfer.player, date: now, transferID: id)
                try await claim.create(on: db)
                try await releasePendingReservation(for: transfer, on: db)
                transfer.completedAt = now
                transfer.seasonID = try await primarySeason(for: target, on: db)?.id ?? transfer.seasonID
                try await placeInDestinationSquad(player, for: transfer, on: db)
                try await player.update(on: db)
                try await Recruiting.expirePending(for: transfer.player, on: db)
                transfer.status = .angenommen
            } else {
                try await releasePendingReservation(for: transfer, on: db)
                if let seasonID = transfer.seasonID,
                   let reservation = try await SeasonTransferReservation.find(
                    SeasonTransferReservation.key(seasonID: seasonID, playerID: transfer.player), on: db
                   ), reservation.transferID == id {
                    try await reservation.delete(on: db)
                }
                if authorizeDestination { transfer.withdrawn = true }
                transfer.status = .abgelehnt
            }
            try await transfer.update(on: db)
            return transfer
        }
        await MembershipNotice.transfer(result, req: req)
        return result
    }

    private static func placeInDestinationSquad(_ player: Player, for transfer: Transfer, on db: Database) async throws {
        let siblings = try await PlayerAccounts.registrations(player, on: db)
        guard !siblings.contains(where: { !$0.isFrozen && $0.$team.id == transfer.team }) else { throw ClubMembership.conflict }
        transfer.originRegistrations = siblings.filter { !$0.isFrozen && $0.id != player.id }.compactMap(\.id)
        try await PlayerAccounts.clearUpcoming(player, on: db)
        try await PlayerAccounts.freezeOthers(player, on: db)
        transfer.originBank = player.bank == true
        player.$team.id = transfer.team
        player.teamJoinedAt = transfer.completedAt
        player.bank = false
        player.isCaptain = false
        try await ClubMembership.complete(player, existing: [player], on: db)
    }

    static func canRevoke(_ transfer: Transfer, on db: Database) async throws -> Bool {
        guard transfer.status == .angenommen, let completedAt = transfer.completedAt,
              let settings = try await TransferSettings.query(on: db).first(),
              settings.isTransferOpen, let openedAt = settings.transferWindowOpenedAt else { return false }
        guard completedAt >= openedAt,
              let claim = try await TransferSeasonClaim.find(
                TransferSeasonClaim.key(playerID: transfer.player, date: completedAt), on: db
              ), claim.transferID == transfer.id,
              let player = try await Player.find(transfer.player, on: db), player.$team.id == transfer.team else {
            return false
        }
        let laterMove = try await Transfer.query(on: db)
            .filter(\.$player == transfer.player)
            .filter(\.$status == .angenommen)
            .filter(\.$completedAt > completedAt)
            .first()
        return laterMove == nil
    }

    private static func revoke(_ transfer: Transfer, on db: Database) async throws -> Transfer {
        guard try await canRevoke(transfer, on: db),
              let completedAt = transfer.completedAt,
              let player = try await Player.find(transfer.player, on: db), player.$team.id == transfer.team,
              let claim = try await TransferSeasonClaim.find(
                TransferSeasonClaim.key(playerID: transfer.player, date: completedAt), on: db
              ), claim.transferID == transfer.id else {
            throw Abort(.conflict, reason: "Dieser Transfer kann nicht mehr widerrufen werden.")
        }
        if let originID = transfer.origin {
            guard try await Team.find(originID, on: db) != nil else { throw Abort(.conflict, reason: "Dieser Transfer kann nicht mehr widerrufen werden.") }
        } else {
            guard transfer.departureID == player.lastDepartureID, transfer.departureID != nil || player.poolRegistration == true else {
                throw Abort(.conflict, reason: "Dieser Transfer kann nicht mehr widerrufen werden.")
            }
        }
        if let original = transfer.originRegistrations {
            guard !player.isFrozen else { throw ClubMembership.conflict }
            try await PlayerAccounts.clearUpcoming(player, on: db)
            try await PlayerAccounts.freezeOthers(player, on: db)
            for id in original {
                guard let sibling = try await Player.find(id, on: db), sibling.frozenHistoryTargetID == player.id,
                      sibling.playerIdentityID == player.playerIdentityID else { throw ClubMembership.conflict }
                sibling.frozenHistoryTargetID = nil
                try await sibling.update(on: db)
            }
        }
        try await claim.delete(on: db)
        player.$team.id = transfer.origin
        player.teamJoinedAt = transfer.origin == nil ? nil : Date()
        if let originBank = transfer.originBank { player.bank = originBank }
        try await player.update(on: db)
        transfer.status = .abgelehnt
        transfer.revokedAt = Date()
        try await transfer.update(on: db)
        return transfer
    }

    static func releasePendingReservation(for transfer: Transfer, on db: Database) async throws {
        let key = SeasonTransferReservation.pendingKey(playerID: transfer.player)
        if let reservation = try await SeasonTransferReservation.find(key, on: db),
           reservation.transferID == transfer.id {
            try await reservation.delete(on: db)
        }
    }
}
