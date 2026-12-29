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
            addGoals(goals)
        }

        mutating func addGoals(_ goals: [MatchEvent]) {
            for goal in goals where goal.ownGoal != true {
                if let id = goal.$player.id { players[id, default: 0] += 1 }
            }
        }
    }

    private static func scorerLookup(_ allGoals: [MatchEvent], db: Database) async throws -> [UUID: Scorer] {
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
        return scorerByID
    }

    // Older stored recaps kept only four scorers. Use only the fixtures in this card.
    static func goalNames(_ events: [MatchEvent], db: Database) async throws -> [UUID: String] {
        guard !events.isEmpty else { return [:] }
        return try await scorerLookup(events, db: db).mapValues(\.title)
    }

    static func completeScorers(_ recap: Recap, db: Database) async throws -> [Item] {
        let saved = recap.matchdayScorers
        guard saved.count == 4, saved.reduce(0, { $0 + ($1.total ?? 0) }) < recap.goals,
              !recap.results.isEmpty else { return saved }
        let ids = recap.results.map(\.id)
        let goals = try await MatchEvent.query(on: db).filter(\.$match.$id ~~ ids)
            .filter(\.$type == .goal).all()
        var totals = Totals()
        totals.addGoals(goals)
        guard totals.players.count > saved.count else { return saved }
        let names = try await scorerLookup(goals, db: db)
        let ranked = rank(totals.players, before: [:], gain: [:], limit: nil) { id in
            names[id].map { Item(id: id, title: $0.title, image: $0.image) }
                ?? saved.first { $0.id == id }
        }
        return ranked.count > saved.count ? ranked : saved
    }

    static func generate(_ input: Backfill, db: Database, now: Date = Date(), notify: Request? = nil, scheduledFor: Date? = nil) async throws -> BackfillResult {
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
        guard !kinds.isEmpty, kinds.isSubset(of: generatedKinds.union([.spotlight])) else { throw Abort(.badRequest) }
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
        let finished: [GameStatus] = [.completed, .submitted, .done, .abbgebrochen, .cancelled]
        let activeCalendar = calendar
        // Select seasons with games in the requested period, then read their history once for cumulative totals.
        let candidates = try await Match.query(on: db).filter(\.$season.$id ~~ Array(seasonByID.keys).map(Optional.some))
            .filter(\.$status ~~ finished).group(.or) { query in
                query.group(.and) {
                    $0.filter(Match.FieldKeys.date, .greaterThanOrEqual, from).filter(Match.FieldKeys.date, .lessThan, end)
                }
                query.group(.and) {
                    $0.filter(Match.FieldKeys.secondHalfEndDate, .greaterThanOrEqual, from)
                        .filter(Match.FieldKeys.secondHalfEndDate, .lessThan, end)
                }
            }.all().filter(TeamStatisticsService.countsAsResult)
        let seasonIDs = Array(Set(candidates.compactMap { $0.$season.id }))
        guard !seasonIDs.isEmpty else { return .init(posts: 0, from: input.from, to: formatter.string(from: to)) }
        let matches = try await Match.query(on: db).filter(\.$season.$id ~~ seasonIDs.map(Optional.some))
            .filter(\.$status ~~ finished).filter(Match.FieldKeys.date, .lessThan, end)
            .with(\.$homeTeam).with(\.$awayTeam).all()
        let rows = matches.compactMap { match -> MatchRow? in
            guard TeamStatisticsService.countsAsResult(match), let kickoff = match.details.date else { return nil }
            let available = max(kickoff, match.secondHalfEndDate ?? kickoff)
            return available < end ? MatchRow(match: match, date: available) : nil
        }.sorted { ($0.date, $0.match.id?.uuidString ?? "") < ($1.date, $1.match.id?.uuidString ?? "") }
        let matchIDs = rows.compactMap { $0.match.id }
        let allGoals = !kinds.isDisjoint(with: [.players, .recap, .spotlight]) && !matchIDs.isEmpty
            ? try await MatchEvent.query(on: db).filter(\.$match.$id ~~ matchIDs).filter(\.$type == .goal).all() : []
        let goals = Dictionary(grouping: allGoals, by: { $0.$match.id })
        let scorerByID = try await scorerLookup(allGoals, db: db)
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
            let periods = Dictionary(grouping: selected) { activeCalendar.dateInterval(of: .weekOfYear, for: $0.date)?.start ?? firstWeek }
                .sorted { $0.key < $1.key }
            for (week, periodRows) in periods {
                guard let last = periodRows.last?.date,
                      let monday = activeCalendar.date(byAdding: .day, value: 7, to: week) else { continue }
                let publication = scheduledFor ?? monday
                let weekKey = formatter.string(from: week)
                let key = input.gameday.map { "round-\($0):" + weekKey } ?? weekKey
                let start = max(week, from)
                let roundNumbers = Array(Set(periodRows.map { $0.match.details.gameday }.filter { $0 > 0 })).sorted()
                let roundLabel = roundNumbers.count == 1 ? "\(roundNumbers[0]). Spieltag"
                    : roundNumbers.map(String.init).joined(separator: ", ")
                let periodLabel = roundNumbers.count > 1 ? "Spieltage " + roundLabel : roundLabel
                var before = Totals(), current = Totals(), gained = Totals()
                for row in history where row.date <= last {
                    let events = row.match.id.flatMap { goals[$0] } ?? []
                    current.add(row, goals: events)
                    if row.date < start { before.add(row, goals: events) }
                }
                for row in periodRows {
                    gained.add(row, goals: row.match.id.flatMap { goals[$0] } ?? [])
                }
                let playerItem: (UUID) -> Item? = { id in
                    scorerByID[id].map { Item(id: id, title: $0.title, image: $0.image) }
                }
                for kind in kinds {
                    let items: [Item]
                    let label: String
                    var recap: Recap?
                    switch kind {
                    case .highlights:
                        label = "Highlights"
                        items = periodRows.reversed().compactMap { row -> Item? in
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
                        items = rank(current.players, before: before.players, gain: gained.players, item: playerItem)
                    case .teams:
                        label = "Teamstatistik · Tore"
                        items = rank(current.teams, before: before.teams, gain: gained.teams) { id in
                            teamByID[id].map { Item(id: id, title: $0.teamName, image: $0.logo) }
                        }
                    case .spotlight:
                        label = "Im Fokus"
                        let scorers = rank(gained.players, before: [:], gain: [:], limit: 1, item: playerItem)
                        let played = periodRows.map(\.match).filter { [.completed, .submitted, .done].contains($0.status) }
                        let ids = Set(played.flatMap { [$0.$homeTeam.id, $0.$awayTeam.id] })
                        let top = TeamStatisticsService.table(teams: ids.compactMap { teamByID[$0] }, matches: played).first
                        var picks = scorers.map { Item(id: $0.id, title: $0.title, image: $0.image, subtitle: "Torjäger der Woche", total: $0.total) }
                        if let top {
                            picks.append(Item(id: top.id, title: top.name, image: top.image, subtitle: "Team der Woche",
                                              total: top.points, difference: top.difference))
                        }
                        items = picks
                    case .recap:
                        label = "Spieltag kompakt"
                        let results = periodRows.compactMap { row -> Result? in
                            let match = row.match
                            return match.id.map { Result(id: $0, home: match.homeTeam.teamName, away: match.awayTeam.teamName,
                                homeLogo: match.homeTeam.logo, awayLogo: match.awayTeam.logo,
                                homeScore: match.score.home, awayScore: match.score.away) }
                        }
                        let availableMatches = history.filter { $0.date <= last }.map(\.match)
                        let earlierMatches = history.filter { $0.date < start }.map(\.match)
                        let teamIDs = Set(availableMatches.flatMap { [$0.$homeTeam.id, $0.$awayTeam.id] })
                        let teams = teamIDs.compactMap { teamByID[$0] }
                        let previous = TeamStatisticsService.table(teams: teams, matches: earlierMatches)
                        let previousByID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
                        let standings = TeamStatisticsService.table(teams: teams, matches: availableMatches).map { row in
                            let previous = previousByID[row.id]
                            let previousRank = previous.flatMap { $0.wins + $0.draws + $0.losses > 0 ? $0.ranking : nil }
                            return Item(id: row.id, title: row.name, image: row.image, total: row.points,
                                gain: row.points - (previous?.points ?? 0), rankChange: previousRank.map { $0 - row.ranking },
                                rank: row.ranking, played: row.wins + row.draws + row.losses, difference: row.difference)
                        }
                        let weekendScorers = rank(gained.players, before: [:], gain: [:], limit: nil, item: playerItem)
                        let seasonScorers = rank(current.players, before: before.players, gain: gained.players, limit: nil, item: playerItem)
                        recap = Recap(league: league.name, matchdays: roundNumbers, results: results, standings: standings,
                                      matchdayScorers: weekendScorers, seasonScorers: seasonScorers,
                                      goals: results.reduce(0) { $0 + $1.homeScore + $1.awayScore })
                        items = Array(standings.prefix(4))
                    default: continue
                    }
                    let id = "\(seasonID.uuidString):\(key):\(kind.rawValue)"
                    if items.isEmpty {
                        // Replace a previously generated card if corrected source data no longer qualifies.
                        _ = try await store(db).collection(entries).deleteOne(where: ["_id": id]).get()
                        continue
                    }
                    let title = [label, league.name, periodLabel].filter { !$0.isEmpty }.joined(separator: " · ")
                    try await save(Post(id: id, kind: kind, date: publication, leagueId: leagueId, title: title, items: items, recap: recap), db: db)
                    if let req = notify, kind == .recap, recap != nil, publication <= now {
                        await ContentNotice.publication(key: "recap:" + id, league: leagueId,
                            title: "Neuer Spieltagsrückblick", body: title,
                            data: ["type": "league.recap", "path": "/home-feed-recap?id=" + id], req: req)
                    }
                    count += 1
                }
            }
        }
        return .init(posts: count, from: input.from, to: formatter.string(from: to))
    }

    private static func rank(_ totals: [UUID: Int], before: [UUID: Int], gain: [UUID: Int], limit: Int? = 4, item: (UUID) -> Item?) -> [Item] {
        let previousRanks = before.map { (id, value) in (id, before.values.filter { $0 > value }.count + 1) }
        let places = Dictionary(uniqueKeysWithValues: previousRanks)
        let ranked = totals.filter { $0.value > 0 }.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key.uuidString < $1.key.uuidString
        }.compactMap { entry -> Item? in
            guard var row = item(entry.key) else { return nil }
            let place = totals.values.filter { $0 > entry.value }.count + 1
            row.total = entry.value
            row.rank = place
            row.gain = gain[entry.key] ?? 0
            row.rankChange = places[entry.key].map { $0 - place }
            return row
        }
        return limit.map { Array(ranked.prefix($0)) } ?? ranked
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
        var failure: Error?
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
                if rule.kind == .newsletter {
                    let config = CommentaryConfiguration.load()
                    let attempts = "attempts:" + key
                    try await store.update(HomeFeed.settings, query: ["_id": attempts],
                        changes: ["$setOnInsert": ["count": 0] as Document], upsert: true)
                    let reserved = try await store.modify(HomeFeed.settings,
                        query: ["_id": attempts, "count": ["$lt": config.maxAttempts] as Document],
                        changes: ["$inc": ["count": 1] as Document])
                    guard reserved != nil else {
                        try await store.releaseSlot("home-feed:" + key, owner: owner)
                        continue
                    }
                    try await WeeklyColumn.publish(week: current, now: now, db: db, client: context.application.client, config: config)
                } else {
                    _ = try await HomeFeed.generate(.init(from: from, to: formatter.string(from: lastDay), kinds: [rule.kind]), db: db, now: now,
                        notify: Request(application: context.application, on: context.application.eventLoopGroup.next()), scheduledFor: due)
                }
                try await store.update(HomeFeed.settings, query: ["_id": key], changes: ["$setOnInsert": ["finishedAt": now]], upsert: true)
            } catch {
                try? await store.releaseSlot("home-feed:" + key, owner: owner)
                failure = error
                context.application.logger.error("Home feed failed: \(key)")
                continue
            }
            try await store.releaseSlot("home-feed:" + key, owner: owner)
        }
        if let failure { throw failure }
    }
}

struct HomeFeedBackfillCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "from", help: "First result date in Europe/Vienna (YYYY-MM-DD).")
        var from: String

        @Option(name: "to", help: "Last result date in Europe/Vienna (defaults to today).")
        var to: String?
    }

    var help: String { "Create or refresh historical home feed cards from recorded match results." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let result = try await HomeFeed.generate(.init(from: signature.from, to: signature.to), db: context.application.db)
        context.console.print("Home feed: \(result.posts) cards saved for \(result.from) through \(result.to).")
    }
}
