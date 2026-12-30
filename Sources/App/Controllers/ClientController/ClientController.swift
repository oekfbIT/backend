import Vapor
import Fluent 

final class ClientController: RouteCollection {
    let path: String
    
    init(path: String) {
        self.path = path
    }
    
    func boot(routes: RoutesBuilder) throws {
        try setupRoutes(on: routes)
    }
    
    func setupRoutes(on app: RoutesBuilder) throws {
        let route = app.grouped(PathComponent(stringLiteral: path))
        
        route.get("home", "league", ":code", use: fetchHomepageData)
        route.get("selection", use: fetchLeagueSelection)
        route.get("achievements", ":ownerType", ":ownerId", use: AchievementSupport.list)
        route.get("clubs", "league", ":code", use: fetchLeagueClubs)
        route.get("clubs", "detail", ":id", use: fetchClub)
        route.get("teamseaction", "detail", ":id", use: teamSectionClub)
        route.get("club", "trainer", ":id", use: teamTrainer)
        route.get("table", "league", ":code", use: fetchtable)
        route.get("team", "league", ":id", use: fetchLeague)
        route.get("news", "league", ":code", use: fetchNews)
        route.get("news", "strafsenat", use: fetchStrafsenatNews)
        route.get("transfers", use: fetchTransfers)
        route.get("sponsors", use: fetchSponsors)
        route.get("team", ":id", "sponsors", use: TeamSponsorRoutes.publicSponsors)
        route.get("appversion", use: fetchMinimumAppVersion)
        route.post("news", ":id", "views", use: ArticleViews.record)
        route.get("news", "detail", ":id", use: ArticleViews.detail)
        route.get("matches", "league", ":code", use: fetchFirstSeasonMatches)
        // First, define a route that fetches a single match by its ID and includes the events:
        route.get("match", "detail", ":id", use: fetchMatch)
        route.get("match", ":matchId", "standings", use: matchStandings)
        // Explicit screen opens only. Match reads include background score refreshes.
        route.post("match", ":matchId", "views") { req async throws -> HTTPStatus in
            try await VideoPlayback.openMatch(req, source: .homepage)
        }
        route.post("base44", "match", ":matchId", "views") { req async throws -> HTTPStatus in
            try await VideoPlayback.openMatch(req, source: .pulse)
        }
        route.post("app", "match", ":matchId", "views") { req async throws -> HTTPStatus in
            try await VideoPlayback.openMatch(req, source: .app)
        }
        route.get("veo-visibility", use: VeoVisibilityStore.readResponse)
        setupVideoRoutes(on: route.grouped(VeoVisibilityMiddleware(surface: .oldHomepage)), source: .homepage)
        setupVideoRoutes(on: route.grouped("base44").grouped(VeoVisibilityMiddleware(surface: .newDashboard)), source: .pulse)
        setupVideoRoutes(on: route.grouped("app").grouped(VeoVisibilityMiddleware(surface: .app)), source: .app, includeOpponentClips: true)
        route.get("player", "detail", ":id", use: fetchPlayer)
        route.get("player", "stats", ":id", use: fetchPlayerTotals)
        route.get("search", use: search)
        
        route.get("leaderboard", ":id", "goal", use: getGoalLeaderBoardSeason)
        route.get("leaderboard", ":id", "assist", use: getAssistLeaderBoardSeason)
        route.get("leaderboard", ":id", "redCard", use: getRedCardLeaderBoardSeason)
        route.get("leaderboard",":id", "yellowCard", use: getYellowCardLeaderBoardSeason)
        route.get("leaderboard",":id", "yellowRedCard", use: getYellowRedCardLeaderBoardSeason)
        // Explicit public history endpoints; existing routes retain current-season behavior.
        route.get("leaderboard", ":id", "goal", "alltime", use: getGoalLeaderBoard)
        route.get("leaderboard", ":id", "assist", "alltime", use: getAssistLeaderBoard)
        route.get("leaderboard", ":id", "yellowCard", "alltime", use: getYellowCardLeaderBoard)
        route.get("leaderboard", ":id", "redCard", "alltime", use: getRedCardLeaderBoard)
        route.get("leaderboard", ":id", "yellowRedCard", "alltime", use: getYellowRedCardLeaderBoard)

        route.get("blocked", "league", ":code", use: blockedPlayers)
        route.get("suspensions", "league", ":id", use: publicLeagueSuspensions)
        route.get("suspensions", "team", ":id", use: publicTeamSuspensions)
        route.get("livescore",use: getLivescoreShort)
        route.get("team", ":id", "nextmatch", use: getTeamNextmatch)

        // Current season table at the root (not behind `path` group). If you want it under the same group, change to `route.get(...)`.
        route.get("leagues", ":code", "current", "table", use: getcurrentSeasonTable)
        route.get("leagues", ":code", "current", "season", use: getCurrentSeason)
        // e.g. in routes.swift
        route.get("matches", "league", ":code", "primary", use: fetchPrimarySeasonMatches)
        route.get("matches", "league", ":code", "index", use: fetchAllSeasonMatches)
        
//        route.get("leaderboard", ":id", "goal", "primary", use: getGoalLeaderBoardPrimarySeason)
//        route.get("leaderboard", ":id", "redCard", "primary", use: getRedCardLeaderBoardPrimarySeason)
//        route.get("leaderboard", ":id", "yellowCard", "primary", use: getYellowCardLeaderBoardPrimarySeason)
//        route.get("leaderboard", ":id", "yellowRedCard", "primary", use: getYellowRedCardLeaderBoardPrimarySeason)

    }

    struct PublicMinimumAppVersionResponse: Content {
        let minAppVersion: String?
    }

    /// Public bootstrap configuration contains only the minimum supported app
    /// version. The full transfer settings model remains authenticated.
    func fetchMinimumAppVersion(req: Request) async throws -> PublicMinimumAppVersionResponse {
        guard let settings = try await TransferSettings.query(on: req.db).first() else {
            throw Abort(.notFound, reason: "No TransferSettings found.")
        }
        return .init(minAppVersion: settings.minAppVersion)
    }
    
    // MARK: Current Season Table (Primary Season)
    func getCurrentSeason(req: Request) -> EventLoopFuture<CurrentSeasonResponse> {
        guard let code = req.parameters.get("code", as: String.self) else {
            return req.eventLoop.future(error: Abort(.badRequest, reason: "Invalid or missing league code"))
        }

        return fetchLeagueAndCurrentSeason(code, db: req.db).map { _, season in
            CurrentSeasonResponse(id: season.id, name: season.name)
        }
    }

    func getcurrentSeasonTable(req: Request) -> EventLoopFuture<[TableItem]> {
        guard let code = req.parameters.get("code", as: String.self) else {
            return req.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "Invalid or missing league code"))
        }
        return fetchLeagueByCode(code, db: req.db).flatMap { league in
            guard let id = league.id else { return req.eventLoop.makeFailedFuture(Abort(.notFound)) }
            return TeamStatisticsService.table(leagueID: id, primaryOnly: true, on: req.db)
        }
    }
    // MARK: League Selection
    func fetchLeagueSelection(req: Request) throws -> EventLoopFuture<[PublicLeagueOverview]> {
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

    // MARK: League Selection
    func fetchTransfers(req: Request) throws -> EventLoopFuture<[Transfer]> {
        return Transfer.query(on: req.db)
            .filter(\.$status == .angenommen)
            .filter(\.$originName != nil)
            .filter(\.$originImage != nil)
            .all()
    }

    func fetchSponsors(req: Request) async throws -> [PublicSponsor] {
        try await SponsorSupport.all(on: req.db).map(PublicSponsor.init)
    }

    // MARK: Homepage
    func fetchHomepageData(req: Request) throws -> EventLoopFuture<HomepageResponse> {
        guard let leagueCode = req.parameters.get("code", as: String.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league code")
        }
        
        let leagueFuture = fetchHomepageLeagueByCode(leagueCode, db: req.db)
        let teamsFuture = leagueFuture.flatMap { self.fetchTeams(for: $0, db: req.db) }
        let newsFuture = leagueFuture.flatMap { self.fetchLeagueNews(league: $0, code: leagueCode, db: req.db) }
        let seasonsFuture = leagueFuture.flatMap { self.fetchSeasons(for: $0, db: req.db) }
        
        return leagueFuture.flatMap { league in
            teamsFuture.and(newsFuture).and(seasonsFuture).map { result in
                let (teams, newsItems, seasons) = (result.0.0, result.0.1, result.1)
                let upcomingMatches = self.getUpcomingMatchesWithinNext7Days(from: seasons)
                let upcomingMatchesShort = self.mapMatchesToShort(upcomingMatches)
                let publicTeams = self.mapTeamsToPublic(teams)
                
                return HomepageResponse(
                    data: league.homepagedata,
                    teams: publicTeams,
                    news: newsItems,
                    upcoming: upcomingMatchesShort,
                    league: PublicLeagueOverview(
                        id: league.id,
                        state: league.state,
                        code: league.code,
                        logo: league.logo,
                        youtube: league.youtube,
                        teamcount: league.teamcount,
                        name: league.name,
                        visibility: league.visibility
                    )
                )
            }
        }
    }

    // MARK: Club
    func fetchLeagueClubs(req: Request) throws -> EventLoopFuture<[PublicTeamShort]> {
        guard let leagueCode = req.parameters.get("code", as: String.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league code")
        }
        
        return fetchLeagueByCode(leagueCode, db: req.db).flatMap { league in
            self.fetchTeams(for: league, db: req.db).map { teams in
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
    
    // MARK: Table
    func fetchtable(req: Request) -> EventLoopFuture<[TableItem]> {
        guard let code = req.parameters.get("code", as: String.self) else {
            return req.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "Invalid or missing league code"))
        }
        return fetchLeagueByCode(code, db: req.db).flatMap { league in
            guard let id = league.id else { return req.eventLoop.makeFailedFuture(Abort(.notFound)) }
            return TeamStatisticsService.table(leagueID: id, primaryOnly: true, on: req.db)
        }
    }
    
    // MARK: News
    func fetchNews(req: Request) throws -> EventLoopFuture<[NewsItem]> {
        guard let leagueCode = req.parameters.get("code", as: String.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league code")
        }
        
        return fetchLeagueByCode(leagueCode, db: req.db).flatMap { league in
            self.fetchLeagueNews(league: league, code: leagueCode, db: req.db)
        }
    }

    func fetchStrafsenatNews(req: Request) throws -> EventLoopFuture<[NewsItem]> {
        let per = min(max(req.query[Int.self, at: "per"] ?? 250, 1), 250)
        return NewsItem.query(on: req.db)
            .filter(\.$tag == "strafsenat")
            .sort(\.$created, .descending)
            .range(..<per)
            .all()
    }
    
    // MARK: Gameday
    func fetchFirstSeasonMatches(req: Request) throws -> EventLoopFuture<[PublicMatchShort]> {
        guard let leagueCode = req.parameters.get("code", as: String.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league code")
        }

        return fetchLeagueByCode(leagueCode, db: req.db).flatMap { league in
            league.$seasons.query(on: req.db)
                .with(\.$matches) { match in
                    match.with(\.$homeTeam)
                         .with(\.$awayTeam)
                }
                .all()
                .map { seasons in
                    guard let firstSeason = seasons.first else {
                        return []
                    }
                    return self.mapMatchesToShort(firstSeason.matches)
                }
        }
    }
    
    func fetchPrimarySeasonMatches(req: Request) throws -> EventLoopFuture<[PublicMatchShort]> {
        guard let leagueCode = req.parameters.get("code", as: String.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league code")
        }

        return fetchLeagueByCode(leagueCode, db: req.db).flatMap { league in
            league.$seasons.query(on: req.db)
                .filter(\.$primary == true)
                .with(\.$matches) { match in
                    match.with(\.$homeTeam)
                         .with(\.$awayTeam)
                }
                .first()
                .map { season in
                    guard let primarySeason = season else {
                        return []
                    }
                    return self.mapMatchesToShort(primarySeason.matches)
                }
        }
    }
    
    func fetchAllSeasonMatches(req: Request) throws -> EventLoopFuture<[ClientSeasonMatches]> {
        guard let leagueCode = req.parameters.get("code", as: String.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league code")
        }

        return fetchLeagueByCode(leagueCode, db: req.db).flatMap { league in
            league.$seasons.query(on: req.db)
                .with(\.$matches) { match in
                    match.with(\.$homeTeam).with(\.$awayTeam)
                }
                .all()
                .map { seasons in
                    seasons.map { season in
                        ClientSeasonMatches(id: season.id, name: season.name,
                                            primary: season.primary,
                                            matches: self.mapMatchesToShort(season.matches))
                    }
                }
        }
    }

    func matchStandings(req: Request) async throws -> [TableItem] {
        let id = try req.parameters.require("matchId", as: UUID.self)
        guard let match = try await Match.find(id, on: req.db),
              let season = match.$season.id else { throw Abort(.notFound) }
        let fixtures = try await Match.query(on: req.db).filter(\.$season.$id == season).all()
        let participants = Set(fixtures.flatMap { [$0.$homeTeam.id, $0.$awayTeam.id] })
        let teams = try await Team.query(on: req.db).filter(\.$id ~~ Array(participants)).all()
        return TeamStatisticsService.matchdayTable(teams: teams, matches: fixtures, day: match.details.gameday)
    }

    // MARK: Match Detail
    func fetchMatch(req: Request) throws -> EventLoopFuture<PublicMatch> {
        guard let matchID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing match ID")
        }
        return Match.query(on: req.db)
            .filter(\.$id == matchID)
            .with(\.$homeTeam)
            .with(\.$awayTeam)
            .first()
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
                                homeBlanket: self.publicBlanket(match.homeBlanket, team: match.homeTeam),
                                awayBlanket: self.publicBlanket(match.awayBlanket, team: match.awayTeam),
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

    private func fetchMatchesForPlayer(_ playerID: UUID, db: Database) -> EventLoopFuture<[Match]> {
        return Match.query(on: db)
            .all()
            .map { matches in
                matches.filter { match in
                    let homePlayers = match.homeBlanket?.players.map { $0.id } ?? []
                    let awayPlayers = match.awayBlanket?.players.map { $0.id } ?? []
                    return homePlayers.contains(playerID) || awayPlayers.contains(playerID)
                }
            }
    }
    
// MARK: BLOCKED PLAYERS
    func blockedPlayers(req: Request) async throws -> [SperrItem] {
        let leagueCode = try req.parameters.require("code")
        guard let league = try await League.query(on: req.db).filter(\.$code == leagueCode)
            .with(\.$teams) { $0.with(\.$players) }.first() else { return [] }
        let store = DisciplinarySuspensions(db: req.db)
        let now = Date()
        let legacyNow = Date.viennaNow
        let records = try await store.active(for: league.teams.flatMap { $0.players.compactMap(\.id) }, at: now)
        let byPlayer = Dictionary(grouping: records, by: \.playerId)
        var results: [SperrItem] = []
        for team in league.teams {
            guard let teamID = team.id else { continue }
            let hasSelected = team.players.contains { player in
                player.id.flatMap { byPlayer[$0] }?.contains { $0.matchIds != nil } ?? false
            }
            let next = hasSelected ? try await store.nextFixture(for: teamID, at: now) : nil
            for player in team.players {
                guard let id = player.id else { continue }
                let active = byPlayer[id] ?? []
                let relevant = active.filter { record in
                    guard let ids = record.matchIds else { return true }
                    return next?.id.map(ids.contains) ?? false
                }
                let count = relevant.compactMap(\.remainingMatches).max()
                let end = (relevant.compactMap(\.endsAt) + [player.blockdate].compactMap { $0 }.filter { $0 > legacyNow }).max()
                guard count != nil || end != nil else { continue }
                let gameday = relevant.contains { $0.matchIds != nil } ? next?.details.gameday : nil
                results.append(.init(playerName: player.name, playerImage: player.image, playerSid: player.sid,
                                     playerid: id, playerEligibility: PlayerEligibility.Gesperrt.rawValue,
                                     teamName: team.teamName, teamImage: team.logo, teamSid: team.sid,
                                     teamid: teamID, blockdate: end, gameday: gameday, remainingMatches: count))
            }
        }
        return results
    }

    // MARK: Get Team Coach
    func teamTrainer(req: Request) throws -> EventLoopFuture<Response> {
        guard let teamID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing team ID")
        }

        return Team.find(teamID, on: req.db)
            .flatMapThrowing { team in
                guard let coach = team?.coach else {
                    throw Abort(.notFound, reason: "Coach not found for the given team")
                }
                return coach.asPublic()
            }
            .encodeResponse(for: req) // Ensures proper encoding of the response
    }
    
    func getLivescoreShort(req: Request) throws -> EventLoopFuture<[LeagueMatchesShort]> {
        return Match.query(on: req.db)
            .filter(\.$status ~~ [.first, .second, .halftime])
            .with(\.$homeTeam)
            .with(\.$awayTeam)
            .with(\.$season) { seasonQuery in
                seasonQuery.with(\.$league)
            }
            .all()
            .map { matches in
                var leagueMatchesDict = [String: LeagueMatchesShort]()
                
                for match in matches {
                    // Safely unwrap season, then league
                    guard let league = match.season?.league else { continue }
                    let leagueName = league.name ?? "Nicht Gennant"
                    
                    // Initialize the entry in leagueMatchesDict if needed
                    if leagueMatchesDict[leagueName] == nil {
                        leagueMatchesDict[leagueName] = LeagueMatchesShort(matches: [], league: leagueName)
                    }
                    
                    // Build our short match object
                    let short = PublicMatchShort(
                        id: match.id,
                        details: match.details,
                        homeBlanket: MiniBlankett(shortName: match.homeTeam.shortName, id: match.$homeTeam.id, logo: match.homeBlanket?.logo, name: match.homeBlanket?.name),
                        awayBlanket: MiniBlankett(shortName: match.awayTeam.shortName, id: match.$awayTeam.id, logo: match.awayBlanket?.logo, name: match.awayBlanket?.name),
                        score: match.score,
                        status: match.status,
                        firstHalfDate: match.firstHalfStartDate,
                        secondHalfDate: match.secondHalfStartDate
                    )
                    
                    leagueMatchesDict[leagueName]?.matches.append(short)
                }
                
                return Array(leagueMatchesDict.values)
            }
    }

    // Fetch league by code AND its current (primary) season`
    func fetchLeagueAndCurrentSeason(_ code: String, db: Database) -> EventLoopFuture<(League, Season)> {
        // 1) Get the league
        return League.query(on: db)
            .filter(\.$code == code)
            .first()
            .unwrap(or: Abort(.notFound, reason: "League with code \(code) not found"))
            .flatMap { league in
                // 2) Get the season where primary == true
                league.$seasons
                    .query(on: db)
                    .filter(\.$primary == true) // Optional<Bool> field; Fluent handles this
                    .with(\.$matches)           // eager-load matches for later stats
                    .first()
                    .unwrap(or: Abort(.notFound, reason: "No primary season found for league \(code)"))
                    .map { season in (league, season) }
            }
    }

}

extension ClientController {
    // Map DB -> Public DTOs
    private func toPublicShort(_ m: Match) -> PublicMatchShort {
        PublicMatchShort(
            id: m.id,
            details: m.details,
            // Use team relation IDs; take logo/name from the blankets you already store
            homeBlanket: MiniBlankett(
                shortName: m.$homeTeam.value?.shortName,
                id: m.$homeTeam.id,
                logo: m.homeBlanket?.logo,
                name: m.homeBlanket?.name
            ),
            awayBlanket: MiniBlankett(
                shortName: m.$awayTeam.value?.shortName,
                id: m.$awayTeam.id,
                logo: m.awayBlanket?.logo,
                name: m.awayBlanket?.name
            ),
            score: m.score,
            status: m.status,
            firstHalfDate: m.firstHalfStartDate,
            secondHalfDate: m.secondHalfStartDate
        )
    }

    // All matches for a team in a specific season
    private func fetchTeamMatches(inSeason seasonID: UUID, teamID: UUID, db: Database) -> EventLoopFuture<[PublicMatchShort]> {
        Match.query(on: db)
            .filter(\.$season.$id == seasonID)
            .group(.or) { or in
                or.filter(\.$homeTeam.$id == teamID)
                  .filter(\.$awayTeam.$id == teamID)
            }
            .with(\.$homeTeam)
            .with(\.$awayTeam)
            .all()
            .map { $0.map(self.toPublicShort) }
    }

    // MARK: - Club Detail (season-grouped) – updated to use TeamStatsPair
    func fetchClub(req: Request) throws -> EventLoopFuture<ClubDetailResponse> {
        guard let teamID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing team ID")
        }

        let teamFuture = fetchTeam(byID: teamID, db: req.db)
        let coverImageFuture = teamFuture.flatMap { $0.resolvedCoverImage(on: req.db) }
        let leagueFuture = teamFuture.flatMap { self.fetchLeagueForTeam($0, db: req.db) }

        let playersFuture = teamFuture
            .flatMap { self.fetchPlayers(for: $0, db: req.db) }
            .flatMap { players in
                let blocked = req.eventLoop.makeFutureWithTask {
                    try await DisciplinarySuspensions(db: req.db)
                        .playersBlockedForNextFixture(players.compactMap(\.id), team: teamID)
                }
                return StatsCacheManager.getPlayerStats(for: players.compactMap(\.id), on: req.db).and(blocked).map { stats, blocked in
                    players.captainFirst.map { player in
                        MiniPlayer(
                            id: player.id,
                            sid: player.sid,
                            image: player.image,
                            name: player.name,
                            number: player.number,
                            nationality: player.nationality,
                            position: player.position,
                            eligibility: player.id.map(blocked.contains) == true ? .Gesperrt : player.eligibility,
                            status: player.status,
                            isCaptain: player.isCaptain,
                            stats: player.id.flatMap { stats[$0] }
                        )
                    }
                }
            }

        // UPDATED: use the pair-returning stats function
        let teamStatsFuture = teamFuture.flatMap { self.getTeamStatsPair(teamID: $0.id!, db: req.db) }

        let seasonsFuture = teamFuture.and(leagueFuture).flatMap { team, league in
            let matchesF = Match.query(on: req.db).group(.or) {
                $0.filter(\.$homeTeam.$id == teamID)
                $0.filter(\.$awayTeam.$id == teamID)
            }.with(\.$homeTeam)
                .with(\.$awayTeam)
                .with(\.$season) { $0.with(\.$league) }.all()
            let activeF: EventLoopFuture<[Season]> = league?.id == nil ? req.eventLoop.makeSucceededFuture([]) :
                Season.query(on: req.db).filter(\.$league.$id == league?.id).filter(\.$primary == true).with(\.$league).all()
            return matchesF.and(activeF).map { matches, seasons in
                self.seasonGroups(matches: matches, activeSeasons: seasons, league: league)
            }
        }

        let newsFuture = teamFuture.and(leagueFuture).flatMap { (team, league) in
            self.fetchTeamAndLeagueNews(teamName: team.teamName, leagueCode: league?.code, db: req.db)
        }

        // Assemble response
        return teamFuture
            .and(leagueFuture)
            .and(playersFuture)
            .and(teamStatsFuture)    // <-- pair now
            .and(seasonsFuture)
            .and(newsFuture)
            .and(coverImageFuture)
            .map { result in
                let ((((((team, _league), players), teamStatsPair), seasons), news), coverImage) = result

                let club = PublicTeamFull(
                    id: team.id,
                    sid: team.sid,
                    leagueCode: team.leagueCode,
                    points: teamStatsPair.season.totalPoints,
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
                    players: players,
                    stats: teamStatsPair     // <-- pair assigned here
                )

                return ClubDetailResponse(
                    club: club,
                    upcoming: seasons,
                    news: news
                )
            }
    }
    
    // MARK: - Club Detail (for Backend on Team Section – players only)
    func teamSectionClub(req: Request) throws -> EventLoopFuture<PublicTeamFull> {
        guard let teamID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing team ID")
        }

        let teamFuture = fetchTeam(byID: teamID, db: req.db)
        let coverImageFuture = teamFuture.flatMap { $0.resolvedCoverImage(on: req.db) }

        let playersFuture = teamFuture
            .flatMap { self.fetchPlayers(for: $0, db: req.db) }
            .flatMap { players in
                req.eventLoop.makeFutureWithTask {
                    let blocked = try await DisciplinarySuspensions(db: req.db)
                        .playersBlockedForNextFixture(players.compactMap(\.id), team: teamID)
                    return players.captainFirst.map { player in
                    MiniPlayer(
                        id: player.id,
                        sid: player.sid,
                        image: player.image,
                        name: player.name,
                        number: player.number,
                        nationality: player.nationality,
                        position: player.position,
                        eligibility: player.id.map(blocked.contains) == true ? .Gesperrt : player.eligibility,
                        status: player.status,
                        isCaptain: player.isCaptain
                    )
                    }
                }
            }

        // Only stats + players
        let teamStatsFuture = teamFuture.flatMap { self.getTeamStatsPair(teamID: $0.id!, db: req.db) }

        return teamFuture
            .and(playersFuture)
            .and(teamStatsFuture)
            .and(coverImageFuture)
            .map { result in
                let (((team, players), teamStatsPair), coverImage) = result

                return PublicTeamFull(
                    id: team.id,
                    sid: team.sid,
                    leagueCode: team.leagueCode,
                    points: teamStatsPair.season.totalPoints,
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
                    players: players,
                    stats: teamStatsPair
                )
            }
    }
}


extension ClientController {
    // Render the same complete history snapshot used for the statistics.
    func seasonsForPlayerFast(
        player: Player,
        league: League?,
        req: Request,
        snapshot: PlayerStatisticsService.Snapshot? = nil
    ) -> EventLoopFuture<[PublicSeasonMatches]> {
        guard let playerID = player.id else {
            return req.eventLoop.makeSucceededFuture([])
        }

        let snapshotF = snapshot.map { req.eventLoop.makeSucceededFuture($0) }
            ?? PlayerStatisticsService.load(playerIDs: [playerID], on: req.db)
        let leagueID = league?.id

        // Preserve the current league's active season even before the player has
        // an appearance in it, so the UI can show accurate zero season stats.
        let activeSeasonsF: EventLoopFuture<[Season]> = leagueID == nil ? req.eventLoop.makeSucceededFuture([]) : Season.query(on: req.db)
            .filter(\.$league.$id == leagueID)
            .filter(\.$primary == true)
            .with(\.$league)
            .all()

        return snapshotF.and(activeSeasonsF).map { snapshot, activeSeasons in
            self.seasonGroups(matches: snapshot.matches, activeSeasons: activeSeasons, league: league)
        }

    }

    func seasonGroups(matches relevant: [Match], activeSeasons: [Season], league: League?) -> [PublicSeasonMatches] {
        let leagueID = league?.id

        var matchesBySeason: [UUID: [Match]] = [:]
        var seasonsByID: [UUID: Season] = [:]

        for match in relevant {
            guard let season = match.season, let seasonID = season.id else { continue }
            matchesBySeason[seasonID, default: []].append(match)
            seasonsByID[seasonID] = season
        }
        for season in activeSeasons {
            if let seasonID = season.id {
                seasonsByID[seasonID] = season
            }
        }

        let orderedSeasons = seasonsByID.values.sorted { lhs, rhs in
            let lhsPrimary = lhs.primary ?? false
            let rhsPrimary = rhs.primary ?? false
            if lhsPrimary != rhsPrimary { return lhsPrimary && !rhsPrimary }
            if lhs.details != rhs.details { return lhs.details > rhs.details }
            return (lhs.id?.uuidString ?? "") < (rhs.id?.uuidString ?? "")
        }

        var payload: [PublicSeasonMatches] = orderedSeasons.compactMap { season in
            guard
                let seasonID = season.id,
                let seasonLeagueID = season.$league.id
            else { return nil }

            let seasonLeagueName = season.league?.name ??
                (seasonLeagueID == leagueID ? league?.name ?? "Unbekannte Liga" : "Unbekannte Liga")
            let publicMatches = (matchesBySeason[seasonID] ?? [])
                .sorted {
                    let d0 = $0.details.date ?? .distantFuture
                    let d1 = $1.details.date ?? .distantFuture
                    if d0 != d1 { return d0 < d1 }
                    return ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "")
                }
                .map(self.toPublicShort)

            return PublicSeasonMatches(
                leagueName: seasonLeagueName,
                leagueID: seasonLeagueID,
                seasonID: seasonID,
                seasonName: season.name,
                primary: (season.primary ?? false) && (leagueID == nil || seasonLeagueID == leagueID),
                matches: publicMatches
            )
        }

        let unassigned = relevant.filter { $0.season == nil || $0.season?.$league.id == nil }
        if !unassigned.isEmpty {
            let unknown = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
            payload.append(PublicSeasonMatches(leagueName: "Unbekannte Liga", leagueID: unknown,
                seasonID: unknown, seasonName: "Ohne Saisonzuordnung", primary: false,
                matches: unassigned.sorted { ($0.details.date ?? .distantFuture) < ($1.details.date ?? .distantFuture) }.map(self.toPublicShort)))
        }
        return payload
    }

    // MARK: Player Detail (one season-grouped snapshot)
    struct PlayerTotals: Content {
        let eligibility: PlayerEligibility
        let nationality: String
        let matchesPlayed: Int
        let goalsScored: Int
        let yellowCards: Int
        let redCards: Int
    }

    func fetchPlayerTotals(req: Request) async throws -> PlayerTotals {
        guard let id = req.parameters.get("id", as: UUID.self) else { throw Abort(.badRequest) }
        guard let player = try await Player.find(id, on: req.db), !player.isFrozen else {
            throw Abort(.notFound)
        }
        let stats = try await PlayerStatisticsService.calculate(playerID: id, on: req.db).get().all
        return PlayerTotals(eligibility: player.eligibility, nationality: player.nationality, matchesPlayed: stats.matchesPlayed, goalsScored: stats.goalsScored,
                            yellowCards: stats.yellowCards, redCards: stats.redCards)
    }

    func fetchPlayer(req: Request) throws -> EventLoopFuture<PlayerDetailResponse> {
        guard let playerID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing player ID")
        }

        // player (+team)
        let playerF: EventLoopFuture<Player> = Player.find(playerID, on: req.db)
            .unwrap(or: Abort(.notFound, reason: "Player not found"))
            .flatMapThrowing { player in
                guard !player.isFrozen else { throw Abort(.notFound) }
                return player
            }
            .flatMap { player in player.$team.load(on: req.db).map { player } }

        // league via player's team (may be nil)
        let leagueF: EventLoopFuture<League?> = playerF.flatMap { player in
            guard let team = player.team else { return req.eventLoop.makeSucceededFuture(nil) }
            return self.fetchLeagueForTeam(team, db: req.db)
        }

        // One snapshot drives the displayed history AND both statistic totals.
        let snapshotF = playerF.flatMap { _ in PlayerStatisticsService.loadProfileHistory(for: playerID, on: req.db) }
        let seasonsF = playerF.and(leagueF).and(snapshotF).flatMap { pair, snapshot in
            self.seasonsForPlayerFast(player: pair.0, league: pair.1, req: req, snapshot: snapshot)
        }
        let statsF = snapshotF.and(leagueF).map { snapshot, league in
            snapshot.profileHistoryStats(activeLeagueID: league?.id)
        }

        let eventsF = snapshotF.flatMap { snapshot in
            req.eventLoop.makeFutureWithTask {
                try await MatchEvent.toAppMatchEvents(snapshot.events, on: req)
            }
        }

        let blockedF = playerF.flatMap { player in
            req.eventLoop.makeFutureWithTask {
                guard let teamID = player.$team.id else { return false }
                return try await DisciplinarySuspensions(db: req.db)
                    .playersBlockedForNextFixture([playerID], team: teamID).contains(playerID)
            }
        }
        // Keep legacy requests unchanged. Optional data must not block profile access.
        let extras = playerF.flatMap { player in
            req.eventLoop.makeFutureWithTask { () -> (Bool?, Bool?, [PlayerAccounts.Membership]?) in
                guard (try? req.query.get(String.self, at: "includeProfile")) == "1" else {
                    return (nil, nil, nil)
                }
                let links = try? await PlayerAccounts.memberships(player, on: req.db)
                    .filter { !$0.frozen && $0.id != playerID && $0.team != nil }
                do {
                    let open = try await SeasonTransfers.isOpen(on: req.db)
                    let status = try await SeasonTransfers.profileStatus(for: player, windowOpen: open, on: req.db)
                    return (status.used, status.transferable, links)
                } catch {
                    req.logger.warning("Player transfer status unavailable")
                    return (nil, nil, links)
                }
            }
        }
        return playerF.and(seasonsF).and(statsF).and(eventsF).and(blockedF).and(extras).map { result, details in
            let (combined, blocked) = result
            let ((playerAndSeasons, stats), events) = combined
            let (player, seasons) = playerAndSeasons

            let publicPlayer = PublicPlayer(
                id: player.id,
                sid: player.sid,
                image: player.image,
                name: player.name,
                number: player.number,
                team: player.team?.asPublicTeam(),
                nationality: player.nationality,
                position: player.position,
                eligibility: blocked ? .Gesperrt : player.eligibility,
                status: player.status,
                isCaptain: player.isCaptain,
                allstats: stats.all,
                seasonstats: stats.season,
                seasonTransferUsed: details.0,
                transferable: details.1,
                linkedProfiles: details.2
            )

            return PlayerDetailResponse(
                player: publicPlayer,
                upcoming: seasons,
                news: nil,
                events: events
            )
        }
    }
}

// MARK: LEADERBOARD
extension ClientController {
    
    func getAssistLeaderBoard(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        getLeaderBoard(req: req, eventType: .assist)
    }

    func getGoalLeaderBoard(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoard(req: req, eventType: .goal)
    }

    func getRedCardLeaderBoard(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoard(req: req, eventType: .redCard)
    }

    func getYellowCardLeaderBoard(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoard(req: req, eventType: .yellowCard)
    }

    func getYellowRedCardLeaderBoard(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoard(req: req, eventType: .yellowRedCard)
    }

    private func getLeaderBoard(req: Request, eventType: MatchEventType) -> EventLoopFuture<[LeaderBoard]> {
        guard let leagueID = req.parameters.get("id", as: UUID.self) else {
            return req.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "Invalid or missing league ID"))
        }
        return LeaderboardService.fetch(
            leagueID: leagueID,
            eventType: eventType,
            primaryOnly: false,
            on: req.db
        )
    }



}

// MARK: LEADERBOARD (Primary Season only)
extension ClientController {

    // Public endpoints (season-only copies)
    func getAssistLeaderBoardSeason(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        getLeaderBoardSeason(req: req, eventType: .assist)
    }

    func getGoalLeaderBoardSeason(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoardSeason(req: req, eventType: .goal)
    }

    func getRedCardLeaderBoardSeason(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoardSeason(req: req, eventType: .redCard)
    }

    func getYellowCardLeaderBoardSeason(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoardSeason(req: req, eventType: .yellowCard)
    }

    func getYellowRedCardLeaderBoardSeason(req: Request) -> EventLoopFuture<[LeaderBoard]> {
        return getLeaderBoardSeason(req: req, eventType: .yellowRedCard)
    }

    // Private core (filters to league's primary season)
    private func getLeaderBoardSeason(req: Request, eventType: MatchEventType) -> EventLoopFuture<[LeaderBoard]> {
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
}

extension ClientController {
    /// GET /team/league/:id -> PublicLeagueOverview
    func fetchLeague(req: Request) throws -> EventLoopFuture<PublicLeagueOverview> {
        guard let leagueID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing league ID")
        }

        return League.query(on: req.db)
            .filter(\.$id == leagueID)
            .filter(\.$visibility == true)
            .first()
            .unwrap(or: Abort(.notFound, reason: "League not found"))
            .map { league in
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
}

// ClientController+TeamNextMatch.swift
extension ClientController {
    /// GET /team/:id/nextmatch -> PublicMatchShort
    func getTeamNextmatch(req: Request) throws -> EventLoopFuture<PublicMatchShort> {
        guard let teamID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid or missing team ID")
        }

        // Team -> League -> Primary Season
        let teamF = Team.find(teamID, on: req.db)
            .unwrap(or: Abort(.notFound, reason: "Team not found"))

        let leagueF = teamF
            .flatMap { self.fetchLeagueForTeam($0, db: req.db) }
            .unwrap(or: Abort(.notFound, reason: "League for team not found"))

        let primarySeasonF = leagueF.flatMap { league in
            Season.query(on: req.db)
                .filter(\.$league.$id == league.id!)
                .filter(\.$primary == true)
                .first()
                .unwrap(or: Abort(.notFound, reason: "Primary season not found"))
        }

        // Matches for the team in the primary season, status == .pending
        return primarySeasonF.flatMap { season in
            Match.query(on: req.db)
                .filter(\.$season.$id == season.id!)
                .group(.or) { or in
                    or.filter(\.$homeTeam.$id == teamID)
                      .filter(\.$awayTeam.$id == teamID)
                }
                .filter(\.$status == .pending)
                .with(\.$homeTeam)
                .with(\.$awayTeam)
                .all()
                .flatMapThrowing { matches in
                    // Sort by gameday ascending and take the first pending match
                    let next = matches.sorted { lhs, rhs in
                        if lhs.details.gameday != rhs.details.gameday {
                            return lhs.details.gameday < rhs.details.gameday
                        }
                        // deterministic tiebreaker
                        return (lhs.id?.uuidString ?? "") < (rhs.id?.uuidString ?? "")
                    }.first

                    guard let match = next else {
                        throw Abort(.notFound, reason: "No upcoming pending match found")
                    }
                    return self.toPublicShort(match)
                }
        }
    }
}
