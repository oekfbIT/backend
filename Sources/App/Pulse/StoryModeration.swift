import Fluent
import MongoKitten
import Vapor

extension PulseCommunityController {
    struct StoryReport: Content {
        let storyId: String
        let reasons: [String]
        let message: String?
        let at: Date
    }

    struct ReportInput: Content {
        let reasons: [String]
        let message: String?
    }

    func report(_ req: Request, input: StoryRequest) async throws -> HTTPStatus {
        let request = try req.content.decode(ReportInput.self)
        let visitor = try Self.visitorKey(input.visitor ?? "")
        let allowed = Set([
            "discrimination", "insults", "violence", "politics", "harassment", "sexual", "privacy", "spam", "other",
        ])
        let reasons = Set(request.reasons)
        let message = request.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let id = input.storyId, UUID(uuidString: id) != nil,
            !reasons.isEmpty, reasons.isSubset(of: allowed), message.count <= 1000,
            !reasons.contains("other") || !message.isEmpty
        else { throw Abort(.badRequest) }
        let store = PulseStore(db: req.db)
        guard
            try await store.collection(PulseStory.collection)
                .findOne(["_id": id, "removed": false, "expires": ["$gt": Date()] as Document]).get() != nil
        else { throw Abort(.notFound) }
        // The immutable story and its media remain available to moderators after expiry or removal.
        let row = StoryReport(storyId: id, reasons: reasons.sorted(), message: message, at: Date())
        try await store.save(row, collection: "pulse_story_reports", id: PulseStore.key(id, visitor), insertOnly: true)
        return .ok
    }

    func removeOwnStory(req: Request) async throws -> HTTPStatus {
        let identity = try await author(req)
        if identity.player != nil { try await requirePublisher(identity, req: req) }
        var filter = identity.filter
        filter["_id"] = try req.parameters.require("storyId", as: UUID.self).uuidString
        let result = try await PulseStore(db: req.db).collection(PulseStory.collection)
            .findOneAndUpdate(where: filter, to: ["$set": ["removed": true, "withdrawn": true] as Document]).execute()
            .get()
        guard result.ok == 1, result.value != nil else { throw Abort(.notFound) }
        return .ok
    }

    struct Review: Content {
        let decision: String
        let days: Int?
    }

    func moderateStory(req: Request) async throws -> HTTPStatus {
        try await decide(req, review: .init(decision: "remove", days: nil))
    }
    func reviewStory(req: Request) async throws -> HTTPStatus {
        try await decide(req, review: req.content.decode(Review.self))
    }

    private func decide(_ req: Request, review: Review) async throws -> HTTPStatus {
        let id = try req.parameters.require("storyId", as: UUID.self).uuidString
        let moderator = try req.auth.require(User.self).requireID().uuidString
        let store = PulseStore(db: req.db)
        var filter: Document = ["_id": id]
        let now = Date()
        var change: Document = ["decision": review.decision, "reviewedAt": now, "moderator": moderator]
        switch review.decision {
        case "dismiss", "review": break
        case "hide", "remove": change["removed"] = true
        case "restore":
            filter["withdrawn"] = ["$ne": true] as Document
            filter["expires"] = ["$gt": now] as Document
            change["removed"] = false
        case "suspend", "lift":
            guard
                let story = try await store.collection(PulseStory.collection)
                    .findOne(filter, as: PulseStory.self).get()
            else { throw Abort(.notFound) }
            let key = (story.playerId ?? story.teamId).uuidString
            let days = review.decision == "lift" ? 0 : (review.days ?? -1)
            guard days == 0 && review.decision == "lift" || [3, 7, 14, 30, 90].contains(days) else {
                throw Abort(.badRequest)
            }
            let until = now.addingTimeInterval(Double(days) * 86400)
            let fields: Document = ["moderator": moderator, "storyId": id, "until": until]
            try await MongoCommentaryStore(database: req.db).update(
                "pulse_story_restrictions",
                query: ["_id": key], changes: ["$set": fields], upsert: true)
            if days > 0 { change["removed"] = true }
        default: throw Abort(.badRequest)
        }
        let result = try await store.collection(PulseStory.collection)
            .findOneAndUpdate(where: filter, to: ["$set": change]).execute().get()
        guard result.ok == 1, result.value != nil else { throw Abort(.notFound) }
        return .ok
    }
}
