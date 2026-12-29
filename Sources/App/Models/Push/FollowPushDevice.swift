import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor

/// The installation credential controls its binding. The owner's login token
/// controls the account list and must still be valid when sending account pushes.
final class FollowPushDevice: Model {
    static let schema = "follow_push_devices"

    @ID(key: .id) var id: UUID?
    @Field(key: "owner") var owner: String
    @Field(key: "expo_token") var expoToken: String
    @OptionalField(key: "session_id") var sessionID: UUID?

    static func bind(installation: UUID, owner: String, token: String, customSounds: Bool = false, session: UUID?, on db: Database) async throws {
        guard let mongo = db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }
        let devices = mongo.raw[schema]
        let changes: Document = ["$set": [
            "owner": owner, "customSounds": customSounds, "expo_token": token, "session_id": session?.uuidString as Primitive? ?? Null()
        ] as Document]
        do {
            try await MongoCommentaryStore(database: db).update(
                schema, query: ["_id": installation.uuidString], changes: changes, upsert: true
            )
        } catch {
            // After a reinstall the same Expo token may have a new installation key.
            guard let previous = try await devices.findOne(["expo_token": token]).get(),
                  let previousID = previous["_id"] as? String, previousID != installation.uuidString else { throw error }
            _ = try await devices.deleteOne(where: ["_id": previousID, "expo_token": token]).get()
            try await MongoCommentaryStore(database: db).update(
                schema, query: ["_id": installation.uuidString], changes: changes, upsert: true
            )
        }
    }
}

struct CreateFollowPushDevice: AsyncMigration {
    func prepare(on db: Database) async throws {
        try await db.schema(FollowPushDevice.schema)
            .id()
            .field("owner", .string, .required)
            .field("expo_token", .string, .required)
            .field("session_id", .uuid)
            .unique(on: "expo_token")
            .create()
        guard let mongo = db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }
        try await mongo.raw[FollowPushDevice.schema].createIndex(named: "owner", keys: ["owner": 1]).get()
        try await mongo.raw[FollowSubscription.schema].createIndex(
            named: "active_target", keys: ["target_type": 1, "target_id": 1, "is_active": 1]
        ).get()
    }

    func revert(on db: Database) async throws {
        // The target index is safe to retain on the existing subscriptions collection.
        try await db.schema(FollowPushDevice.schema).delete()
    }
}
