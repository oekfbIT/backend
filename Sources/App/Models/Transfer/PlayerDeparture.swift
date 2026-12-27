import Fluent
import MongoKitten
import Vapor

enum PlayerTransferRollout {
    static var enabled: Bool { Environment.get("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED")?.lowercased() == "true" }

    static func requireEnabled() throws {
        guard enabled else { throw Abort(.serviceUnavailable, reason: "Spielertransfers in der App sind noch nicht freigeschaltet.") }
    }
}

final class PlayerDeparture: Model, Content {
    static let schema = "player_departures"
    @ID(custom: .id) var id: UUID?
    @Field(key: "playerID") var playerID: UUID
    @Field(key: "teamID") var teamID: UUID
    @Field(key: "teamName") var teamName: String
    @Field(key: "departedAt") var departedAt: Date
    @Field(key: "windowOpen") var windowOpen: Bool
    @OptionalField(key: "seasonID") var seasonID: UUID?
    @OptionalField(key: "reason") var reason: String?
    init() {}
}

struct PlayerDepartureMigration: AsyncMigration {
    func prepare(on db: Database) async throws {
        try await db.schema(PlayerDeparture.schema).id()
            .field("playerID", .uuid, .required).field("teamID", .uuid, .required)
            .field("teamName", .string, .required).field("departedAt", .datetime, .required)
            .field("windowOpen", .bool, .required).field("seasonID", .uuid).field("reason", .string).create()
        try await db.schema(Player.schema).field("lastDepartureID", .uuid).field("membershipRevision", .uuid).update()
        try await db.schema(Transfer.schema).field("departureID", .uuid).update()
    }
    func revert(on db: Database) async throws {
        try await db.schema(Player.schema).deleteField("lastDepartureID").deleteField("membershipRevision").update()
        try await db.schema(Transfer.schema).deleteField("departureID").update()
        try await db.schema(PlayerDeparture.schema).delete()
    }
}

extension PlayerAccounts {
    struct DepartureRequest: Content {
        let teamId: UUID
        let reason: String?
    }

    struct TransferResponse: Content { let accept: Bool }

    @Sendable static func respondToTransfer(_ req: Request) async throws -> HTTPStatus {
        try PlayerTransferRollout.requireEnabled()
        let (_, player) = try await owner(req)
        let transferID = try req.parameters.require("id", as: UUID.self)
        let input = try req.content.decode(TransferResponse.self)
        guard let transfer = try await Transfer.find(transferID, on: req.db),
              let registration = try await registrations(player, on: req.db)
                .first(where: { $0.id == transfer.player && !$0.isFrozen }) else { throw Abort(.forbidden) }
        _ = try await SeasonTransfers.respond(id: transferID, accept: input.accept, req: req, playerOwnerID: registration.requireID())
        return .noContent
    }

    @Sendable static func leaveTeam(_ req: Request) async throws -> HTTPStatus {
        try PlayerTransferRollout.requireEnabled()
        let input = try req.content.decode(DepartureRequest.self)
        let owner = try await teamPlayer(req, teamID: input.teamId)
        return try await departPlayer(try owner.requireID(), input: input, manager: false, req: req)
    }

    @Sendable static func removeTeamPlayer(_ req: Request) async throws -> HTTPStatus {
        guard try req.auth.require(User.self).type == .team else { throw Abort(.forbidden) }
        try PlayerTransferRollout.requireEnabled()
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let playerID = try req.parameters.require("playerID", as: UUID.self)
        return try await departPlayer(playerID, input: DepartureRequest(teamId: teamID, reason: nil), manager: true, req: req)
    }

    private static func departPlayer(_ id: UUID, input: DepartureRequest, manager: Bool, req: Request) async throws -> HTTPStatus {
        let reason = input.reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (reason?.count ?? 0) <= 500 else { throw Abort(.badRequest, reason: "Maximal 500 Zeichen.") }
        let change: (String, String)? = try await req.db.transaction { db in
            guard let player = try await Player.find(id, on: db), !player.isFrozen else { throw Abort(.forbidden) }
            if player.$team.id == nil, let departureID = player.lastDepartureID {
                if !manager { return nil }
                if try await PlayerDeparture.find(departureID, on: db)?.teamID == input.teamId { return nil }
            }
            guard player.$team.id == input.teamId, let team = try await Team.find(input.teamId, on: db) else {
                throw Abort(.conflict, reason: "Die Mannschaftszugehörigkeit hat sich geändert. Bitte aktualisieren.")
            }
            let departure = PlayerDeparture()
            departure.id = UUID()
            departure.playerID = id
            departure.teamID = input.teamId
            departure.teamName = team.teamName
            departure.departedAt = Date()
            departure.windowOpen = try await SeasonTransfers.isOpen(on: db)
            departure.seasonID = try await SeasonTransfers.primarySeason(for: team, on: db)?.id
            departure.reason = reason?.isEmpty == false ? reason : nil
            try await departure.create(on: db)
            // Cancel stale requests from the old membership; recruiters may submit a new request when eligible.
            let pending = try await Transfer.query(on: db).filter(\.$player == id).filter(\.$status == .warten).all()
            for transfer in pending {
                try await SeasonTransfers.releasePendingReservation(for: transfer, on: db)
                transfer.status = .abgelaufen
                try await transfer.update(on: db)
            }
            let applications = try DisciplineService(db: db).collection(Recruiting.applications)
            let cancelled = try await applications.updateMany(
                where: ["player": id.uuidString, "status": "pending"],
                to: ["$set": ["status": "withdrawn"] as Document]
            ).get()
            try MongoCommentaryStore.check(cancelled)
            // Remove upcoming lineup entries without modifying completed match history.
            let matches = try DisciplineService(db: db).collection(Match.schema)
            for (teamKey, side) in [("homeTeam", "homeBlanket"), ("awayTeam", "awayBlanket")] {
                let reply = try await matches.updateMany(where: [teamKey: input.teamId.uuidString, "status": GameStatus.pending.rawValue,
                    "details.date": ["$gt": Date()] as Document], to: ["$pull": ["\(side).players": ["id": id.uuidString] as Document] as Document]).get()
                try MongoCommentaryStore.check(reply)
            }
            if team.captain.flatMap(UUID.init(uuidString:)) == id {
                team.captain = nil
                try await team.update(on: db)
            }
            try await DisciplineService(db: db).closeDepartureCases(playerID: id, teamID: input.teamId, actor: req.auth.require(User.self).requireID())
            try await freezeOthers(player, on: db)
            player.$team.id = nil
            player.teamJoinedAt = nil
            player.team_oeid = nil
            player.isCaptain = false
            player.bank = false
            player.membershipRevision = UUID()
            player.lastDepartureID = try departure.requireID()
            try await player.update(on: db)
            return (player.name, team.teamName)
        }
        if let (playerName, teamName) = change {
            if manager {
                await AccountNotice.send(AccountNotice.player(id, req: req), title: "Kader geändert",
                    body: "Du bist nicht mehr im Kader von \(teamName).", type: "player.departure",
                    path: "/(tabs)/spieler", mail: true, req: req)
            } else {
                await AccountNotice.send(AccountNotice.team(input.teamId, req: req), title: "Mannschaftsaustritt",
                    body: "\(playerName) hat die Mannschaft verlassen.", type: "squad.updated",
                    path: "/management/team/edit-squad?teamId=\(input.teamId)", mail: true, req: req)
            }
        }
        do { try await StatsCacheManager.invalidatePlayerStats(for: [id], on: req.db).get() }
        catch { req.logger.warning("Departure cache invalidation failed: \(error)") }
        return .noContent
    }
}
