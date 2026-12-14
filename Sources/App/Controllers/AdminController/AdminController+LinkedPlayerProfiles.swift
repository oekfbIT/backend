import Fluent
import Vapor

extension AdminController {
    struct LinkedPlayerProfile: Content {
        let id: UUID
        let teamName: String?
        let leagueName: String?
        let eligibility: PlayerEligibility
    }

    func getLinkedPlayerProfiles(req: Request) async throws -> [LinkedPlayerProfile] {
        let id = try req.parameters.require("id", as: UUID.self)
        guard let player = try await Player.find(id, on: req.db) else { throw Abort(.notFound) }
        guard let identityID = player.playerIdentityID else { return [] }

        let profiles = try await Player.query(on: req.db)
            .filter(\.$playerIdentityID == identityID)
            .sort(\.$id)
            .with(\.$team) { team in
                team.with(\.$league)
            }
            .all()
        guard profiles.count > 1 else { return [] }
        return try profiles.map { profile in
            LinkedPlayerProfile(
                id: try profile.requireID(),
                teamName: profile.team?.teamName,
                leagueName: profile.team?.league?.name,
                eligibility: profile.eligibility
            )
        }
    }
}
