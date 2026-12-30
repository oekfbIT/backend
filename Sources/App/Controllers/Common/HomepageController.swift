import Vapor
import Fluent

final class HomepageController: RouteCollection {
    let path: String

    init(path: String) {
        self.path = path
    }

    func boot(routes: RoutesBuilder) throws {
        try setupRoutes(on: routes)
    }

    func setupRoutes(on app: RoutesBuilder) throws {
        let route = app.grouped(PathComponent(stringLiteral: path))

        route.get("leagueList", use: fetchLeagueList)
        route.get("byCode", ":code", "homepage", use: fetchHomepage)
        route.get(":id", "homepage", "livescore", use: fetchLivescore)
        route.get(":id", "homepage", "clubs", use: fetchLeagueClubs)
        route.get("homepage", "clubs", ":id", use: fetchClub)
        route.get("homepage", "clubs", "players", ":playerID", use: fetchPlayerDetail)
        route.get(":id", "homepage", "news", use: fetchLeagueNews)
        route.get("homepage", "news", ":id", use: ArticleViews.detail)
        route.get("homepage", "season", ":seasonID", use: fetchNewsItem)

        route.get("homepage", ":id", "tabelle", use: getLeagueTable)
        route.get(":id", "homepage", "matches", use: fetchLeagueMatches)
        route.get("match", ":id", "details", use: fetchMatchDetail)

        route.get(":id", "homepage", "goalLeaderBoard", use: getGoalLeaderBoard)
        route.get(":id", "homepage", "redCardLeaderBoard", use: getRedCardLeaderBoard)
        route.get(":id","homepage", "yellowCardLeaderBoard", use: getYellowCardLeaderBoard)

        route.post("homepage", "register", use: register)
        route.post("homepage", "register", "v2") { req async throws -> HTTPStatus in
            try await TeamRegistrationController(path: "registrations").submit(req: req, pulse: true)
        }
    }

    // MARK: - Homepage Data

    func fetchLeagueList(req: Request) throws -> EventLoopFuture<[PublicLeagueOverview]> {
        return League.query(on: req.db)
            .filter(\.$visibility == true)
            .all().mapEach { league in
            PublicLeagueOverview(
                id: league.id,
                state: league.state,
                code: league.code,
                logo: league.logo,
                teamcount: league.teamcount,
                name: league.name,
                visibility: league.visibility
            )
        }
    }

    func fetchHomepage(req: Request) throws -> EventLoopFuture<PublicHomepageLeague> {
        guard let leagueCode = req.parameters.get("code", as: String.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league code")
        }

        return findLeague(byCode: leagueCode, db: req.db)
            .flatMap { league in
                // Start all async fetches
                let teamsFuture = self.fetchTeams(for: league, db: req.db)
                let newsFuture = self.fetchNewsItems(for: league, code: leagueCode, db: req.db)
                let seasonsFuture = self.fetchSeasonsWithMatches(for: league, db: req.db)

                return teamsFuture.and(newsFuture).and(seasonsFuture).flatMap { result in
                    let (teams, newsItems, seasons) = (result.0.0, result.0.1, result.1)

                    let upcomingMatches = self.getUpcomingMatches(from: seasons)
                    let publicTeams = self.mapTeamsToPublic(teams)
                    let upcomingMatchesShort = self.mapMatchesToShort(upcomingMatches)

                    return req.eventLoop.future(
                        PublicHomepageLeague(
                            data: league.homepagedata,
                            teams: publicTeams,
                            news: newsItems,
                            upcoming: upcomingMatchesShort
                        )
                    )
                }
            }
    }

    // MARK: - Helper Methods for fetchHomepage

    private func findLeague(byCode code: String, db: Database) -> EventLoopFuture<League> {
        return League.query(on: db)
            .filter(\League.$code == code)
            .first()
            .unwrap(or: Abort(.notFound, reason: "League not found"))
            .flatMapThrowing { league in
                guard PublicHomepageAccess.allows(code: league.code, visibility: league.visibility) else {
                    throw Abort(.notFound, reason: "League not found")
                }
                return league
            }
    }

    private func fetchTeams(for league: League, db: Database) -> EventLoopFuture<[Team]> {
        return league.$teams.query(on: db)
            .with(\.$players)
            .all()
    }

    private func fetchNewsItems(for league: League, code: String, db: Database) -> EventLoopFuture<[NewsItem]> {
        return NewsItem.query(on: db)
            .group(.or) { group in
                group.filter(\NewsItem.$tag == code)
                group.filter(\NewsItem.$tag == "Alle")
            }
            .sort(\.$created, .descending)
            .all()
    }

    private func fetchSeasonsWithMatches(for league: League, db: Database) -> EventLoopFuture<[Season]> {
        return league.$seasons.query(on: db)
            .with(\.$matches) { match in
                match.with(\.$homeTeam)
                     .with(\.$awayTeam)
            }
            .all()
    }

    private func getUpcomingMatches(from seasons: [Season]) -> [Match] {
        let allMatches = seasons.flatMap { $0.matches }
        let now = Date.viennaNow
        guard let nextWeek = Calendar.current.date(byAdding: .day, value: 6, to: now) else { return [] }

        return allMatches.filter { match in
            guard let matchDate = match.details.date else { return false }
            return matchDate >= now && matchDate <= nextWeek
        }
    }

    private func mapTeamsToPublic(_ teams: [Team]) -> [PublicTeamShort] {
        return teams.map { team in
            PublicTeamShort(
                id: team.id,
                sid: team.sid,
                logo: team.logo,
                points: team.points,
                teamName: team.teamName
            )
        }
    }

    private func mapMatchesToShort(_ matches: [Match]) -> [PublicMatchShort] {
        return matches.map { match in
            PublicMatchShort(
                id: match.id,
                details: match.details,
                homeBlanket: MiniBlankett(
                    id: match.$homeTeam.id,
                    logo: match.homeBlanket?.logo,
                    name: match.homeBlanket?.name
                ),
                awayBlanket: MiniBlankett(
                    id: match.$awayTeam.id,
                    logo: match.awayBlanket?.logo,
                    name: match.awayBlanket?.name
                ),
                score: match.score,
                status: match.status
            )
        }
    }

    // MARK: - Other Handlers

    func fetchLeagueClubs(req: Request) throws -> EventLoopFuture<[PublicTeamShort]> {
        guard let leagueID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league ID")
        }
        return League.find(leagueID, on: req.db)
            .unwrap(or: Abort(.notFound, reason: "League not found"))
            .flatMap { league in
                league.$teams.query(on: req.db)
                    .with(\.$players)
                    .all()
                    .map { teams in
                        teams.map { team in
                            PublicTeamShort(
                                id: team.id,
                                sid: team.sid,
                                logo: team.logo,
                                points: team.points,
                                teamName: team.teamName
                            )
                        }
                    }
            }
    }

    func fetchClub(req: Request) throws -> EventLoopFuture<PublicTeamFull> {
        guard let teamID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing team ID")
        }

        return Team.find(teamID, on: req.db)
            .unwrap(or: Abort(.notFound, reason: "Team not found"))
            .flatMap { team in
                // Players (no per-player stats needed for MiniPlayer)
                let playersFuture: EventLoopFuture<[MiniPlayer]> = team.$players.query(on: req.db).filter(\.$bank != true).filter(\.$frozenHistoryTargetID == nil).all()
                    .map { players in
                        players.captainFirst.map { p in
                            MiniPlayer(
                                id: p.id,
                                sid: p.sid,
                                image: p.image,
                                name: p.name,
                                number: p.number,
                                nationality: p.nationality,
                                position: p.position,
                                eligibility: p.eligibility,
                                blockdate: p.effectiveBlockdate,
                                status: p.status,
                                isCaptain: p.isCaptain
                            )
                        }
                    }

                // Team stats pair (all + primary season)
                let statsPairFuture = self.getTeamStatsPair(teamID: teamID, db: req.db)

                return playersFuture.and(statsPairFuture).and(team.resolvedCoverImage(on: req.db)).map { result in
                    let ((publicPlayers, statsPair), coverImage) = result

                    return PublicTeamFull(
                        id: team.id,
                        sid: team.sid,
                        leagueCode: team.leagueCode,
                        points: statsPair.season.totalPoints,
                        logo: team.logo,
                        coverimg: coverImage,
                        teamName: team.teamName,
                        foundationYear: team.foundationYear,
                        membershipSince: team.membershipSince,
                        averageAge: team.averageAge,
                        coach: team.coach?.asPublic(),
                        altCoach: team.altCoach?.asPublic(),
                        president: team.president?.asPublic(),
                        captain: team.captain,
                        trikot: team.trikot,
                        players: publicPlayers,
                        stats: statsPair // TeamStatsPair
                    )
                }
            }
    }

    func fetchLivescore(req: Request) throws -> EventLoopFuture<[PublicMatch]> {
        return Match.query(on: req.db)
            .filter(\.$status ~~ [.first, .second, .halftime])
            .with(\.$season) { seasonQuery in
                seasonQuery.with(\.$league)
            }
            .with(\.$homeTeam)
            .with(\.$awayTeam)
            .with(\.$events)
            .all()
            .flatMap { LineupProfiles.refresh($0, on: req.db) }
            .map { matches in
                matches.map { match in
                    PublicMatch(
                        id: match.id,
                        details: match.details,
                        referee: match.$referee.wrappedValue?.asPublic(),
                        season: match.$season.wrappedValue,
                        homeBlanket: match.homeBlanket?.asPublic(),
                        awayBlanket: match.awayBlanket?.asPublic(),
                        events: match.events,
                        score: match.score,
                        status: match.status,
                        bericht: match.bericht,
                        firstHalfDate: match.firstHalfStartDate,
                        secondHalfDate: match.secondHalfStartDate,
                        homeTeamId: match.$homeTeam.id,
                        awayTeamId: match.$awayTeam.id
                    )
                }
            }
    }

    func fetchLeagueLivescore(req: Request) throws -> EventLoopFuture<[PublicMatch]> {
        return Match.query(on: req.db)
            .filter(\.$status ~~ [.first, .second, .halftime])
            .with(\.$season) { seasonQuery in
                seasonQuery.with(\.$league)
            }
            .with(\.$homeTeam)
            .with(\.$awayTeam)
            .with(\.$events)
            .all()
            .flatMap { LineupProfiles.refresh($0, on: req.db) }
            .map { matches in
                matches.map { match in
                    PublicMatch(
                        id: match.id,
                        details: match.details,
                        referee: match.$referee.wrappedValue?.asPublic(),
                        season: match.$season.wrappedValue,
                        homeBlanket: match.homeBlanket?.asPublic(),
                        awayBlanket: match.awayBlanket?.asPublic(),
                        events: match.events,
                        score: match.score,
                        status: match.status,
                        bericht: match.bericht,
                        firstHalfDate: match.firstHalfStartDate,
                        secondHalfDate: match.secondHalfStartDate,
                        homeTeamId: match.$homeTeam.id,
                        awayTeamId: match.$awayTeam.id
                    )
                }
            }
    }

    func fetchPlayerDetail(req: Request) throws -> EventLoopFuture<PublicPlayer> {
        guard let playerID = req.parameters.get("playerID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing player ID")
        }
        return Player.find(playerID, on: req.db)
            .unwrap(or: Abort(.notFound, reason: "Player not found"))
            .flatMap { player in
                self.getPlayerStatsBundle(playerID: playerID, db: req.db).map { pairstats in
                    PublicPlayer(
                        id: player.id,
                        sid: player.sid,
                        image: player.image,
                        name: player.name,
                        number: player.number,
                        team: nil,
                        nationality: player.nationality,
                        position: player.position,
                        eligibility: player.eligibility,
                        status: player.status,
                        isCaptain: player.isCaptain,
                        allstats: pairstats.all,
                        seasonstats: pairstats.season
                    )
                }
            }
    }

    func fetchLeagueNews(req: Request) throws -> EventLoopFuture<[NewsItem]> {
        guard let leagueParam = req.parameters.get("id") else {
            throw Abort(.badRequest, reason: "Invalid or missing league ID or code")
        }

        return League.query(on: req.db)
            .group(.or) { group in
                if let leagueID = UUID(uuidString: leagueParam) {
                    group.filter(\.$id == leagueID)
                } else {
                    group.filter(\.$code == leagueParam)
                }
            }
            .first()
            .flatMap { optionalLeague in
                guard let league = optionalLeague else {
                    return req.eventLoop.future(error: Abort(.notFound, reason: "League not found"))
                }

                return NewsItem.query(on: req.db)
                    .group(.or) { group in
                        group.filter(\.$tag == "Alle")
                        if let code = league.code {
                            group.filter(\.$tag == code)
                        }
                        if let lID = league.id?.uuidString {
                            group.filter(\.$tag == lID)
                        }
                    }
                    .all()
            }
    }

    func fetchNewsItem(req: Request) throws -> EventLoopFuture<NewsItem> {
        guard let newsItemID = req.parameters.get("newsItemID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing news item ID")
        }
        return NewsItem.find(newsItemID, on: req.db)
            .unwrap(or: Abort(.notFound, reason: "News item not found"))
    }

    func fetchMatchDetail(req: Request) throws -> EventLoopFuture<PublicMatch> {
        guard let matchID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing match ID")
        }
        return Match.find(matchID, on: req.db)
            .unwrap(or: Abort(.notFound, reason: "Match not found"))
            .flatMap { LineupProfiles.refresh($0, on: req.db) }
            .flatMap { match in
                match.$season.load(on: req.db).and(match.$referee.load(on: req.db)).flatMap { _, _ in
                    match.$events.query(on: req.db)
                        .all()
                        .map { events in
                            PublicMatch(
                                id: match.id,
                                details: match.details,
                                referee: match.$referee.wrappedValue?.asPublic(),
                                season: match.$season.wrappedValue,
                                homeBlanket: match.homeBlanket?.asPublic(),
                                awayBlanket: match.awayBlanket?.asPublic(),
                                events: events,
                                score: match.score,
                                status: match.status,
                                bericht: match.bericht,
                                firstHalfDate: match.firstHalfStartDate,
                                secondHalfDate: match.secondHalfStartDate,
                                homeTeamId: match.$homeTeam.id,
                                awayTeamId: match.$awayTeam.id

                            )
                        }
                }
            }
    }

    func register(req: Request) async throws -> HTTPStatus {
        try await TeamRegistrationController(path: "registrations").register(req: req)
    }

    // MARK: - Leaderboard Handlers

    func getGoalLeaderBoard(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoard(req: req, eventType: .goal)
    }

    func getRedCardLeaderBoard(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoard(req: req, eventType: .redCard)
    }

    func getYellowCardLeaderBoard(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoard(req: req, eventType: .yellowCard)
    }

    private func getLeaderBoard(req: Request, eventType: MatchEventType) -> EventLoopFuture<[LeaderBoard]> {
        guard let leagueID = req.parameters.get("id", as: UUID.self) else {
            return req.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "Invalid or missing league ID"))
        }

        return LeaderboardService.fetch(
            leagueID: leagueID,
            eventType: eventType,
            primaryOnly: true,
            on: req.db
        )
    }

    func getPlayerStatsBundle(playerID: UUID, db: Database) -> EventLoopFuture<PlayerStatsPair> {
        Player.query(on: db)
            .filter(\.$id == playerID)
            .with(\.$team)
            .first()
            .flatMap { player in
                PlayerStatisticsService.calculate(
                    playerID: playerID,
                    activeLeagueID: player?.team?.$league.id,
                    on: db
                )
            }
    }

    func getPlayerStats(playerID: UUID, db: Database) -> EventLoopFuture<PlayerStats> {
        PlayerStatisticsService.calculate(playerID: playerID, on: db).map(\.all)
    }

    func getTeamStats(teamID: UUID, db: Database) -> EventLoopFuture<TeamStats> {
        StatsCacheManager.getTeamStats(for: teamID, on: db)
    }

    func getLeagueTable(req: Request) -> EventLoopFuture<[TableItem]> {
        guard let leagueID = req.parameters.get("id", as: UUID.self) else {
            return req.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "Invalid or missing league ID"))
        }
        return TeamStatisticsService.table(leagueID: leagueID, primaryOnly: true, on: req.db)
    }

    func fetchLeagueMatches(req: Request) throws -> EventLoopFuture<[PublicMatchShort]> {
        guard let leagueID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league ID")
        }

        return Match.query(on: req.db)
            .join(Season.self, on: \Match.$season.$id == \Season.$id)
            .filter(Season.self, \Season.$league.$id == leagueID)
            .with(\.$homeTeam)
            .with(\.$awayTeam)
            .all()
            .map { matches in
                matches.map { match in
                    PublicMatchShort(
                        id: match.id,
                        details: match.details,
                        homeBlanket: MiniBlankett(
                            id: match.$homeTeam.id,
                            logo: match.homeBlanket?.logo,
                            name: match.homeBlanket?.name
                        ),
                        awayBlanket: MiniBlankett(
                            id: match.$awayTeam.id,
                            logo: match.awayBlanket?.logo,
                            name: match.awayBlanket?.name
                        ),
                        score: match.score,
                        status: match.status
                    )
                }
            }
    }

}

// MARK: - Supporting Models

struct PublicLeagueOverview: Content, Codable {
    var id: UUID?
    var state: Bundesland?
    var code: String?
    var logo: String?
    var youtube: String? = nil
    var teamcount: Int?
    var name: String
    var visibility: Bool?
}

struct PublicHomepageLeague: Content, Codable {
    var data: HomepageData?
    var teams: [PublicTeamShort]?
    var news: [NewsItem]?
    var upcoming: [PublicMatchShort]?
}

struct PublicTeam: Content, Codable {
    var id: UUID?
    var sid: String?
    var leagueCode: String?
    var points: Int
    var logo: String
    var coverimg: String?
    var teamName: String
    var shortName: String?
    var foundationYear: String?
    var membershipSince: String?
    var averageAge: String
    var coach: PublicTrainer?
    var altCoach: PublicTrainer?
    var president: PublicTrainer?
    var captain: String?
    var trikot: Trikot
    var stats: TeamStats?
}

struct PublicTeamShort: Content, Codable {
    var id: UUID?
    var sid: String?
    var logo: String
    var points: Int?
    var teamName: String
    var shortName: String?
}


// MARK: - Update PublicTeamFull to use the pair
struct PublicTeamFull: Content, Codable {
    var id: UUID?
    var sid: String?
    var leagueCode: String?
    var points: Int
    var logo: String
    var coverimg: String?
    var teamName: String
    var shortName: String?
    var foundationYear: String?
    var membershipSince: String?
    var averageAge: String
    var coach: PublicTrainer?
    var altCoach: PublicTrainer?
    var president: PublicTrainer?
    var captain: String?
    var trikot: Trikot
    var players: [MiniPlayer]
    var stats: TeamStatsPair?   // <-- was TeamStats?
}

struct MiniPlayer: Content, Codable {
    var id: UUID?
    var sid: String
    var image: String?
    var name: String
    var number: String
    var nationality: String
    var position: String
    var eligibility: PlayerEligibility
    var blockdate: Date?
    var status: Bool?
    var isCaptain: Bool?
    var stats: PlayerStats?
}


struct PublicPlayer: Content, Codable {
    var id: UUID?
    var sid: String
    var image: String?
    var name: String
    var number: String
    var team: PublicTeam?
    var nationality: String
    var position: String
    var eligibility: PlayerEligibility
    var status: Bool?
    var isCaptain: Bool?
    var allstats: PlayerStats?
    var seasonstats: PlayerStats?
    var seasonTransferUsed: Bool?
    var transferable: Bool?
    var linkedProfiles: [PlayerAccounts.Membership]?
}


struct PublicClubPage: Content, Codable {
    let club: PublicTeam
    let fixtures: [PublicMatch]
}

struct PublicMatch: Content, Codable {
    var id: UUID?
    var details: MatchDetails
    var referee: PublicReferee?
    var season: Season?
    var homeBlanket: Blankett?
    var awayBlanket: Blankett?
    var events: [MatchEvent]
    var score: Score
    var status: GameStatus
    var bericht: String?
    var firstHalfDate: Date?
    var secondHalfDate: Date?
    var homeTeamId: UUID? = nil
    var awayTeamId: UUID? = nil
}

struct PublicTrainer: Content, Codable {
    let name: String
    let image: String?
    let nationality: String?
}

struct PublicReferee: Content, Codable {
    let id: UUID?
    let name: String?
    let image: String?
    let nationality: String?
}

extension Trainer {
    func asPublic() -> PublicTrainer {
        PublicTrainer(name: name, image: image, nationality: nationality)
    }
}

extension Referee {
    func asPublic() -> PublicReferee {
        PublicReferee(id: id, name: name, image: image, nationality: nationality)
    }
}

extension Blankett {
    func asPublic() -> Blankett {
        var copy = self
        copy.coach = coach.map { Trainer(name: $0.name, email: nil, image: $0.image, nationality: $0.nationality) }
        copy.altCoach = altCoach.map { Trainer(name: $0.name, email: nil, image: $0.image, nationality: $0.nationality) }
        return copy
    }
}

struct PublicMatchShort: Content, Codable {
    var id: UUID?
    let details: MatchDetails?
    var homeBlanket: MiniBlankett?
    var awayBlanket: MiniBlankett?
    var score: Score?
    var status: GameStatus?
    var firstHalfDate: Date?
    var secondHalfDate: Date?
}

struct MiniBlankett: Codable {
    var shortName: String? = nil
    let id: UUID?
    let logo: String?
    let name: String?
}

struct PlayerStats: Content, Codable {
    var matchesPlayed: Int
    var goalsScored: Int
    var assists: Int = 0
    var redCards: Int
    var yellowCards: Int
    var yellowRedCrd: Int
    var goalsAverage: Double?
}


// MARK: - Stats & Utilities
struct PlayerStatsPair: Content {
    let all: PlayerStats
    let season: PlayerStats
}
