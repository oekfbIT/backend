import Fluent
import Vapor

extension AdminController {
    struct LinkedPlayerProfile: Content {
        let id: UUID
        let name: String
        let teamName: String?
        let leagueName: String?
        let eligibility: PlayerEligibility
        let confirmed: Bool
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
            .with(\.$team) { team in
                team.with(\.$league)
            }
            .all()
        guard profiles.count > 1 else { return [] }
        return try profiles.map { profile in
            LinkedPlayerProfile(
                id: try profile.requireID(),
                name: profile.name,
                teamName: profile.team?.teamName,
                leagueName: profile.team?.league?.name,
                eligibility: profile.eligibility,
                confirmed: identityID != nil && profile.playerIdentityID == identityID
            )
        }
    }
}
