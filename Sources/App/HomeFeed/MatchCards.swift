import Fluent
import MongoKitten
import Vapor

extension HomeFeed {
    struct Goal: Content {
        let minute: Int
        let name: String
        let side: String?
        let ownGoal: Bool
    }

    static func topScorers(_ goals: [MatchEvent], names: [UUID: String]) -> [Item] {
        let credited = goals.filter { $0.type == .goal && $0.ownGoal != true }
        let counts = Dictionary(grouping: credited.compactMap { $0.$player.id }, by: { $0 }).mapValues(\.count)
        return counts.compactMap { id, count -> Item? in
            guard let name = names[id], !name.isEmpty else { return nil }
            return Item(id: id, title: name, total: count)
        }.sorted {
            if $0.total != $1.total { return ($0.total ?? 0) > ($1.total ?? 0) }
            if $0.title != $1.title { return $0.title < $1.title }
            return $0.id.uuidString < $1.id.uuidString
        }.prefix(2).map { $0 }
    }

    // Enrich just the requested page. The cursor continues to count weekly posts.
    static func matchCards(_ posts: [Post], db: Database, detail: Bool) async throws -> [Post] {
        let ids = Set(posts.flatMap { post -> [UUID] in
            if post.kind == .preview { return post.items.map(\.id) }
            return post.recap?.results.map(\.id) ?? []
        })
        guard !ids.isEmpty else { return posts }
        let matches = try await Match.query(on: db).filter(\.$id ~~ Array(ids))
            .with(\.$homeTeam).with(\.$awayTeam).all()
        let byID = Dictionary(uniqueKeysWithValues: matches.compactMap { m in m.id.map { ($0, m) } })
        let finished = matches.filter { [.completed, .submitted, .done].contains($0.status) }
        let keys = Set(finished.compactMap { m -> String? in
            guard let season = m.$season.id else { return nil }
            return CommentaryJobService.articleID(target: "season:\(season):gameday:\(m.details.gameday)")
        })
        var stories = [UUID: IndividualReport]()
        let repository = store(db)
        if !keys.isEmpty {
            let articles = try await repository.collection(CommentaryArticle.schema)
                .find(["_id": ["$in": Array(keys)] as Document], as: CommentaryArticle.self).allResults().get()
            let published = Set(articles.filter { $0.publishedReports != nil }.map(\.id))
            for article in articles {
                for report in article.publishedReports ?? [] { stories[report.id] = report }
            }
            let missing = finished.compactMap { m -> String? in
                guard let season = m.$season.id else { return nil }
                let key = CommentaryJobService.articleID(target: "season:\(season):gameday:\(m.details.gameday)")
                return published.contains(key) ? nil : m.id?.uuidString
            }
            if !missing.isEmpty {
                let historical = try await repository.collection("match_detail_reports")
                    .find(["_id": ["$in": missing] as Document], as: IndividualReport.self).allResults().get()
                for report in historical { stories[report.id] = report }
            }
        }
        let finishedIDs = finished.compactMap(\.id)
        let goals = detail && !finishedIDs.isEmpty ? try await MatchEvent.query(on: db)
            .filter(\.$match.$id ~~ finishedIDs).filter(\.$type == .goal).all() : []
        let byMatch = Dictionary(grouping: goals, by: { $0.$match.id })
        let names = try await goalNames(goals, db: db)
        return posts.map { original in
            var post = original
            if post.kind == .preview, let id = post.items.first?.id, let m = byID[id] {
                post.items[0].homeLogo = m.homeTeam.logo
                post.items[0].awayLogo = m.awayTeam.logo
                post.items[0].home = m.homeTeam.teamName
                post.items[0].away = m.awayTeam.teamName
            }
            if var recap = post.recap {
                recap.results = recap.results.map { result in
                    var row = result
                    guard let m = byID[row.id], post.id.hasPrefix((m.$season.id?.uuidString ?? "") + ":"),
                          m.score.home == row.homeScore, m.score.away == row.awayScore else { return row }
                    row.status = m.status.rawValue
                    if let story = stories[row.id], story.matches(m) {
                        row.report = detail ? story.text : previewExcerpt(story.text, title: story.title)
                    }
                    if detail {
                        let events = (byMatch[row.id] ?? []).sorted { ($0.halfNumber, $0.minute) < ($1.halfNumber, $1.minute) }
                        row.scorers = topScorers(events, names: names)
                        row.events = events.map { event in
                            Goal(minute: event.minute, name: event.$player.id.flatMap { names[$0] } ?? event.name ?? "Tor",
                                 side: TeamStatisticsService.scoringAssignment(for: event, in: m)?.rawValue,
                                 ownGoal: event.ownGoal == true)
                        }
                    }
                    return row
                }
                post.recap = recap
            }
            return post
        }
    }
}
