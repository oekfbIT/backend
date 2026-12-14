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

    struct OptionsCursor: Content {
        let name: String
        let id: UUID
    }

    static func activeSeasons(on db: Database) -> QueryBuilder<Season> {
        Season.query(on: db).filter(\.$primary == true).filter(\.$league.$id != nil)
    }

    static func isOpen(on db: Database) async throws -> Bool {
        try await activeSeasons(on: db).filter(\.$transferOpen == true).first() != nil
    }

    static func setOpen(_ open: Bool, on db: Database) async throws {
        try await activeSeasons(on: db).set(\.$transferOpen, to: open).update()
    }

    static func primarySeason(for team: Team, on db: Database) async throws -> Season? {
        guard let leagueID = team.$league.id else { return nil }
        return try await activeSeasons(on: db).filter(\.$league.$id == leagueID).first()
    }

    static func season(for team: Team, on db: Database) async throws -> Season {
        guard let season = try await primarySeason(for: team, on: db) else {
            throw Abort(.conflict, reason: "Für diese Liga ist keine Hauptsaison festgelegt.")
        }
        return season
    }

    static func teamIDs(in season: Season, on db: Database) async throws -> Set<UUID> {
        guard let leagueID = season.$league.id else { return [] }
        let ids = try await Team.query(on: db).filter(\.$league.$id == leagueID).all(\.$id)
        return Set(ids.compactMap { $0 })
    }

    private static let eligibleStatuses: [PlayerEligibility] = [.Gesperrt, .Spielberechtigt]

    private static func activeSeasonIDs(on db: Database) async throws -> [UUID] {
        try await activeSeasons(on: db).all(\.$id).compactMap { $0 }
    }

    private static func unavailableTransfers(
        seasonIDs: [UUID], includingPending: Bool = true, on db: Database
    ) -> QueryBuilder<Transfer> {
        let statuses: [TransferStatus] = includingPending ? [.warten, .angenommen] : [.angenommen]
        return Transfer.query(on: db)
            .filter(\.$seasonID ~~ seasonIDs)
            .filter(\.$status ~~ statuses)
            .group(.or) { group in
                group.filter(\.$adminOverride == nil)
                group.filter(\.$adminOverride == false)
            }
    }

    private static func unavailablePlayers(_ players: [UUID], on db: Database) async throws -> Set<UUID> {
        guard !players.isEmpty else { return [] }
        let seasonIDs = try await activeSeasonIDs(on: db)
        let transfers = unavailableTransfers(seasonIDs: seasonIDs, on: db)
        return Set(try await transfers.filter(\.$player ~~ players).all(\.$player))
    }

    static func requireOpen(_ season: Season) throws {
        guard season.transferOpen == true else {
            throw Abort(.forbidden, reason: "Das Transferfenster dieser Saison ist geschlossen.")
        }
    }

    static func options(
        for target: Team, after: OptionsCursor? = nil, limit: Int = legacyOptionsLimit, search: String = "",
        on db: Database
    ) async throws -> [Player] {
        let season = try await season(for: target, on: db)
        try requireOpen(season)

        let seasonIDs = try await activeSeasonIDs(on: db)
        let used = Set(try await unavailableTransfers(seasonIDs: seasonIDs, on: db).all(\.$player))
        let players = try Player.query(on: db)
            .filter(\.$team.$id != nil)
            .filter(\.$team.$id != target.requireID())
            .filter(\.$eligibility ~~ eligibleStatuses)
            .filter(\.$frozenHistoryTargetID == nil)
        if !used.isEmpty {
            players.filter(\.$id !~ Array(used))
        }
        if !search.isEmpty {
            let pattern = "(?i)" + NSRegularExpression.escapedPattern(for: search)
            players.group(.or) { group in
                group.filter(\.$name ~~ pattern)
                group.filter(\.$number ~~ pattern)
                group.filter(\.$nationality ~~ pattern)
            }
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
        return try await players.sort(\.$name).sort(\.$id).limit(limit).all()
    }

    static func search(_ players: [Player], on db: Database) async throws -> [Player] {
        guard try await isOpen(on: db) else {
            throw Abort(.forbidden, reason: "Transfers are currently closed.")
        }
        let candidates = players.filter { !$0.isFrozen && $0.$team.id != nil && eligibleStatuses.contains($0.eligibility) }
        let used = try await unavailablePlayers(candidates.compactMap(\.id), on: db)
        return candidates.filter { $0.id.map { !used.contains($0) } ?? false }
    }

    static func create(playerID: UUID, targetID: UUID, req: Request, admin: Bool = false, database: Database? = nil, expectedOrigin: UUID? = nil) async throws -> Transfer {
        try await (database ?? req.db).transaction { db in
            guard let player = try await Player.find(playerID, on: db),
                  let originID = player.$team.id,
                  let origin = try await Team.find(originID, on: db),
                  let target = try await Team.find(targetID, on: db) else {
                throw Abort(.notFound, reason: "Spieler oder Mannschaft nicht gefunden.")
            }
            guard expectedOrigin == nil || expectedOrigin == originID else {
                throw Abort(.conflict, reason: "Der Spieler ist nicht mehr bei der ursprünglichen Mannschaft.")
            }
            guard originID != targetID else {
                throw Abort(.badRequest, reason: "Der Spieler ist bereits bei dieser Mannschaft.")
            }
            guard !player.isFrozen else { throw Abort(.conflict, reason: "Das Profil ist eingefroren.") }
            if !admin {
                try ApplicationAccess.authorize(team: target, req: req)
                guard eligibleStatuses.contains(player.eligibility) else {
                    throw Abort(.conflict, reason: "Der Spieler ist noch nicht für einen Transfer freigegeben.")
                }
            }

            let season: Season?
            if admin {
                season = try await primarySeason(for: target, on: db)
            } else {
                let activeSeason = try await self.season(for: target, on: db)
                try requireOpen(activeSeason)
                season = activeSeason
            }
            let seasonIDs = try await activeSeasonIDs(on: db)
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
                let blockingTransfer = try await unavailableTransfers(seasonIDs: seasonIDs, on: db)
                    .filter(\.$player == playerID).first()
                guard blockingTransfer == nil else {
                    throw Abort(.conflict, reason: "Für diesen Spieler ist bereits ein Transfer offen oder abgeschlossen.")
                }
            }

            let transferID = UUID()
            let transfer = Transfer(
                id: transferID, team: targetID, player: playerID,
                status: admin ? .angenommen : .warten, playerName: player.name,
                playerImage: player.image ?? "", teamName: target.teamName, teamImage: target.logo,
                origin: originID, originName: origin.teamName, originImage: origin.logo
            )
            transfer.seasonID = season?.id
            if admin { transfer.adminOverride = true }
            if !admin, let seasonID = transfer.seasonID {
                let expiredRequests = try await expireInactiveRequests(for: playerID, activeSeasonIDs: seasonIDs, on: db)
                let pendingKey = SeasonTransferReservation.pendingKey(playerID: playerID)
                if let reservation = try await SeasonTransferReservation.find(pendingKey, on: db),
                   expiredRequests.contains(reservation.transferID) {
                    // Reassign the existing unique key within the transaction.
                    reservation.transferID = transferID
                    try await reservation.update(on: db)
                } else {
                    let reservation = SeasonTransferReservation(
                        seasonID: seasonID, playerID: playerID, transferID: transferID
                    )
                    reservation.id = pendingKey
                    try await reservation.create(on: db)
                }
            }
            try await transfer.create(on: db)
            if admin {
                player.$team.id = targetID
                try await player.update(on: db)
            }
            return transfer
        }
    }

    static func request(playerID: UUID, targetID: UUID, req: Request) async throws -> Transfer {
        let transfer = try await create(playerID: playerID, targetID: targetID, req: req)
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
        id: UUID, accept: Bool, req: Request, fromEmail: Bool = false
    ) async throws -> Transfer {
        try await respond(id: id, accept: accept, req: req, fromEmail: fromEmail, authorizeDestination: false)
    }

    private static func respond(
        id: UUID, accept: Bool, req: Request, fromEmail: Bool = false, authorizeDestination: Bool
    ) async throws -> Transfer {
        try await req.db.transaction { db in
            guard let transfer = try await Transfer.find(id, on: db) else { throw Abort(.notFound) }
            if !fromEmail {
                let participantID = authorizeDestination ? transfer.team : transfer.origin
                guard let participant = try await Team.find(participantID, on: db) else { throw Abort(.forbidden) }
                try ApplicationAccess.authorize(team: participant, req: req)
            }
            guard transfer.status == .warten else {
                throw Abort(.conflict, reason: "Die Anfrage ist bereits abgeschlossen.")
            }

            if accept {
                guard let originID = transfer.origin,
                      let player = try await Player.find(transfer.player, on: db),
                      player.$team.id == originID,
                      try await Team.find(originID, on: db) != nil,
                      let target = try await Team.find(transfer.team, on: db) else {
                    throw Abort(.conflict, reason: "Die Mannschaften des Transfers stimmen nicht mehr überein.")
                }
                let season = try await season(for: target, on: db)
                try requireOpen(season)
                let seasonID = try season.requireID()
                guard transfer.seasonID == seasonID else {
                    throw Abort(.conflict, reason: "Diese Anfrage gehört nicht zur aktuellen Saison.")
                }
                guard !player.isFrozen, eligibleStatuses.contains(player.eligibility) else {
                    throw Abort(.conflict, reason: "Der Spieler ist noch nicht für einen Transfer freigegeben.")
                }
                let seasonIDs = try await activeSeasonIDs(on: db)
                let acceptedTransfer = try await unavailableTransfers(seasonIDs: seasonIDs, includingPending: false, on: db)
                    .filter(\.$player == transfer.player).first()
                guard acceptedTransfer == nil else {
                    throw Abort(.conflict, reason: "Der Spieler wurde in dieser Saison bereits transferiert.")
                }
                try await releasePendingReservation(for: transfer, on: db)
                player.$team.id = transfer.team
                try await player.update(on: db)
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
    }

    private static func expireInactiveRequests(
        for playerID: UUID, activeSeasonIDs: [UUID], on db: Database
    ) async throws -> Set<UUID> {
        let inactive = try await Transfer.query(on: db)
            .filter(\.$player == playerID)
            .filter(\.$status ~~ [.warten, .abgelaufen])
            .filter(\.$seasonID !~ activeSeasonIDs)
            .all()
        for transfer in inactive where transfer.status == .warten {
            transfer.status = .abgelaufen
            try await transfer.update(on: db)
        }
        return Set(inactive.compactMap(\.id))
    }

    private static func releasePendingReservation(for transfer: Transfer, on db: Database) async throws {
        let key = SeasonTransferReservation.pendingKey(playerID: transfer.player)
        if let reservation = try await SeasonTransferReservation.find(key, on: db),
           reservation.transferID == transfer.id {
            try await reservation.delete(on: db)
        }
    }
}
