import Fluent
import FluentMongoDriver
import MongoKitten

struct LinkedPlayerProfilesMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        guard let mongo = database as? MongoDatabaseRepresentable else { return }
        try await mongo.raw[Player.schema].createIndex(
            named: "players_identity_id", keys: ["playerIdentityID": 1]
        ).get()
    }

    func revert(on database: Database) async throws {
        // Keep reviewed links and their index through application rollback.
    }
}

struct FrozenPlayerHistoryIndexMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        guard let mongo = database as? MongoDatabaseRepresentable else { return }
        try await mongo.raw[Player.schema].createIndex(
            named: "players_frozen_history_target_id", keys: ["frozenHistoryTargetID": 1]
        ).get()
    }

    func revert(on database: Database) async throws {}
}
