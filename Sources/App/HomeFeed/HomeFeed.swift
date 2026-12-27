import Fluent
import MongoKitten
import Queues
import Vapor

enum HomeFeed {
    static let entries = "app_home_feed"
    static let settings = "app_home_feed_settings"

    enum Kind: String, Content, CaseIterable {
        case news, highlights, players, teams, sponsor, preview, report, recap, matchReport = "match_report"
    }

    struct Item: Content {
        let id: UUID
        let title: String
        var image: String? = nil
        var subtitle: String? = nil
        var total: Int? = nil
        var gain: Int? = nil
        var rankChange: Int? = nil
        var homeLogo: String? = nil
        var awayLogo: String? = nil
        var rank: Int? = nil
        var played: Int? = nil
        var difference: Int? = nil
    }

    struct Post: Content {
        let id: String
        let kind: Kind
        let date: Date
        let leagueId: UUID?
        let title: String
        var items: [Item] = []
        var sponsor: Sponsor? = nil
        var recap: Recap? = nil
    }

    struct Result: Content {
        let id: UUID
        let home: String
        let away: String
        let homeLogo: String
        let awayLogo: String
        let homeScore: Int
        let awayScore: Int
    }

    struct Review: Content {
        let id: UUID
        let title: String
        let html: String
    }

    struct Recap: Content {
        var reviews: [Review]? = nil
        let league: String
        let matchdays: [Int]
        let results: [Result]
        let standings: [Item]
        var matchdayScorers: [Item]
        let seasonScorers: [Item]
        let goals: Int
    }

    struct Page: Content {
        let posts: [Post]
        let nextOffset: Int?
    }

    struct Sponsor: Content {
        let key: String
        let title: String
        let date: String
        let image: String
        let logo: String
        var articleId: UUID? = nil
        var url: String? = nil
        var leagueId: UUID? = nil
        let enabled: Bool
    }

    struct Rule: Content {
        let kind: Kind
        let weekday: Int  // ISO Monday = 1
        let hour: Int
    }

    struct Schedule: Content {
        let rules: [Rule]
    }

    struct Backfill: Content {
        let from: String
        var to: String? = nil
        var leagueId: UUID? = nil
        var seasonId: UUID? = nil
        var gameday: Int? = nil
        var kinds: [Kind]? = nil
    }

    struct BackfillResult: Content {
        let posts: Int
        let from: String
        let to: String
    }

    static let generatedKinds: Set<Kind> = [.highlights, .players, .teams, .recap]

    static func register(publicRoutes: RoutesBuilder, adminRoutes: RoutesBuilder) {
        publicRoutes.get("home-feed", "match-report", ":id", use: readMatchReport)
        publicRoutes.get("home-feed", use: read)
        publicRoutes.get("home-feed", "recap", ":id", use: readRecap)
        let admin = adminRoutes.grouped("home-feed")
        admin.post("backfill", use: backfill)
        admin.get("schedule", use: getSchedule)
        admin.put("schedule", use: setSchedule)
        admin.get("sponsors", use: sponsors)
        admin.put("sponsors", use: setSponsor)
    }

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        return calendar
    }

    static func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    static func day(_ value: String) throws -> Date {
        let formatter = formatter()
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else {
            throw Abort(.badRequest, reason: "Datum im Format JJJJ-MM-TT eingeben.")
        }
        return date
    }

    static func store(_ db: Database) -> MongoCommentaryStore { .init(database: db) }

    @Sendable static func readRecap(_ req: Request) async throws -> Post {
        let id = try req.parameters.require("id")
        guard id.utf8.count <= 120,
              let post = try await store(req.db).collection(entries).findOne(["_id": id, "kind": Kind.recap.rawValue], as: Post.self).get(),
              post.date <= Date(), var recap = post.recap,
              let leagueId = post.leagueId,
              try await League.find(leagueId, on: req.db)?.visibility == true else { throw Abort(.notFound) }
        recap.matchdayScorers = try await completeScorers(recap, db: req.db)
        // Generated recap IDs start with the season UUID. Read published news, never draft copy.
        if let prefix = id.split(separator: ":").first, let season = UUID(uuidString: String(prefix)),
           let key = try BSONEncoder().encodePrimitive(season) {
            let scope: Document = ["context.seasonID": key, "context.kind": CommentaryKind.gameDaySummary.rawValue]
            let summaries = try await store(req.db).collection(CommentaryArticle.schema)
                .find(scope, as: CommentaryArticle.self).allResults().get()
            let ids = summaries.filter { recap.matchdays.contains($0.context.gameday) }
                .sorted { $0.context.gameday < $1.context.gameday }.compactMap(\.publishedNewsID)
            if !ids.isEmpty {
                let news = try await NewsItem.query(on: req.db).filter(\.$id ~~ ids).filter(\.$created <= Date()).all()
                recap.reviews = ids.compactMap { articleID in
                    guard let story = news.first(where: { $0.id == articleID }),
                          let title = story.title, let html = story.text, !html.isEmpty else { return nil }
                    return Review(id: articleID, title: title, html: html)
                }
            }
        }
        var detail = post
        detail.recap = recap
        return detail
    }

    static func previewExcerpt(_ text: String, title: String) -> String? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix(title) {
            body = String(body.dropFirst(title.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let excerpt = body.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !excerpt.isEmpty else { return nil }
        guard excerpt.count > 360 else { return excerpt }
        let prefix = excerpt.prefix(360)
        return String(prefix.prefix(upTo: prefix.lastIndex(of: " ") ?? prefix.endIndex)) + "…"
    }

    @Sendable static func readMatchReport(_ req: Request) async throws -> IndividualReport {
        let id = try req.parameters.require("id", as: UUID.self)
        guard let match = try await Match.find(id, on: req.db), let sid = match.$season.id,
              let season = try await Season.find(sid, on: req.db), let league = season.$league.id,
              try await League.find(league, on: req.db)?.visibility == true else { throw Abort(.notFound) }
        let target = "season:\(sid):gameday:\(match.details.gameday)"
        guard let article = try await store(req.db).article(CommentaryJobService.articleID(target: target)),
              let newsID = article.publishedNewsID, let news = try await NewsItem.find(newsID, on: req.db),
              let date = news.created, date <= Date(),
              let report = article.publishedReports?.first(where: { $0.matches(match) }) else { throw Abort(.notFound) }
        return report
    }

    @Sendable static func read(_ req: Request) async throws -> Page {
        let league = req.query[UUID.self, at: "league_id"]
        let offset = max(0, req.query[Int.self, at: "offset"] ?? 0)
        guard offset <= 2_000 else { throw Abort(.badRequest) }
        let limit = min(30, max(1, req.query[Int.self, at: "limit"] ?? 12))
        let count = offset + limit + 1
        let now = Date()
        let store = store(req.db)
        let showHighlights = try await VeoVisibilityStore(database: req.db).read().showVeoOnApp
        let leagues = try await League.query(on: req.db).filter(\.$visibility == true).all()
        let visibleIDs = Set(leagues.compactMap(\.id))
        if let league, !visibleIDs.contains(league) { return Page(posts: [], nextOffset: nil) }
        var allowedIDs = Document(isArray: true)
        allowedIDs.append(Null())
        for id in league.map({ [$0] }) ?? Array(visibleIDs) {
            if let value = try BSONEncoder().encodePrimitive(id) { allowedIDs.append(value) }
        }
        var filter: Document = ["date": ["$lte": now] as Document]
        filter["leagueId"] = ["$in": allowedIDs] as Document
        var hiddenKinds: [String] = []
        if !showHighlights { hiddenKinds.append(Kind.highlights.rawValue) }
        if req.query[Bool.self, at: "include_recaps"] != true { hiddenKinds.append(Kind.recap.rawValue) }
        if !hiddenKinds.isEmpty { filter["kind"] = ["$nin": hiddenKinds] as Document }
        filter["sponsor.enabled"] = ["$ne": false] as Document
        let saved = try await store.collection(entries).find(filter, as: Post.self)
            .sort(["date": -1, "kind": 1, "id": 1]).limit(count).allResults().get()
        let leagueCode = leagues.first { $0.id == league && league != nil }?.code
        var query = NewsItem.query(on: req.db).filter(\.$created <= now)
        if league != nil {
            let code = leagueCode ?? "__no_league__"
            let tags = Array(Set([code, code.lowercased(), code.uppercased(), "allgemein", "Allgemein", "all", ""]))
            query = query.group(.or) { group in
                group.filter(\.$tag ~~ tags).filter(\.$tag == nil)
            }
        }
        let news = try await query.sort(\.$created, .descending).sort(\.$id).limit(count).all()
        var newsIDs = Document(isArray: true)
        for id in news.compactMap(\.id) {
            if let value = try BSONEncoder().encodePrimitive(id) { newsIDs.append(value) }
        }
        let reports = try await store.collection(CommentaryArticle.schema)
            .find(["publishedNewsID": ["$in": newsIDs] as Document], as: CommentaryArticle.self).allResults().get()
        let reportIDs = Set(reports.compactMap(\.publishedNewsID))
        let articles = news.compactMap { article -> Post? in
            guard let id = article.id, let date = article.created, let title = article.title, !title.isEmpty else { return nil }
            let kind: Kind = reportIDs.contains(id) ? .report : .news
            return Post(id: "news:" + id.uuidString, kind: kind, date: date, leagueId: nil,
                        title: title, items: [.init(id: id, title: title, image: article.image)])
        }
        let previewFilter: Document = [
            "context.kind": CommentaryKind.matchPreview.rawValue,
            "publishedPreview.status": CommentaryStatus.published.rawValue,
            "publishedPreview.generatedAt": ["$lte": now] as Document
        ]
        var scopedPreviews = previewFilter
        if league != nil { scopedPreviews["context.leagueCode"] = leagueCode ?? "__no_league__" }
        else { scopedPreviews["context.leagueCode"] = ["$in": leagues.compactMap(\.code)] as Document }
        let pending = try await Match.query(on: req.db).filter(\.$status == .pending)
            .field(\.$id).all()
        var pendingIDs = Document(isArray: true)
        for match in pending {
            if let id = match.id, let key = try BSONEncoder().encodePrimitive(id) { pendingIDs.append(key) }
        }
        scopedPreviews["context.matchID"] = ["$in": pendingIDs] as Document
        let previews = try await store.collection(CommentaryArticle.schema).find(scopedPreviews, as: CommentaryArticle.self)
            .sort(["publishedPreview.generatedAt": -1, "_id": 1]).limit(count).allResults().get()
        let previewPosts = previews.compactMap { preview -> Post? in
            guard let matchID = preview.context.matchID, let published = preview.publishedPreview else { return nil }
            let excerpt = previewExcerpt(published.text, title: published.title)
            return Post(id: "preview:" + matchID.uuidString, kind: .preview, date: published.generatedAt,
                        leagueId: nil, title: published.title,
                        items: [.init(id: matchID, title: published.title, subtitle: excerpt)])
        }
        var matchPosts: [Post] = []
        if req.query[Bool.self, at: "include_match_reports"] == true {
            let snapshots = reports.flatMap { $0.publishedReports ?? [] }
            if !snapshots.isEmpty {
                let ids = snapshots.map(\.id)
                let fixtures = try await Match.query(on: req.db).filter(\.$id ~~ ids).with(\.$season).all()
                let byID = Dictionary(uniqueKeysWithValues: fixtures.compactMap { m in m.id.map { ($0, m) } })
                for article in reports {
                    guard let newsID = article.publishedNewsID,
                          let date = news.first(where: { $0.id == newsID })?.created else { continue }
                    for snapshot in article.publishedReports ?? [] {
                        guard let match = byID[snapshot.id], snapshot.matches(match),
                              let lid = match.season?.$league.id, visibleIDs.contains(lid),
                              league == nil || league == lid else { continue }
                        matchPosts.append(.init(id: "match-report:" + snapshot.id.uuidString, kind: .matchReport,
                            date: date, leagueId: lid, title: snapshot.title,
                            items: [.init(id: snapshot.id, title: snapshot.title,
                                subtitle: previewExcerpt(snapshot.text, title: snapshot.title))]))
                    }
                }
            }
        }
        let ordered = (saved + articles + previewPosts + matchPosts).sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            return $0.id < $1.id
        }
        return Page(posts: Array(ordered.dropFirst(offset).prefix(limit)), nextOffset: ordered.count > offset + limit ? offset + limit : nil)
    }

    @Sendable static func getSchedule(_ req: Request) async throws -> Schedule {
        try await schedule(req.db)
    }

    static func schedule(_ db: Database) async throws -> Schedule {
        try await store(db).collection(settings).findOne(["_id": "weekly"], as: Schedule.self).get() ?? Schedule(rules: [])
    }

    @Sendable static func setSchedule(_ req: Request) async throws -> Schedule {
        let schedule = try req.content.decode(Schedule.self)
        guard Set(schedule.rules.map(\.kind)).count == schedule.rules.count,
              schedule.rules.allSatisfy({ generatedKinds.contains($0.kind) && (1...7).contains($0.weekday) && (0...23).contains($0.hour) })
        else { throw Abort(.badRequest, reason: "Je Statistik- oder Highlight-Widget ist ein Wochentermin möglich.") }
        try await store(req.db).update(settings, query: ["_id": "weekly"],
                                       changes: ["$set": try BSONEncoder().encode(schedule)], upsert: true)
        return schedule
    }

    @Sendable static func sponsors(_ req: Request) async throws -> [Sponsor] {
        try await store(req.db).collection(entries).find(["kind": Kind.sponsor.rawValue], as: Post.self)
            .sort(["date": -1]).limit(100).allResults().get().compactMap(\.sponsor)
    }

    @Sendable static func setSponsor(_ req: Request) async throws -> Sponsor {
        let sponsor = try req.content.decode(Sponsor.self)
        let date = try day(sponsor.date)
        guard !sponsor.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sponsor.title.count <= 160, sponsor.key.range(of: "^[a-z0-9-]{1,60}$", options: .regularExpression) != nil,
              https(sponsor.image), https(sponsor.logo), (sponsor.articleId != nil) != (sponsor.url != nil),
              sponsor.url.map(https) ?? true else { throw Abort(.badRequest, reason: "Sponsor-Karte oder Ziel ungültig.") }
        if let article = sponsor.articleId, try await NewsItem.find(article, on: req.db) == nil { throw Abort(.notFound, reason: "Newsartikel nicht gefunden.") }
        if let league = sponsor.leagueId, try await League.find(league, on: req.db) == nil { throw Abort(.notFound, reason: "Liga nicht gefunden.") }
        let post = Post(id: "sponsor:" + sponsor.key, kind: .sponsor, date: date, leagueId: sponsor.leagueId,
                        title: sponsor.title, sponsor: sponsor)
        try await save(post, db: req.db)
        return sponsor
    }

    private static func https(_ value: String) -> Bool {
        guard value.count <= 2048, let url = URLComponents(string: value) else { return false }
        return url.scheme == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    static func save(_ post: Post, db: Database) async throws {
        var fields = try BSONEncoder().encode(post)
        fields["leagueId"] = fields["leagueId"] ?? Null()
        try await store(db).update(entries, query: ["_id": post.id], changes: ["$set": fields], upsert: true)
    }

    @Sendable static func backfill(_ req: Request) async throws -> BackfillResult {
        try await generate(req.content.decode(Backfill.self), db: req.db)
    }
}
