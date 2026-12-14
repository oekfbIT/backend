import Fluent
import Vapor

extension AdminController {
    struct LinkedPlayerProfile: Content {
        let id: UUID
        let name: String
        let image: String?
        let teamName: String?
        let leagueName: String?
        let eligibility: PlayerEligibility
        let confirmed: Bool
        let frozen: Bool
        let canReceiveHistory: Bool
    }

    func getLinkedPlayerProfiles(req: Request) async throws -> [LinkedPlayerProfile] {
        let id = try req.parameters.require("id", as: UUID.self)
        guard let player = try await Player.find(id, on: req.db) else { throw Abort(.notFound) }
        let identityID = player.playerIdentityID
        let sid = player.sid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard identityID != nil || !sid.isEmpty else { return [] }

        let profiles = try await Player.query(on: req.db)
            .group(.or) { group in
                if let identityID {
                    group.filter(\.$playerIdentityID == identityID)
                }
                if !sid.isEmpty {
                    group.filter(\.$sid == player.sid)
                }
            }
            .sort(\.$id)
            .all()
        guard profiles.count > 1 else { return [] }
        let teamIDs = Set(profiles.compactMap { $0.$team.id })
        let teams = teamIDs.isEmpty ? [] : try await Team.query(on: req.db)
            .filter(\.$id ~~ Array(teamIDs)).with(\.$league).all()
        let teamsByID = Dictionary(teams.compactMap { team in team.id.map { ($0, team) } },
                                   uniquingKeysWith: { first, _ in first })
        return try profiles.map { profile in
            let team = profile.$team.id.flatMap { teamsByID[$0] }
            return LinkedPlayerProfile(
                id: try profile.requireID(),
                name: profile.name,
                image: profile.image,
                teamName: team?.teamName,
                leagueName: team?.league?.name,
                eligibility: profile.eligibility,
                confirmed: identityID != nil && profile.playerIdentityID == identityID,
                frozen: profile.isFrozen,
                canReceiveHistory: profile.id != id && team != nil && canReceiveHistory(profile, from: player)
            )
        }
    }

    struct FreezePlayerProfileRequest: Content {
        let targetID: UUID
    }

    func freezePlayerProfile(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("id", as: UUID.self)
        let request = try req.content.decode(FreezePlayerProfileRequest.self)
        guard let source = try await Player.find(id, on: req.db) else { throw Abort(.notFound) }
        guard request.targetID != id, let target = try await Player.find(request.targetID, on: req.db),
              canReceiveHistory(target, from: source),
              let teamID = target.$team.id, try await Team.find(teamID, on: req.db) != nil else {
            throw Abort(.conflict, reason: "Wähle ein spielberechtigtes Profil derselben Person mit Mannschaft.")
        }
        if source.frozenHistoryTargetID == request.targetID { return .noContent }
        guard !source.isFrozen else {
            throw Abort(.conflict, reason: "Reaktiviere das Profil, bevor du das Zielprofil änderst.")
        }
        guard try await Player.query(on: req.db).filter(\.$frozenHistoryTargetID == id).first() == nil else {
            throw Abort(.conflict, reason: "Dieses Profil zeigt bereits Statistiken eingefrorener Profile. Reaktiviere zuerst diese Profile.")
        }
        source.frozenHistoryTargetID = request.targetID
        try await source.update(on: req.db)
        return .noContent
    }

    func reactivatePlayerProfile(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("id", as: UUID.self)
        guard let player = try await Player.find(id, on: req.db) else { throw Abort(.notFound) }
        if player.isFrozen {
            player.frozenHistoryTargetID = nil
            try await player.update(on: req.db)
        }
        return .noContent
    }

    private func canReceiveHistory(_ target: Player, from source: Player) -> Bool {
        guard !target.isFrozen, target.eligibility == .Spielberechtigt else { return false }
        if let sourceID = source.playerIdentityID, let targetID = target.playerIdentityID {
            return sourceID == targetID
        }

        // SID matches awaiting backfill can be selected explicitly when the
        // profile records also agree on the player's name and birth date.
        let sid = source.sid.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = source.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let birthday = source.birthday.trimmingCharacters(in: .whitespacesAndNewlines)
        return !sid.isEmpty && !name.isEmpty && !birthday.isEmpty
            && sid == target.sid.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.caseInsensitiveCompare(target.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            && birthday == target.birthday.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
