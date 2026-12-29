import Crypto
import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor

/// Separate collections for Pulse features, using the official ÖKFB identities.
struct PulseStore {
    let db: Database

    func collection(_ name: String) throws -> MongoCollection {
        guard let mongo = db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }
        return mongo.raw[name]
    }

    static func key(_ parts: String...) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\u{001f}").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func save<T: Encodable>(_ value: T, collection name: String, id: String, insertOnly: Bool = false) async throws {
        var fields = try BSONEncoder().encode(value)
        fields["_id"] = nil
        let changes: Document = [insertOnly ? "$setOnInsert" : "$set": fields]
        try await MongoCommentaryStore(database: db).update(name, query: ["_id": id], changes: changes, upsert: true)
    }

    static func kickoff(_ wall: Date?) -> Date? {
        guard let wall else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var local = utc
        local.timeZone = TimeZone(identifier: "Europe/Vienna")!
        return local.date(from: utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: wall))
    }
}

struct PulseCommunityController: RouteCollection {
    func requireOwnedTeam(_ id: UUID, req: Request) async throws -> Team {
        let team = try await ApplicationAccess.requireTeam(id, req: req)
        let user = try req.auth.require(User.self)
        guard team.$user.id == user.id else { throw Abort(.forbidden) }
        return team
    }

    func boot(routes: RoutesBuilder) throws {
        let publicRoutes = routes.grouped("webClient", "pulse")
        publicRoutes.on(.POST, "tips", body: .collect(maxSize: "16kb"), use: tips)
        publicRoutes.on(.POST, "stories", body: .collect(maxSize: "16kb"), use: publicStories)
        publicRoutes.get("media", ":storyId", use: storyMedia)
        let appTips = routes.grouped("app", "pulse", "tips")
        appTips.get("leagues", use: AppController.getAllPrimaryLeagueOverviews)
        appTips.on(.POST, "round", body: .collect(maxSize: "2kb"), use: appTipRound)
        appTips.on(.POST, "submit", body: .collect(maxSize: "2kb"), use: submitAppTip)
        let signed = routes.grouped(Token.authenticator(), User.guardMiddleware(), ProtectedResponseMiddleware())
        let teams = signed.grouped("app", "pulse", "teams", ":teamId")
        signed.get("app", "pulse", "story-teams", use: storyTeams)
        teams.get("story-members", use: storyMembers)
        teams.put("story-members", ":playerId", use: setStoryPermission)
        teams.get("ratings", use: ownRatings)
        teams.put("ratings", ":matchId", use: rate)
        for author in [teams, signed.grouped("app", "pulse", "player")] {
            author.get("stories", use: ownStories)
            author.on(.POST, "stories", body: .collect(maxSize: "96mb"), use: postStory)
            author.delete("stories", ":storyId", use: removeOwnStory)
        }
        signed.get("app", "pulse", "referee", "ratings", use: refereeRatings)
        let admin = signed.grouped("admin", "pulse").grouped(AdminOnlyMiddleware())
        admin.grouped(PermissionMiddleware(.refereesManage)).get("ratings", use: adminRatings)
        let content = admin.grouped(PermissionMiddleware(.contentManage))
        content.get("stories", use: adminStories)
        content.post("stories", ":storyId", "review", use: reviewStory)
        content.delete("stories", ":storyId", use: moderateStory)
        content.on(.POST, "import-views", body: .collect(maxSize: "256kb"), use: importViews)
        admin.grouped(PermissionMiddleware(.competitionsManage)).on(.POST, "import-tips", body: .collect(maxSize: "512kb"), use: importTips)
    }
}

struct PulseCommunityIndexesMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        let store = PulseStore(db: database)
        try await store.collection(PulseTip.collection).createIndex(named: "prediction_device_kickoff", keys: ["deviceKey": 1, "kickoff": -1]).get()
        try await store.collection(PulseTip.collection).createIndex(named: "prediction_match", keys: ["matchId": 1]).get()
        try await store.collection(PulseTip.collection).createIndex(named: "prediction_league", keys: ["league": 1]).get()
        try await store.collection(PulseStory.collection).createIndex(named: "story_active", keys: ["teamId": 1, "removed": 1, "expires": 1]).get()
        try await store.collection(PulseStoryView.collection).createIndex(named: "story_view_counts", keys: ["storyId": 1]).get()
        try await store.collection(PulseRating.collection).createIndex(named: "rating_team", keys: ["teamId": 1, "at": -1]).get()
        try await store.collection(PulseRating.collection).createIndex(named: "rating_referee", keys: ["refereeId": 1]).get()
    }
    func revert(on database: Database) async throws {
        // Retain participant and engagement records if the application is rolled back.
    }
}
