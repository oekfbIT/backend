import Vapor
import Fluent
import FluentMongoDriver
import MongoKitten

enum NewsEngagement {
    static let likes = "news_likes"
    static let comments = "news_comments"

    static func register(_ news: RoutesBuilder) {
        let article = news.grouped(":id").grouped(Token.authenticator(), ProtectedResponseMiddleware())
        article.get("engagement", use: summary)
        article.put("like", use: like)
        article.get("comments", use: list)
        article.grouped(User.guardMiddleware()).delete("comments", ":commentID", use: remove)
        article.grouped(User.guardMiddleware()).on(.POST, "comments", body: .collect(maxSize: "16kb"), use: post)
    }

    struct Author: Content {
        let name: String
        let image: String?
    }
    struct Summary: Content {
        let likes: Int
        let comments: Int
        let liked: Bool
        let author: Author?
    }
    struct Like: Content { let liked: Bool }
    struct Entry: Codable {
        let _id: String
        let article: String
        let user: String
        let author: Author
        let text: String
        let created: Date
    }
    struct Comment: Content {
        let id: String
        let author: Author
        let text: String
        let created: Date
        let mine: Bool?
        init(_ entry: Entry, viewer: String? = nil) {
            mine = viewer.map { $0 == entry.user }
            id = entry._id
            author = entry.author
            text = entry.text
            created = entry.created
        }
    }
    struct Page: Content { let items: [Comment]; let next: String? }

    private static func articleID(_ req: Request) async throws -> String {
        let id = try req.parameters.require("id", as: UUID.self)
        guard try await NewsItem.find(id, on: req.db) != nil else { throw Abort(.notFound) }
        return id.uuidString
    }

    private static func actor(_ req: Request) throws -> String {
        if let user = req.auth.get(User.self) { return try "user:" + user.requireID().uuidString }
        guard req.headers.bearerAuthorization == nil else { throw Abort(.unauthorized) }
        guard let guest = req.headers.first(name: "X-News-Guest"),
              (16...80).contains(guest.utf8.count),
              guest.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { throw Abort(.badRequest) }
        return "guest:" + guest
    }

    private static func author(_ req: Request) async throws -> Author? {
        guard let user = req.auth.get(User.self) else { return nil }
        switch user.type {
        case .player:
            let (_, player) = try await PlayerAccounts.owner(req)
            guard !player.isFrozen else { return nil }
            return Author(name: player.name, image: player.image)
        case .team:
            guard let raw = req.headers.first(name: "X-News-Team"), let id = UUID(uuidString: raw),
                  let team = try await Team.find(id, on: req.db), team.$user.id == user.id else { return nil }
            return Author(name: team.teamName + " · Administration", image: team.logo)
        default:
            return nil
        }
    }

    @Sendable static func likeCounts(_ req: Request) async throws -> [String: Int] {
        struct Total: Decodable { let _id: String; let count: Int }
        let rows = try await DisciplineService(db: req.db).collection(likes).aggregate([
            .init(document: ["$group": ["_id": "$article", "count": ["$sum": 1] as Document] as Document])
        ]).decode(Total.self).allResults().get()
        return Dictionary(uniqueKeysWithValues: rows.map { ($0._id.lowercased(), $0.count) })
    }

    @Sendable static func summary(_ req: Request) async throws -> Summary {
        let article = try await articleID(req)
        let store = DisciplineService(db: req.db)
        let key = try article + ":" + actor(req)
        let liked = try await store.collection(likes).findOne(["_id": key]).get() != nil
        let total = try await store.collection(likes).count(["article": article]).get()
        let count = try await store.collection(comments).count(["article": article]).get()
        return try await Summary(likes: total, comments: count, liked: liked, author: author(req))
    }

    @Sendable static func like(_ req: Request) async throws -> Like {
        let input = try req.content.decode(Like.self)
        let actor = try actor(req)
        let article = try await articleID(req)
        let collection = try DisciplineService(db: req.db).collection(likes)
        // Mongo's unique _id makes repeated PUTs idempotent, including concurrent taps.
        let filter: Document = ["_id": article + ":" + actor]
        if input.liked {
            let row: Document = ["article": article, "actor": actor, "created": Date()]
            let result = try await collection.upsert(["$setOnInsert": row], where: filter).get()
            try MongoCommentaryStore.check(result)
        } else {
            let result = try await collection.deleteOne(where: filter).get()
            guard result.ok == 1, result.writeConcernError == nil, (result.writeErrors ?? []).isEmpty else {
                throw Abort(.internalServerError)
            }
        }
        return input
    }

    static func validatedText(_ fields: [String: String]) throws -> String {
        guard fields.count == 1, let text = fields["text"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf16.count <= 1000 else { throw Abort(.badRequest) }
        return text
    }

    @Sendable static func post(_ req: Request) async throws -> Comment {
        guard req.headers.contentType?.subType == "json" else { throw Abort(.unsupportedMediaType) }
        let text = try validatedText(req.content.decode([String: String].self))
        guard let author = try await author(req) else { throw Abort(.forbidden) }
        let article = try await articleID(req)
        let now = Date()
        // The timestamp prefix and UUID give a stable, sortable cursor even for simultaneous posts.
        let id = "\(Int64(now.timeIntervalSince1970 * 1000))-\(UUID().uuidString)"
        let entry = try Entry(_id: id, article: article, user: actor(req), author: author, text: text, created: now)
        let collection = try DisciplineService(db: req.db).collection(comments)
        let result = try await collection.upsert(["$setOnInsert": try BSONEncoder().encode(entry)], where: ["_id": id]).get()
        try MongoCommentaryStore.check(result)
        return Comment(entry, viewer: entry.user)
    }

    @Sendable static func remove(_ req: Request) async throws -> HTTPStatus {
        _ = try req.auth.require(User.self)
        let article = try await articleID(req)
        let id = try req.parameters.require("commentID")
        let filter: Document = ["_id": id, "article": article, "user": try actor(req)]
        let result = try await DisciplineService(db: req.db).collection(comments).deleteOne(where: filter).get()
        guard result.ok == 1, result.writeConcernError == nil, (result.writeErrors ?? []).isEmpty else {
            throw Abort(.internalServerError)
        }
        guard result.deletes == 1 else { throw Abort(.notFound) }
        return .noContent
    }

    @Sendable static func list(_ req: Request) async throws -> Page {
        var query: Document = ["article": try await articleID(req)]
        if let before = req.query[String.self, at: "before"] {
            guard before.utf8.count <= 64 else { throw Abort(.badRequest) }
            query["_id"] = ["$lt": before] as Document
        }
        let rows = try await DisciplineService(db: req.db).collection(comments)
            .find(query, as: Entry.self).sort(["_id": -1]).limit(31).allResults().get()
        let viewer = req.auth.get(User.self) == nil ? nil : try actor(req)
        let items = rows.prefix(30).map { Comment($0, viewer: viewer) }
        return Page(items: items, next: rows.count > 30 ? items.last?.id : nil)
    }
}

struct NewsEngagementIndexes: AsyncMigration {
    func prepare(on database: Database) async throws {
        guard let mongo = database as? MongoDatabaseRepresentable else { return }
        try await mongo.raw[NewsEngagement.likes].createIndex(named: "article_likes", keys: ["article": 1]).get()
        try await mongo.raw[NewsEngagement.comments].createIndex(named: "article_comments", keys: ["article": 1, "_id": -1]).get()
    }
    func revert(on database: Database) async throws {}
}
