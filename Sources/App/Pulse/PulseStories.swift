import Fluent
import MongoKitten
import Vapor

struct StoryTag: Content {
    let id: UUID
    let name: String
    let image: String?

    static func resolve(_ raw: String?, roster: [StoryTag]) throws -> [StoryTag] {
        guard let raw, !raw.isEmpty else { return [] }
        var seen = Set<UUID>()
        return try raw.components(separatedBy: ",").compactMap { value in
            guard let id = UUID(uuidString: value), let player = roster.first(where: { $0.id == id })
            else { throw Abort(.badRequest, reason: "Bitte nur aktuelle Teammitglieder markieren.") }
            return seen.insert(id).inserted ? player : nil
        }
    }
}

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

    var playerId: UUID? = nil
    var playerName: String? = nil
    var playerImage: String? = nil
    var leagueId: UUID? = nil
    var leagueName: String? = nil
    var uploaderName: String? = nil
    var uploaderSid: String? = nil
    var publisher: UUID? = nil
    var tags: [StoryTag]? = nil
    var thumbnail: String? = nil
    var uploadId: UUID? = nil
    var mediaKey: String? = nil
    var decision: String? = nil
    var reviewedAt: Date? = nil
    var moderator: UUID? = nil
    enum CodingKeys: String, CodingKey {
        case id = "_id"
        case teamId, teamName, teamLogo, url, type, caption, at, expires, removed, playerId, playerName, playerImage,
            leagueId, leagueName, uploaderName, uploaderSid, publisher, tags, thumbnail, uploadId, mediaKey, decision, reviewedAt, moderator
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
        var teamShortName: String?
        let teamLogo: String
        let url: String
        let type: String
        let caption: String
        let at: Date
        let expires: Date
        var playerId: UUID? = nil
        var playerName: String? = nil
        var playerImage: String? = nil
        var leagueId: UUID? = nil
        var leagueName: String? = nil
        var uploaderName: String?
        var uploaderSid: String?
        var uploaderId: UUID?
        var uploaderKind: String?
        let tags: [StoryTag]
        let thumbnail: String?
        var canRemove: Bool?
        init(_ story: PulseStory, access: String = "public", manager: Bool = false, contributor: UUID? = nil) {
            if manager || access == "admin" {
                uploaderName = story.uploaderName ?? story.playerName
                uploaderSid = story.uploaderSid
                uploaderId = story.publisher
            }
            if access == "owner" {
                canRemove = manager || (contributor != nil && story.playerId == contributor)
            }
            if access == "admin" { playerId = story.playerId }
            if access == "owner" || access == "admin" {
                uploaderKind = story.playerId == nil ? "team" : "player"
                playerName = story.playerName ?? (story.playerId == nil ? nil : story.uploaderName)
                playerImage = story.playerImage
            }
            leagueId = story.leagueId
            leagueName = story.leagueName
            id = story.id
            teamId = story.teamId
            teamName = story.teamName
            teamLogo = story.teamLogo
            url = StoryMedia.link(story, access: access)
            tags = story.tags ?? []
            thumbnail = story.thumbnail == nil ? nil : url + (url.contains("?") ? "&" : "?") + "thumbnail=1"
            type = story.type
            caption = story.caption
            at = story.at
            expires = story.expires
        }
    }
    struct StoryTeam: Content {
        let id: UUID
        let name: String
        let logo: String
    }
    struct OwnStories: Content {
        let playerId: UUID?
        let team: StoryTeam
        let stories: [StoryPublic]
        let counts: [String: Int]
        let restriction: String?
        var roster: [StoryTag] = []
    }
    struct StoryRequest: Content {
        let action: String
        let teamIds: [UUID]?
        let storyIds: [String]?
        let storyId: String?
        let visitor: String?
    }
    struct ViewState: Content {
        let counts: [String: Int]
        let seen: [String: Bool]
    }
    struct ViewReceipt: Content {
        let count: Int
        let seen: Bool
    }
    struct AdminStory: Content {
        let story: StoryPublic
        let removed: Bool
        let views: Int
        let days: [String: Int]
        let reports: [StoryReport]
        let publisher: UUID?
        let decision: String?
        let reviewedAt: Date?
        let moderator: UUID?
    }
    struct HistoricalViews: Content {
        let teamId: String
        let teamName: String
        let views: Int
    }
    struct StoryDashboard: Content {
        let stories: [AdminStory]
        let historicalViews: Int
        let legacyTeams: [HistoricalViews]
    }
    struct LegacyStoryView: Content {
        let teamId: String
        let userId: String
        let day: String
    }
    struct ImportReceipt: Content { let accepted: Int }

    static func storyIdIsValid(_ id: String) -> Bool {
        id.range(of: #"^[a-zA-Z0-9-]{8,64}$"#, options: .regularExpression) != nil
    }
    static func storyDay(_ instant: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Europe/Vienna")!
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: instant)
    }
    static func visitorKey(_ visitor: String) throws -> String {
        guard visitor.range(of: #"^(anon:[a-z0-9]{16,40}|[A-Za-z0-9_-]{8,128})$"#, options: .regularExpression) != nil
        else { throw Abort(.badRequest, reason: "Ungültige Besucherkennung.") }
        return PulseStore.key(visitor)
    }

    func activeStories(req: Request, teamIds: [UUID]? = nil) async throws -> [PulseStory] {
        var filter: Document = ["removed": false, "expires": ["$gt": Date()] as Document]
        if let teamIds { filter["teamId"] = ["$in": teamIds.map(\.uuidString)] as Document }
        return try await PulseStore(db: req.db).collection(PulseStory.collection).find(filter, as: PulseStory.self)
            .sort(["at": 1]).allResults().get()
    }
    func publicStories(req: Request) async throws -> Response {
        let input = try req.content.decode(StoryRequest.self)
        let store = PulseStore(db: req.db)
        if input.action == "list" {
            guard (input.teamIds?.count ?? 0) <= 80 else { throw Abort(.badRequest) }
            let stories = try await activeStories(req: req, teamIds: input.teamIds)
            let ids = Array(Set(stories.map(\.teamId)))
            let teams = ids.isEmpty ? [] : try await Team.query(on: req.db).filter(\.$id ~~ ids).all()
            var codes: [UUID: String] = [:]
            for team in teams {
                if let id = team.id { codes[id] = team.shortName }
            }
            return try await stories.map { story in
                var item = StoryPublic(story)
                item.teamShortName = codes[story.teamId]
                return item
            }.encodeResponse(for: req)
        }
        if input.action == "report" { return try await report(req, input: input).encodeResponse(for: req) }
        let visitor = try Self.visitorKey(input.visitor ?? "")
        let today = Self.storyDay()
        let collection = try store.collection(PulseStoryView.collection)
        if input.action == "view" {
            guard let id = input.storyId, UUID(uuidString: id) != nil,
                let story = try await store.collection(PulseStory.collection).findOne(
                    ["_id": id, "removed": false, "expires": ["$gt": Date()] as Document], as: PulseStory.self
                ).get()
            else { throw Abort(.notFound) }
            let view = PulseStoryView(storyId: story.id, visitorKey: visitor, day: today)
            try await store.save(
                view, collection: PulseStoryView.collection, id: PulseStore.key(story.id, visitor, today),
                insertOnly: true)
            let count = try await collection.count(["storyId": story.id]).get()
            return try await ViewReceipt(count: count, seen: true).encodeResponse(for: req)
        }
        guard input.action == "views", let ids = input.storyIds, ids.count <= 80, ids.allSatisfy(Self.storyIdIsValid)
        else { throw Abort(.badRequest) }
        let rows = try await collection.find(["storyId": ["$in": ids] as Document], as: PulseStoryView.self)
            .allResults().get()
        var counts: [String: Int] = [:]
        var seen: [String: Bool] = [:]
        for row in rows {
            counts[row.storyId, default: 0] += 1
            if row.visitorKey == visitor && row.day == today { seen[row.storyId] = true }
        }
        return try await ViewState(counts: counts, seen: seen).encodeResponse(for: req)
    }

    func storyTeams(req: Request) async throws -> [StoryTeam] {
        let user = try req.auth.require(User.self)
        guard user.type == .team || user.type == .manager else { throw Abort(.forbidden) }
        let id = try user.requireID()
        let teams = try await Team.query(on: req.db).filter(\.$user.$id == id).all()
        return teams.compactMap { team in team.id.map { StoryTeam(id: $0, name: team.teamName, logo: team.logo) } }
            .sorted { $0.name < $1.name }
    }

    // Aggregate in Mongo so dashboard memory scales with daily totals, not viewers.
    struct DailyViews: Decodable {
        struct Key: Decodable {
            let story: String
            let day: String
            let legacy: Bool?
        }
        let _id: Key
        let count: Int
    }
    func dailyViews(_ store: PulseStore, ids: [String]? = nil) async throws -> [DailyViews] {
        let filter: Document = ids.map { ["storyId": ["$in": $0] as Document] } ?? [:]
        let key: Document = ["story": "$storyId", "day": "$day", "legacy": "$legacy"]
        return try await store.collection(PulseStoryView.collection).aggregate([
            .init(document: ["$match": filter]),
            .init(document: ["$group": ["_id": key, "count": ["$sum": 1] as Document] as Document]),
        ]).decode(DailyViews.self).allResults().get()
    }

    func adminStories(req: Request) async throws -> StoryDashboard {
        let store = PulseStore(db: req.db)
        let stories = try await store.collection(PulseStory.collection).find([:], as: PulseStory.self).sort(["at": -1])
            .allResults().get()
        let views = try await dailyViews(store)
        let counts = Dictionary(grouping: views.filter { $0._id.legacy != true }, by: \._id.story)
        let reports = try await store.collection("pulse_story_reports").find([:], as: StoryReport.self).allResults()
            .get()
        let grouped = Dictionary(grouping: reports, by: \.storyId)
        let historical = views.filter { $0._id.legacy == true }
        let historicalCounts = Dictionary(grouping: historical, by: \._id.story).mapValues {
            $0.reduce(0) { $0 + $1.count }
        }
        let teamIds = historicalCounts.keys.compactMap(UUID.init(uuidString:))
        let teams = teamIds.isEmpty ? [] : try await Team.query(on: req.db).filter(\.$id ~~ teamIds).all()
        let names = Dictionary(
            uniqueKeysWithValues: teams.compactMap { team in team.id.map { ($0.uuidString, team.teamName) } })
        let history = historicalCounts.map {
            HistoricalViews(teamId: $0.key, teamName: names[$0.key] ?? "–", views: $0.value)
        }.sorted { $0.views > $1.views }
        let rows = stories.map { story -> AdminStory in
            let entries = counts[story.id] ?? []
            return .init(
                story: .init(story, access: "admin"), removed: story.removed,
                views: entries.reduce(0) { $0 + $1.count },
                days: Dictionary(uniqueKeysWithValues: entries.map { ($0._id.day, $0.count) }),
                reports: grouped[story.id] ?? [], publisher: story.publisher, decision: story.decision,
                reviewedAt: story.reviewedAt, moderator: story.moderator)
        }
        return .init(stories: rows, historicalViews: historicalCounts.values.reduce(0, +), legacyTeams: history)
    }
    func importViews(req: Request) async throws -> ImportReceipt {
        let rows = try req.content.decode([LegacyStoryView].self)
        guard rows.count <= 500 else { throw Abort(.badRequest) }
        let store = PulseStore(db: req.db)
        for row in rows {
            guard Self.storyIdIsValid(row.teamId),
                row.day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
            else { throw Abort(.badRequest) }
            let visitor = try Self.visitorKey(row.userId)
            try await store.save(
                PulseStoryView(storyId: row.teamId, visitorKey: visitor, day: row.day, legacy: true),
                collection: PulseStoryView.collection, id: PulseStore.key(row.teamId, visitor, row.day),
                insertOnly: true)
        }
        return .init(accepted: rows.count)
    }
}
