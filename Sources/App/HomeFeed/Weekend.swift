import Fluent
import Vapor

extension HomeFeed {
    struct Fixture: Content {
        let id: UUID
        let league: String
        let leagueID: UUID
        let kickoff: Date
        let result: Result
        var homeRank: Int?
        var awayRank: Int?
        var gap: Int?
        var previous: String?
    }

    struct WeekendLeague {
        let league: League
        let games: [Match]
        let table: [TableItem]
        let history: [Match]
    }

    static func weekendLeagues(week: Date, leagueID: UUID?, analysis: Bool, db: Database) async throws -> [WeekendLeague] {
        let start = calendar.date(byAdding: .day, value: 5, to: week)!
        let end = calendar.date(byAdding: .day, value: 7, to: week)!
        let seasons = try await Season.query(on: db).filter(\.$primary == true).with(\.$league).all()
        var visible = [UUID: League]()
        for season in seasons {
            if let league = season.league, league.visibility == true, let id = season.id,
               leagueID == nil || league.id == leagueID { visible[id] = league }
        }
        guard !visible.isEmpty else { return [] }
        let matches = try await Match.query(on: db).filter(\.$season.$id ~~ visible.keys.map(Optional.some))
            .filter(Match.FieldKeys.date, .greaterThanOrEqual, start)
            .filter(Match.FieldKeys.date, .lessThan, end)
            .with(\.$homeTeam).with(\.$awayTeam).all()
        let byLeague = Dictionary(grouping: matches) { $0.$season.id.flatMap { visible[$0]?.id } }
        var groups = [WeekendLeague]()
        for (key, games) in byLeague {
            guard let id = key, let league = visible.values.first(where: { $0.id == id }) else { continue }
            let ids = visible.filter { $0.value.id == id }.keys.map(Optional.some)
            let history = analysis ? try await Match.query(on: db).filter(\.$season.$id ~~ ids)
                .filter(Match.FieldKeys.date, .lessThan, start).all().filter(TeamStatisticsService.countsAsResult) : []
            let teams = analysis ? try await Team.query(on: db).filter(\.$league.$id == id).all() : []
            groups.append(.init(league: league, games: games, table: TeamStatisticsService.table(teams: teams, matches: history), history: history))
        }
        return groups.sorted { $0.league.name < $1.league.name }
    }

    @Sendable static func weekend(_ req: Request) async throws -> [Fixture] {
        let now = Date()
        let week = calendar.dateInterval(of: .weekOfYear, for: now)!.start
        let friday = calendar.date(byAdding: .day, value: 4, to: week)!
        guard now >= calendar.date(bySettingHour: 18, minute: 0, second: 0, of: friday)! else { return [] }
        let analysis = calendar.isDate(now, inSameDayAs: friday)
        let groups = try await weekendLeagues(week: week, leagueID: req.query[UUID.self, at: "league_id"], analysis: analysis, db: req.db)
        var rows = [Fixture]()
        for group in groups {
            for m in group.games {
                guard let id = m.id, let leagueID = group.league.id, let kickoff = m.details.date else { continue }
                let home = m.$homeTeam.id, away = m.$awayTeam.id
                let h = group.table.first { $0.id == home }, a = group.table.first { $0.id == away }
                let result = Result(id: id, home: m.homeTeam.teamName, away: m.awayTeam.teamName,
                    homeLogo: m.homeTeam.logo, awayLogo: m.awayTeam.logo, homeScore: m.score.home,
                    awayScore: m.score.away, status: m.status.rawValue)
                var row = Fixture(id: id, league: group.league.name, leagueID: leagueID, kickoff: kickoff, result: result)
                if let h, let a, h.wins + h.draws + h.losses > 0, a.wins + a.draws + a.losses > 0 {
                    row.homeRank = h.ranking
                    row.awayRank = a.ranking
                    row.gap = abs(h.points - a.points)
                }
                if let last = group.history.filter({ Set([$0.$homeTeam.id, $0.$awayTeam.id]) == Set([home, away]) })
                    .max(by: { ($0.details.date ?? .distantPast) < ($1.details.date ?? .distantPast) }) {
                    row.previous = last.$homeTeam.id == home ? last.score.displayText : "\(last.score.away):\(last.score.home)"
                }
                rows.append(row)
            }
        }
        return rows.sorted { ($0.kickoff, $0.id.uuidString) < ($1.kickoff, $1.id.uuidString) }
    }
}
