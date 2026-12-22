import FluentMongoDriver
import MongoKitten
import Vapor

enum AdminActivity {
    struct Entry: Content {
        let id: String
        let kind: String
        let title: String
        let targetId: UUID
        let playerId: UUID?
        let occurredAt: Date?
        let actionable: Bool
    }

    struct Page: Content {
        let items: [Entry]
        let total: Int
        let actionable: Int
    }

    private struct Totals: Decodable {
        let total: Int
        let actionable: Int
    }

    private struct Result: Decodable {
        let items: [Entry]
        let counts: [Totals]
    }

    private static let expiryReceipts = "admin_disciplinary_expiry_receipts"

    @Sendable
    static func acknowledgeExpiry(req: Request) async throws -> HTTPStatus {
        let userId = try req.auth.require(User.self).requireID()
        let caseId = try req.parameters.require("caseId", as: UUID.self)
        let playerId = try req.parameters.require("playerId", as: UUID.self)
        let service = DisciplineService(db: req.db)
        guard try await service.review(caseId)?.subjects.contains(where: {
            $0.playerId == playerId && $0.closedOnReplyExpiryAt != nil
        }) == true else { throw Abort(.notFound) }
        let receipt = "\(userId):\(caseId):\(playerId)"
        try MongoCommentaryStore.check(try await service.collection(expiryReceipts)
            .upsert(["$setOnInsert": ["seenAt": Date()] as Document], where: ["_id": receipt]).get())
        return .ok
    }

    @Sendable
    static func index(req: Request) async throws -> Page {
        let user = try req.auth.require(User.self)
        let inbox = user.hasPermission(.communicationsManage)
        let discipline = user.hasPermission(.disciplineManage)
        guard inbox || discipline else { throw Abort(.forbidden) }
        guard let mongo = req.db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }

        let page = min(100_000, max(1, req.query[Int.self, at: "page"] ?? 1))
        let per = min(50, max(1, req.query[Int.self, at: "per"] ?? 20))
        let inboxPipeline: [Document] = [
            ["$match": ["messages.senderTeam": true] as Document],
            ["$unwind": ["path": "$messages", "includeArrayIndex": "messageIndex"] as Document],
            ["$match": ["messages.senderTeam": true] as Document],
            ["$project": [
                "_id": 0, "kind": ["$literal": "inbox"] as Document,
                "id": ["$concat": ["inbox:", "$_id", ":", ["$ifNull": ["$messages.id", ["$toString": "$messageIndex"] as Document] as Document] as Document] as Document] as Document,
                "title": "$subject", "targetId": "$_id",
                "occurredAt": "$messages.created",
                "actionable": ["$ne": [["$ifNull": ["$messages.read", false] as Document] as Document, true] as Document] as Document
            ] as Document]
        ]
        let replyDate = "review.subjects.reply.receivedAt"
        let expiryDate = "review.subjects.closedOnReplyExpiryAt"
        let disciplinaryActivity: Document = ["$or": [
            [replyDate: ["$exists": true] as Document], [expiryDate: ["$exists": true] as Document]
        ]]
        let expired: Document = ["$eq": ["$activityKind", "expiry"]]
        let userId = try user.requireID()
        let repliesPipeline: [Document] = [
            ["$match": disciplinaryActivity],
            ["$unwind": "$review.subjects"],
            ["$match": disciplinaryActivity],
            ["$set": ["activityKind": ["$literal": ["discipline", "expiry"]] as Document] as Document],
            ["$unwind": "$activityKind"],
            ["$match": ["$or": [
                ["activityKind": "discipline", replyDate: ["$exists": true] as Document] as Document,
                ["activityKind": "expiry", expiryDate: ["$exists": true] as Document] as Document
            ]] as Document],
            ["$project": [
                "_id": 0,
                "kind": "$activityKind",
                "id": ["$concat": [["$cond": [expired, "expiry:", "reply:"] as Document] as Document,
                                   "$_id", ":", "$review.subjects.playerId"] as Document] as Document,
                "title": "$review.subjects.name", "targetId": "$_id",
                "playerId": "$review.subjects.playerId",
                "occurredAt": ["$cond": [expired, "$" + expiryDate, "$" + replyDate] as Document] as Document,
                "receiptId": ["$cond": [expired, ["$concat": [
                    "\(userId):", "$_id", ":", "$review.subjects.playerId"
                ]] as Document, Null()] as Document] as Document,
                "pendingReply": ["$eq": [["$ifNull": ["$review.subjects.final", Null()] as Document] as Document, Null()] as Document] as Document
            ] as Document],
            ["$lookup": ["from": expiryReceipts, "localField": "receiptId",
                         "foreignField": "_id", "as": "receipt"] as Document],
            ["$set": ["actionable": ["$cond": [
                ["$eq": ["$kind", "expiry"]] as Document,
                ["$eq": [["$size": "$receipt"] as Document, 0] as Document] as Document,
                "$pendingReply"
            ] as Document] as Document] as Document],
            ["$unset": ["receipt", "receiptId", "pendingReply"]]
        ]

        var stages = inbox ? inboxPipeline : repliesPipeline
        if inbox && discipline {
            stages.append(["$unionWith": ["coll": Strafsenat.schema, "pipeline": repliesPipeline] as Document])
        }
        if let kind = req.query[String.self, at: "kind"] {
            guard ["inbox", "discipline", "expiry"].contains(kind) else { throw Abort(.badRequest) }
            stages.append(["$match": ["kind": kind] as Document])
        }
        if let actionable = req.query[Bool.self, at: "actionable"] {
            stages.append(["$match": ["actionable": actionable] as Document])
        }
        let items: [Document] = [
            ["$sort": ["occurredAt": -1, "id": -1] as Document],
            ["$skip": (page - 1) * per],
            ["$limit": per]
        ]
        let counts: [Document] = [
            ["$group": ["_id": Null(), "total": ["$sum": 1] as Document,
                        "actionable": ["$sum": ["$cond": ["$actionable", 1, 0] as Document] as Document] as Document] as Document]
        ]
        stages.append(["$facet": ["items": items, "counts": counts] as Document])
        let source = inbox ? Conversation.schema : Strafsenat.schema
        let results = try await mongo.raw[source].aggregate(stages.map { .init(document: $0) })
            .decode(Result.self).allResults().get()
        guard let result = results.first else { return .init(items: [], total: 0, actionable: 0) }
        return .init(items: result.items, total: result.counts.first?.total ?? 0,
                     actionable: result.counts.first?.actionable ?? 0)
    }
}
