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

struct PlayerAccountIndexes: AsyncMigration {
    func prepare(on database: Database) async throws {
        guard let mongo = database as? MongoDatabaseRepresentable else { return }
        let accounts = mongo.raw[PlayerAccounts.links]
        try await accounts.createIndex(named: "account_user", keys: ["userId": 1]).get()
        try await accounts.createIndex(named: "account_token", keys: ["digest": 1]).get()
        try await mongo.raw["player_inbox"].createIndex(named: "player_messages", keys: ["playerId": 1, "sentAt": -1]).get()
        try await mongo.raw[Strafsenat.schema].createIndex(named: "player_decisions", keys: ["review.subjects.playerId": 1]).get()
    }
    func revert(on database: Database) async throws {}
}


struct PlayerInvitationCodeIndexes: AsyncMigration {
    func prepare(on database: Database) async throws {
        guard let mongo = database as? MongoDatabaseRepresentable else { return }
        let accounts = mongo.raw[PlayerAccounts.links]
        try await accounts.createIndex(named: "account_invited_address", keys: ["address": 1]).get()
        try await accounts.createIndex(named: "account_code_token", keys: ["codeTokenDigest": 1]).get()
    }

    func revert(on database: Database) async throws {}
}
