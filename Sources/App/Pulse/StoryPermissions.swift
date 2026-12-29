import Fluent
import MongoKitten
import Vapor

extension PulseCommunityController {
    struct StoryPermission: Content {
        static let collection = "pulse_story_permissions"
        let teamId: UUID
        let playerId: UUID
        let enabled: Bool
        var key: String { teamId.uuidString + ":" + playerId.uuidString }
    }
    struct StoryMember: Content {
        let id: UUID
        let name: String
        let image: String?
        let eligibility: PlayerEligibility
        let enabled: Bool
    }
    struct PermissionChange: Content { let enabled: Bool }

    func storyMembers(req: Request) async throws -> [StoryMember] {
        let manager = try await author(req)
        guard manager.player == nil else { throw Abort(.forbidden) }
        let players = try await Player.query(on: req.db).filter(\.$team.$id == manager.id).sort(\.$name).all()
        let grants = try await PulseStore(db: req.db).collection(StoryPermission.collection)
            .find(["teamId": manager.id.uuidString, "enabled": true], as: StoryPermission.self).allResults().get()
        let enabled = Set(grants.map(\.playerId))
        return try players.filter { !$0.isFrozen }.map { player in
            let id = try player.requireID()
            return StoryMember(id: id, name: player.name, image: player.image, eligibility: player.eligibility,
                               enabled: enabled.contains(id))
        }
    }

    func setStoryPermission(req: Request) async throws -> StoryPermission {
        let manager = try await author(req)
        let id = try req.parameters.require("playerId", as: UUID.self)
        guard manager.player == nil, let player = try await Player.find(id, on: req.db),
            player.$team.id == manager.id, !player.isFrozen else { throw Abort(.forbidden) }
        let enabled = try req.content.decode(PermissionChange.self).enabled
        let grant = StoryPermission(teamId: manager.id, playerId: id, enabled: enabled)
        let store = PulseStore(db: req.db)
        try await store.save(StoryPermission(teamId: manager.id, playerId: id, enabled: false),
                             collection: StoryPermission.collection, id: grant.key, insertOnly: true)
        let result = try await store.collection(StoryPermission.collection)
            .findOneAndUpdate(where: ["_id": grant.key, "enabled": !enabled],
                to: ["$set": ["enabled": enabled, "manager": manager.userId.uuidString, "changed": Date()] as Document])
            .execute().get()
        guard result.ok == 1 else { throw Abort(.internalServerError) }
        if result.value != nil {
            let recipient = await AccountNotice.player(id, req: req)
            let action = enabled ? "freigeschaltet" : "deaktiviert"
            await AccountNotice.send(recipient, title: manager.name + " · Team-Storys",
                body: "Die Teamleitung hat deine Berechtigung für Team-Storys \(action).",
                type: "story.permission", path: "/(tabs)/spieler", req: req)
        }
        return grant
    }
}

struct TeamStoryPermissionsMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        typealias Grant = PulseCommunityController.StoryPermission
        let store = PulseStore(db: database)
        try await store.collection(Grant.collection).createIndex(named: "team_story_members", keys: ["teamId": 1, "enabled": 1]).get()
        // Reset only the original TESTSPIELE pilot post, never subsequent uploads.
        let team = UUID(uuidString: "AE90229B-B05F-4E31-B88E-E4F027A505E8")!
        let player = UUID(uuidString: "7979FE03-C617-41C8-B4AC-E8F28C019927")!
        let filter: Document = ["_id": "2CF9234B-1905-47FE-9B3B-CD3D316DEA38", "teamId": team.uuidString,
                                "playerId": player.uuidString, "leagueName": "TESTSPIELE"]
        let stories = try store.collection(PulseStory.collection)
        guard try await stories.findOne(filter).get() != nil else { return }
        if try await Player.find(player, on: database)?.$team.id == team {
            let grant = Grant(teamId: team, playerId: player, enabled: true)
            try await store.save(grant, collection: Grant.collection, id: grant.key, insertOnly: true)
        }
        _ = try await stories.updateOne(where: filter, to: ["$set": ["removed": true, "withdrawn": true] as Document]).get()
    }
    func revert(on database: Database) async throws {}
}
