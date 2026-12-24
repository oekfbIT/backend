import Fluent
import MongoKitten
import Queues
import Vapor

extension HomeFeed {
    private struct MatchRow {
        let match: Match
        let date: Date
    }

    private struct Scorer {
        let title: String
        let image: String?
    }

    private struct Totals {
        var players: [UUID: Int] = [:]
        var teams: [UUID: Int] = [:]

        mutating func add(_ row: MatchRow, goals: [MatchEvent]) {
            let score = row.match.score
            teams[row.match.$homeTeam.id, default: 0] += score.home
            teams[row.match.$awayTeam.id, default: 0] += score.away
            for goal in goals where goal.ownGoal != true {
                if let id = goal.$player.id { players[id, default: 0] += 1 }
            }
        }
    }

    static func generate(_ input: Backfill, db: Database, now: Date = Date()) async throws -> BackfillResult {
        let formatter = formatter()
        let from = try day(input.from)
        let to = try input.to.map(day) ?? calendar.startOfDay(for: now)
        guard from <= to, to <= now, let endDay = calendar.date(byAdding: .day, value: 1, to: to),
              let firstWeek = calendar.dateInterval(of: .weekOfYear, for: from)?.start,
              (calendar.dateComponents([.day], from: from, to: to).day ?? 0) <= 366
        else { throw Abort(.badRequest, reason: "Zeitraum bis heute und höchstens 367 Kalendertage wählen.") }
        guard input.gameday.map({ $0 > 0 && input.leagueId != nil }) ?? true else {
            throw Abort(.badRequest, reason: "Für einen Spieltag bitte eine Liga auswählen.")
        }
        let kinds = Set(input.kinds ?? Array(generatedKinds))
        guard !kinds.isEmpty, kinds.isSubset(of: generatedKinds) else { throw Abort(.badRequest) }
        let leagues = try await League.query(on: db).filter(\.$visibility == true).all()
        let leagueByID = Dictionary(uniqueKeysWithValues: leagues.compactMap { league in league.id.map { ($0, league) } })
        if let league = input.leagueId, leagueByID[league] == nil { throw Abort(.notFound, reason: "Liga nicht gefunden.") }
        var seasonsQuery = Season.query(on: db)
        if let id = input.seasonId { seasonsQuery = seasonsQuery.filter(\.$id == id) }
        let seasons = try await seasonsQuery.all().filter { season in
            guard let league = season.$league.id, leagueByID[league] != nil else { return false }
            return input.leagueId == nil || league == input.leagueId
        }
        let seasonByID = Dictionary(uniqueKeysWithValues: seasons.compactMap { season in season.id.map { ($0, season) } })
        if input.seasonId != nil && seasons.isEmpty { throw Abort(.notFound, reason: "Saison nicht gefunden.") }
        guard !seasons.isEmpty else { return .init(posts: 0, from: input.from, to: formatter.string(from: to)) }
        let end = min(endDay, now)
        let finished: [GameStatus] = [.completed, .submitted, .done]
        // Select seasons with games in the requested period, then read their history once for cumulative totals.
        let candidates = try await Match.query(on: db).filter(\.$season.$id ~~ Array(seasonByID.keys).map(Optional.some))
            .filter(\.$status ~~ finished).filter(Match.FieldKeys.date, .greaterThanOrEqual, from)
            .filter(Match.FieldKeys.date, .lessThan, end).all()
        let seasonIDs = Array(Set(candidates.compactMap { $0.$season.id }))
        guard !seasonIDs.isEmpty else { return .init(posts: 0, from: input.from, to: formatter.string(from: to)) }
        let matches = try await Match.query(on: db).filter(\.$season.$id ~~ seasonIDs.map(Optional.some))
            .filter(\.$status ~~ finished).filter(Match.FieldKeys.date, .lessThan, end)
            .with(\.$homeTeam).with(\.$awayTeam).all()
        let rows = matches.compactMap { match in match.details.date.map { MatchRow(match: match, date: $0) } }
            .sorted { ($0.date, $0.match.id?.uuidString ?? "") < ($1.date, $1.match.id?.uuidString ?? "") }
        let matchIDs = rows.compactMap { $0.match.id }
        let allGoals = kinds.contains(.players) && !matchIDs.isEmpty
            ? try await MatchEvent.query(on: db).filter(\.$match.$id ~~ matchIDs).filter(\.$type == .goal).all() : []
        let goals = Dictionary(grouping: allGoals, by: { $0.$match.id })
        let scorerIDs = Array(Set(allGoals.compactMap { $0.$player.id }))
        let liveScorers = scorerIDs.isEmpty ? [] : try await Player.query(on: db).filter(\.$id ~~ scorerIDs).all()
        var scorerByID = Dictionary(uniqueKeysWithValues: liveScorers.compactMap { player in
            player.id.map { ($0, Scorer(title: player.name, image: player.image)) }
        })
        for goal in allGoals {
            if let id = goal.$player.id, scorerByID[id] == nil, let name = goal.name {
                scorerByID[id] = Scorer(title: name, image: goal.image)
            }
        }
        let eligibleIDs = candidates.compactMap(\.id)
        let clips = kinds.contains(.highlights) && !eligibleIDs.isEmpty
            ? try await MatchClip.query(on: db).filter(\.$matchID ~~ eligibleIDs).filter(\.$videoURL != nil).sort(\.$eventSecond).all() : []
        let clipsByMatch = Dictionary(grouping: clips.filter { $0.videoURL?.isEmpty == false }, by: \.matchID)
        var teamByID: [UUID: Team] = [:]
        for row in rows {
            teamByID[row.match.$homeTeam.id] = row.match.homeTeam
            teamByID[row.match.$awayTeam.id] = row.match.awayTeam
        }
        let grouped = Dictionary(grouping: rows, by: { $0.match.$season.id })
        var count = 0
        for seasonID in seasonIDs {
            guard let season = seasonByID[seasonID], let leagueId = season.$league.id,
                  let league = leagueByID[leagueId], let history = grouped[seasonID] else { continue }
            let selected = history.filter { $0.date >= from && $0.date < end && (input.gameday == nil || $0.match.details.gameday == input.gameday) }
            let periods: [(key: String, start: Date, rows: [MatchRow])]
            if let round = input.gameday, let start = selected.first?.date {
                periods = [("round-\(round)", start, selected)]
            } else {
                periods = Dictionary(grouping: selected) { calendar.dateInterval(of: .weekOfYear, for: $0.date)?.start ?? firstWeek }
                    .sorted { $0.key < $1.key }.map { (formatter.string(from: $0.key), max($0.key, from), $0.value) }
            }
            for period in periods {
                guard let last = period.rows.last?.date else { continue }
                var before = Totals(), current = Totals(), gained = Totals()
                for row in history where row.date <= last {
                    let events = row.match.id.flatMap { goals[$0] } ?? []
                    current.add(row, goals: events)
                    if row.date < period.start { before.add(row, goals: events) }
                }
                for row in period.rows {
                    gained.add(row, goals: row.match.id.flatMap { goals[$0] } ?? [])
                }
                for kind in kinds {
                    let items: [Item]
                    let label: String
                    switch kind {
                    case .highlights:
                        label = "Highlights"
                        items = period.rows.reversed().compactMap { row -> Item? in
                            let match = row.match
                            guard let id = match.id else { return nil }
                            let clips = clipsByMatch[id] ?? []
                            guard !clips.isEmpty || match.highlightSummaryVideoURL?.isEmpty == false else { return nil }
                            let thumbnail = (clips.first { $0.type == "goal" && $0.thumbnailURL != nil } ?? clips.first)?.thumbnailURL
                            return .init(id: id, title: "\(match.homeTeam.teamName) \(match.score.displayText) \(match.awayTeam.teamName)",
                                         image: thumbnail, subtitle: "\(match.details.gameday). Spieltag",
                                         homeLogo: match.homeTeam.logo, awayLogo: match.awayTeam.logo)
                        }.prefix(4).map { $0 }
                    case .players:
                        label = "Torjäger"
                        items = rank(current.players, before: before.players, gain: gained.players) { id in
                            scorerByID[id].map { Item(id: id, title: $0.title, image: $0.image) }
                        }
                    case .teams:
                        label = "Teamstatistik · Tore"
                        items = rank(current.teams, before: before.teams, gain: gained.teams) { id in
                            teamByID[id].map { Item(id: id, title: $0.teamName, image: $0.logo) }
                        }
                    default: continue
                    }
                    let id = "\(seasonID.uuidString):\(period.key):\(kind.rawValue)"
                    if items.isEmpty {
                        // Replace a previously generated card if corrected source data no longer qualifies.
                        _ = try await store(db).collection(entries).deleteOne(where: ["_id": id]).get()
                        continue
                    }
                    let title = [label, league.name, input.gameday.map { "\($0). Spieltag" }].compactMap { $0 }.joined(separator: " · ")
                    try await save(Post(id: id, kind: kind, date: last, leagueId: leagueId, title: title, items: items), db: db)
                    count += 1
                }
            }
        }
        return .init(posts: count, from: input.from, to: formatter.string(from: to))
    }

    private static func rank(_ totals: [UUID: Int], before: [UUID: Int], gain: [UUID: Int], item: (UUID) -> Item?) -> [Item] {
        let previousRanks = before.map { (id, value) in (id, before.values.filter { $0 > value }.count + 1) }
        let places = Dictionary(uniqueKeysWithValues: previousRanks)
        return totals.filter { $0.value > 0 }.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key.uuidString < $1.key.uuidString
        }.compactMap { entry -> Item? in
            guard var row = item(entry.key) else { return nil }
            let place = totals.values.filter { $0 > entry.value }.count + 1
            row.total = entry.value
            row.gain = gain[entry.key] ?? 0
            row.rankChange = places[entry.key].map { $0 - place }
            return row
        }.prefix(4).map { $0 }
    }
}

struct HomeFeedWeeklyJob: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        let db = context.application.db
        let now = Date()
        let calendar = HomeFeed.calendar
        let formatter = HomeFeed.formatter()
        let schedule = try await HomeFeed.schedule(db)
        guard !schedule.rules.isEmpty,
              let current = calendar.dateInterval(of: .weekOfYear, for: now)?.start,
              let start = calendar.date(byAdding: .day, value: -7, to: current),
              let lastDay = calendar.date(byAdding: .day, value: -1, to: current)
        else { return }
        let store = HomeFeed.store(db)
        for rule in schedule.rules {
            guard let dueDay = calendar.date(byAdding: .day, value: rule.weekday - 1, to: current),
                  let due = calendar.date(bySettingHour: rule.hour, minute: 0, second: 0, of: dueDay), now >= due
            else { continue }
            let from = formatter.string(from: start)
            let key = "weekly:\(from):\(rule.kind.rawValue)"
            if try await store.collection(HomeFeed.settings).findOne(["_id": key]).get() != nil { continue }
            let owner = UUID().uuidString
            guard try await store.acquireSlot("home-feed:" + key, owner: owner, now: now, lease: 600) else { continue }
            do {
                _ = try await HomeFeed.generate(.init(from: from, to: formatter.string(from: lastDay), kinds: [rule.kind]), db: db, now: now)
                try await store.update(HomeFeed.settings, query: ["_id": key], changes: ["$setOnInsert": ["finishedAt": now]], upsert: true)
            } catch {
                try? await store.releaseSlot("home-feed:" + key, owner: owner)
                throw error
            }
            try await store.releaseSlot("home-feed:" + key, owner: owner)
        }
    }
}
