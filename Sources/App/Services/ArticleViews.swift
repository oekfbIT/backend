import FluentMongoDriver
import MongoKitten
import Vapor

// Keep viewCount outside the public Fluent model. Editors cannot overwrite it
// and public article, feed and search responses never serialize it.
enum ArticleViews {
    struct Count: Decodable {
        let _id: UUID
        let viewCount: Int?
    }

    private static func collection(_ req: Request) throws -> MongoCollection {
        guard let mongo = req.db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }
        return mongo.raw[NewsItem.schema]
    }

    private static func increment(_ id: UUID, on req: Request) async throws {
        guard let key = try BSONEncoder().encodePrimitive(id) else { throw Abort(.internalServerError) }
        let reply = try await collection(req).updateOne(where: ["_id": key],
            to: ["$inc": ["viewCount": 1] as Document]).get()
        guard reply.ok == 1, reply.writeConcernError == nil, (reply.writeErrors ?? []).isEmpty else { throw reply }
        guard reply.updatedCount > 0 else { throw Abort(.notFound) }
    }

    // Cached clients send this once when the article is displayed.
    static func record(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("id", as: UUID.self)
        try await increment(id, on: req)
        return .noContent
    }

    // Existing clients request the detail directly. Proxy and translation
    // fetches opt out so they do not count as additional opens.
    static func shouldCount(_ req: Request) -> Bool {
        req.method == .GET && req.query[String.self, at: "track"] != "false"
    }

    static func detail(req: Request) async throws -> NewsItem {
        let id = try req.parameters.require("id", as: UUID.self)
        guard let item = try await NewsItem.find(id, on: req.db) else { throw Abort(.notFound) }
        if shouldCount(req) {
            do { try await increment(id, on: req) }
            catch { req.logger.warning("Could not count article view: \(error)") }
        }
        return item
    }

    static func totals(req: Request) async throws -> [String: Int] {
        let rows = try await collection(req).find(["viewCount": ["$gt": 0] as Document])
            .project(["viewCount": 1]).decode(Count.self).allResults().get()
        return Dictionary(uniqueKeysWithValues: rows.map { ($0._id.uuidString.lowercased(), $0.viewCount ?? 0) })
    }
}
