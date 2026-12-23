import Fluent
import MongoKitten
import Vapor

struct PulseStory: Content {
    static let collection = "pulse_team_stories"
    let id: String
    let teamId: UUID
    let teamName: String
    let teamLogo: String
    let url: String
    let type: String
    let caption: String
    let at: Date
    let expires: Date
    var removed: Bool

    enum CodingKeys: String, CodingKey {
        case id = "_id", teamId, teamName, teamLogo, url, type, caption, at, expires, removed
    }
}

struct PulseStoryView: Codable {
    static let collection = "pulse_story_views"
    let storyId: String
    let visitorKey: String
    let day: String
    var legacy: Bool? = nil
}

extension PulseCommunityController {
    struct StoryPublic: Content {
        let id: String
        let teamId: UUID
        let teamName: String
        let teamLogo: String
        let url: String
        let type: String
        let caption: String
        let at: Date
        let expires: Date
        init(_ story: PulseStory) {
            id = story.id; teamId = story.teamId; teamName = story.teamName; teamLogo = story.teamLogo
            url = story.url; type = story.type; caption = story.caption; at = story.at; expires = story.expires
        }
    }
    struct StoryTeam: Content { let id: UUID; let name: String; let logo: String }
    struct OwnStories: Content { let team: StoryTeam; let stories: [StoryPublic] }
    struct StoryRequest: Content {
        let action: String
        let teamIds: [UUID]?
        let storyIds: [String]?
        let storyId: String?
        let visitor: String?
    }
    struct StoryUpload: Content { let data: String; let mime: String; let caption: String? }
    struct ViewState: Content { let counts: [String: Int]; let seen: [String: Bool] }
    struct ViewReceipt: Content { let count: Int; let seen: Bool }
    struct AdminStory: Content { let story: StoryPublic; let removed: Bool; let views: Int }
    struct HistoricalViews: Content { let teamId: String; let teamName: String; let views: Int }
    struct StoryDashboard: Content { let stories: [AdminStory]; let historicalViews: Int; let legacyTeams: [HistoricalViews] }
    struct LegacyStoryView: Content { let teamId: String; let userId: String; let day: String }
    struct ImportReceipt: Content { let accepted: Int }

    static func storyIdIsValid(_ id: String) -> Bool {
        id.range(of: #"^[a-zA-Z0-9-]{8,64}$"#, options: .regularExpression) != nil
    }
    static func storyDay(_ instant: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Europe/Vienna")!; f.dateFormat = "yyyy-MM-dd"
        return f.string(from: instant)
    }
    static func visitorKey(_ visitor: String) throws -> String {
        guard visitor.range(of: #"^(anon:[a-z0-9]{16,40}|[A-Za-z0-9_-]{8,128})$"#, options: .regularExpression) != nil else { throw Abort(.badRequest, reason: "Ungültige Besucherkennung.") }
        return PulseStore.key(visitor)
    }

    func activeStories(req: Request, teamIds: [UUID]? = nil) async throws -> [PulseStory] {
        var filter: Document = ["removed": false, "expires": ["$gt": Date()] as Document]
        if let teamIds { filter["teamId"] = ["$in": teamIds.map(\.uuidString)] as Document }
        return try await PulseStore(db: req.db).collection(PulseStory.collection).find(filter, as: PulseStory.self)
            .sort(["at": 1]).limit(1200).allResults().get()
    }
    func publicStories(req: Request) async throws -> Response {
        let input = try req.content.decode(StoryRequest.self)
        let store = PulseStore(db: req.db)
        if input.action == "list" {
            guard (input.teamIds?.count ?? 0) <= 80 else { throw Abort(.badRequest) }
            return try await activeStories(req: req, teamIds: input.teamIds).map(StoryPublic.init).encodeResponse(for: req)
        }
        let visitor = try Self.visitorKey(input.visitor ?? "")
        let today = Self.storyDay()
        let collection = try store.collection(PulseStoryView.collection)
        if input.action == "view" {
            guard let id = input.storyId, UUID(uuidString: id) != nil,
                  let story = try await store.collection(PulseStory.collection).findOne(["_id": id, "removed": false, "expires": ["$gt": Date()] as Document], as: PulseStory.self).get() else { throw Abort(.notFound) }
            let view = PulseStoryView(storyId: story.id, visitorKey: visitor, day: today)
            try await store.save(view, collection: PulseStoryView.collection, id: PulseStore.key(story.id, visitor, today), insertOnly: true)
            let count = try await collection.count(["storyId": story.id]).get()
            return try await ViewReceipt(count: count, seen: true).encodeResponse(for: req)
        }
        guard input.action == "views", let ids = input.storyIds, ids.count <= 80, ids.allSatisfy(Self.storyIdIsValid) else { throw Abort(.badRequest) }
        let rows = try await collection.find(["storyId": ["$in": ids] as Document], as: PulseStoryView.self).allResults().get()
        var counts: [String: Int] = [:], seen: [String: Bool] = [:]
        for row in rows {
            counts[row.storyId, default: 0] += 1
            if row.visitorKey == visitor && row.day == today { seen[row.storyId] = true }
        }
        return try await ViewState(counts: counts, seen: seen).encodeResponse(for: req)
    }

    func storyTeams(req: Request) async throws -> [StoryTeam] {
        let user = try req.auth.require(User.self)
        let id = try user.requireID()
        let teams = try await Team.query(on: req.db).filter(\.$user.$id == id).all()
        return teams.compactMap { team in team.id.map { StoryTeam(id: $0, name: team.teamName, logo: team.logo) } }.sorted { $0.name < $1.name }
    }

    func ownStories(req: Request) async throws -> OwnStories {
        let id = try req.parameters.require("teamId", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(id, req: req)
        return try await .init(team: .init(id: id, name: team.teamName, logo: team.logo), stories: activeStories(req: req, teamIds: [id]).map(StoryPublic.init))
    }

    static func storyFile(_ input: StoryUpload) throws -> (File, String) {
        let mime = input.mime.lowercased()
        let extensions = ["image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "video/mp4": "mp4", "video/quicktime": "mov", "video/webm": "webm"]
        guard let ext = extensions[mime] else { throw Abort(.badRequest, reason: "Bitte JPG, PNG, WebP, MP4, MOV oder WebM auswählen.") }
        let encoded = input.data.hasPrefix("data:") ? String(input.data.split(separator: ",", maxSplits: 1).last ?? "") : input.data
        guard encoded.count <= 16 * 1024 * 1024, let data = Data(base64Encoded: encoded), !data.isEmpty, data.count <= 12 * 1024 * 1024 else { throw Abort(.badRequest, reason: "Ungültige Datei (max. 12 MB).") }
        let prefix = Array(data.prefix(12))
        let valid: Bool
        switch ext {
        case "jpg": valid = prefix.starts(with: [0xff, 0xd8, 0xff])
        case "png": valid = prefix.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        case "webp": valid = prefix.starts(with: "RIFF".utf8) && prefix.dropFirst(8).starts(with: "WEBP".utf8)
        case "webm": valid = prefix.starts(with: [0x1a, 0x45, 0xdf, 0xa3])
        default: valid = prefix.dropFirst(4).starts(with: "ftyp".utf8)
        }
        guard valid else { throw Abort(.badRequest, reason: "Dateiformat stimmt nicht mit dem Inhalt überein.") }
        return (File(data: ByteBuffer(bytes: data), filename: "story.\(ext)"), mime.hasPrefix("video/") ? "video" : "image")
    }

    func postStory(req: Request) async throws -> StoryPublic {
        let id = try req.parameters.require("teamId", as: UUID.self)
        let team = try await requireOwnedTeam(id, req: req)
        let input = try req.content.decode(StoryUpload.self)
        guard (input.caption?.count ?? 0) <= 200 else { throw Abort(.badRequest) }
        let (file, type) = try Self.storyFile(input)
        let store = PulseStore(db: req.db)
        let lock = try store.collection("pulse_story_locks")
        // Pre-create the lock row. Then acquire using an atomic, expiring lease.
        try await MongoCommentaryStore(database: req.db).update("pulse_story_locks", query: ["_id": id.uuidString], changes: ["$setOnInsert": ["until": Date.distantPast] as Document], upsert: true)
        let owner = UUID().uuidString
        let acquired = try await lock.findOneAndUpdate(where: ["_id": id.uuidString, "until": ["$lte": Date()] as Document], to: ["$set": ["until": Date().addingTimeInterval(120), "owner": owner] as Document]).execute().get()
        guard acquired.ok == 1, acquired.value != nil else { throw Abort(.conflict, reason: "Story wird gerade hochgeladen. Bitte erneut versuchen.") }
        func release() async {
            _ = try? await lock.updateOne(where: ["_id": id.uuidString, "owner": owner], to: ["$set": ["until": Date.distantPast] as Document]).get()
        }
        do {
            guard try await activeStories(req: req, teamIds: [id]).count < 15 else { throw Abort(.tooManyRequests, reason: "Maximal 15 aktive Storys pro Mannschaft.") }
            let storyId = UUID().uuidString
            let firebase = req.application.firebaseManager
            try await firebase.authenticate().get()
            let url = try await firebase.uploadFile(file: file, to: "team_stories/\(id)/\(storyId)/\(file.filename)").get()
            let now = Date()
            let story = PulseStory(id: storyId, teamId: id, teamName: team.teamName, teamLogo: team.logo, url: url, type: type,
                caption: (input.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines), at: now, expires: now.addingTimeInterval(86400), removed: false)
            try await store.save(story, collection: PulseStory.collection, id: storyId, insertOnly: true)
            await release()
            return .init(story)
        } catch { await release(); throw error }
    }

    func removeOwnStory(req: Request) async throws -> HTTPStatus {
        let team = try req.parameters.require("teamId", as: UUID.self)
        _ = try await requireOwnedTeam(team, req: req)
        return try await removeStory(req: req, team: team)
    }
    func moderateStory(req: Request) async throws -> HTTPStatus { try await removeStory(req: req, team: nil) }
    private func removeStory(req: Request, team: UUID?) async throws -> HTTPStatus {
        let id = try req.parameters.require("storyId", as: UUID.self).uuidString
        var filter: Document = ["_id": id]
        if let team { filter["teamId"] = team.uuidString }
        let result = try await PulseStore(db: req.db).collection(PulseStory.collection).findOneAndUpdate(where: filter, to: ["$set": ["removed": true] as Document]).execute().get()
        guard result.ok == 1, result.value != nil else { throw Abort(.notFound) }
        return .ok
    }
    func adminStories(req: Request) async throws -> StoryDashboard {
        let store = PulseStore(db: req.db)
        let stories = try await store.collection(PulseStory.collection).find([:], as: PulseStory.self).sort(["at": -1]).limit(500).allResults().get()
        let views = try await store.collection(PulseStoryView.collection).find([:], as: PulseStoryView.self).allResults().get()
        let counts = Dictionary(grouping: views, by: \.storyId).mapValues(\.count)
        let historical = views.filter { $0.legacy == true }
        let historicalCounts = Dictionary(grouping: historical, by: \.storyId).mapValues(\.count)
        let teamIds = historicalCounts.keys.compactMap(UUID.init(uuidString:))
        let teams = teamIds.isEmpty ? [] : try await Team.query(on: req.db).filter(\.$id ~~ teamIds).all()
        let names = Dictionary(uniqueKeysWithValues: teams.compactMap { team in team.id.map { ($0.uuidString, team.teamName) } })
        let history = historicalCounts.map { HistoricalViews(teamId: $0.key, teamName: names[$0.key] ?? "–", views: $0.value) }.sorted { $0.views > $1.views }
        return .init(stories: stories.map { .init(story: .init($0), removed: $0.removed, views: counts[$0.id] ?? 0) }, historicalViews: historical.count, legacyTeams: history)
    }
    func importViews(req: Request) async throws -> ImportReceipt {
        let rows = try req.content.decode([LegacyStoryView].self)
        guard rows.count <= 500 else { throw Abort(.badRequest) }
        let store = PulseStore(db: req.db)
        for row in rows {
            guard Self.storyIdIsValid(row.teamId), row.day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { throw Abort(.badRequest) }
            let visitor = try Self.visitorKey(row.userId)
            try await store.save(PulseStoryView(storyId: row.teamId, visitorKey: visitor, day: row.day, legacy: true), collection: PulseStoryView.collection, id: PulseStore.key(row.teamId, visitor, row.day), insertOnly: true)
        }
        return .init(accepted: rows.count)
    }
}
