import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor

struct AppMaintenance: Content {
    let enabled: Bool

    static func register(publicRoutes: RoutesBuilder, adminRoutes: RoutesBuilder) {
        publicRoutes.get("maintenance", use: readResponse)
        adminRoutes.get("app-maintenance", use: readResponse)
        adminRoutes.patch("app-maintenance", use: update)
    }

    private static func collection(on database: Database) throws -> MongoCollection {
        guard let mongo = database as? MongoDatabaseRepresentable else {
            throw Abort(.serviceUnavailable)
        }
        return mongo.raw["app_maintenance"]
    }

    private static func response(_ state: Self) throws -> Response {
        let response = Response(status: .ok)
        try response.content.encode(state)
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return response
    }

    private static func readResponse(req: Request) async throws -> Response {
        let collection = try collection(on: req.db)
        let state = try await collection.findOne(["_id": "global"], as: Self.self).get()
        return try response(state ?? Self(enabled: false))
    }

    private static func update(req: Request) async throws -> Response {
        let state = try req.content.decode(Self.self)
        let collection = try collection(on: req.db)
        let fields: Document = ["enabled": state.enabled]
        let reply = try await collection.upsert(["$set": fields], where: ["_id": "global"]).get()
        guard reply.ok == 1, reply.writeConcernError == nil, (reply.writeErrors ?? []).isEmpty else {
            throw reply
        }
        return try response(state)
    }
}
