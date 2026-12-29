import MongoKitten
import Vapor

enum AdminAttentionCounts {
    @Sendable static func get(_ req: Request) async throws -> [String: Int] {
        let user = try req.auth.require(User.self)
        let store = DisciplineService(db: req.db)
        @Sendable func count(_ collection: String, _ filter: Document, permitted: Bool) async throws -> Int? {
            guard permitted else { return nil }
            return try await store.collection(collection).count(filter).get()
        }
        let players = user.hasPermission(.playersRead)
        async let recovery = count(PlayerRecovery.schema, ["status": "pending"], permitted: players)
        async let playerPool = count(PlayerPool.registrations,
            ["status": ["$in": ["pending", "approving"]] as Document], permitted: players)
        async let eligibility = count(Player.schema,
            ["eligibility": PlayerEligibility.Warten.rawValue], permitted: players)
        // The open count can stay flat when an approval coincides with a new signup.
        async let registrationTotal = count(TeamRegistration.schema, [:], permitted: user.hasPermission(.ordersRead))
        async let registrations = count(TeamRegistration.schema,
            ["status": ["$in": ["draft", "verified", "paid"]] as Document], permitted: user.hasPermission(.ordersRead))
        async let discipline = count(Strafsenat.schema, ["offen": true], permitted: user.hasPermission(.disciplineManage))
        async let postponements = count(PostponeRequest.schema, ["status": true, "response": Null()],
            permitted: user.hasPermission(.competitionsManage))
        async let transfers = count(Transfer.schema, ["status": TransferStatus.warten.rawValue],
            permitted: user.hasPermission(.transfersManage))
        async let inbox = count(Conversation.schema, ["open": ["$ne": false] as Document],
            permitted: user.hasPermission(.communicationsManage))
        return try await [
            "recovery": recovery, "player_pool": playerPool, "eligibility": eligibility,
            "registration_total": registrationTotal, "registrations": registrations, "discipline": discipline, "postponements": postponements,
            "transfers": transfers, "inbox": inbox,
        ].compactMapValues { $0 }
    }
}
