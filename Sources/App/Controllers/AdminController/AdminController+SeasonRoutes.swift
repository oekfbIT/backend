//
//  AdminController+SeasonRoutes.swift
//  oekfbbackend
//

import Foundation
import Vapor
import Fluent

// MARK: - Admin Season Routes
extension AdminController {

    func setupSeasonRoutes(on root: RoutesBuilder) {
        let seasons = root.grouped("seasons")

        // GET /admin/seasons/:id
        seasons.get(":id", use: getSeasonByID)
        seasons.get(":id", "transfers", use: getSeasonTransfers)
        seasons.get(":id", "yellow-cards", use: getSeasonYellowCards)
        seasons.get(":id", "red-cards") { req async throws -> [LeaderBoard] in
            try await self.seasonCards(req, type: .redCard)
        }
        seasons.get(":id", "yellow-red-cards") { req async throws -> [LeaderBoard] in
            try await self.seasonCards(req, type: .yellowRedCard)
        }
        seasons.get(":id", "blocked-players", use: getSeasonBlockedPlayers)

        // GET /admin/seasons/:id/bundle
        seasons.get(":id", "bundle", use: getSeasonBundle)

        // GET /admin/seasons/:id/gameday
        seasons.get(":id", "gameday", use: getCurrentGameday)

        // POST /admin/seasons/:id/gameday/matches
        seasons.post(":id", "gameday", "matches", use: getMatchesForGameday)

        // PATCH /admin/seasons/:id
        seasons.patch(":id", use: patchSeason)

        // PATCH /admin/seasons/:id/matches/:matchId/referee
        seasons.patch(":id", "matches", ":matchId", "referee", use: patchMatchReferee)

        // PATCH /admin/seasons/:id/matches/:matchId/time
        seasons.patch(":id", "matches", ":matchId", "time", use: patchMatchTime)

        // PATCH /admin/seasons/:id/matches/:matchId/location
        seasons.patch(":id", "matches", ":matchId", "location", use: patchMatchLocation)

        // Admin bookkeeping only. These routes never mutate matches or standings.
        seasons.get(":id", "teams", use: getSeasonTeams)
        seasons.patch(":id", "teams", ":seasonTeamId", use: patchSeasonTeam)
        
        seasons.post(":id", "gameday", "complete", use: completeGameday)

    }
}

// MARK: - DTOs
extension AdminController {

    // ✅ Lightweight referee DTO to avoid encoding @Children assignments
    struct AdminRefereeOverview: Content {
        let id: UUID
        let userId: UUID?
        let balance: Double?
        let name: String?
        let phone: String?
        let identification: String?
        let image: String?
        let nationality: String?
    }

    // ✅ Bundle response now includes referees + stadiums
    struct SeasonBundleResponse: Content {
        let season: Season
        let gameday: Int
        let gamedays: [Int]
        let matches: [Match]
        let referees: [AdminRefereeOverview]
        let stadiums: [Stadium]
    }

    struct PatchSeasonRequest: Content {
        let name: String?
        let details: Int?
        let primary: Bool?
        let table: SeasonTable?
        let winner: UUID?
        let runnerup: UUID?
        let gameday: Int?
        let leagueId: UUID?
        let seasonBreak: SeasonBreak?
        let clearSeasonBreak: Bool?
    }

    struct MatchesForGamedayRequest: Content {
        let gameday: Int
    }

    struct PatchMatchRefereeRequest: Content {
        let refereeId: UUID?
    }

    struct PatchMatchTimeRequest: Content {
        let date: Date?
    }

    struct PatchMatchLocationRequest: Content {
        let stadiumId: UUID?
        let location: String?
    }

    struct PatchSeasonTeamRequest: Content {
        let hasPaidSeasonFee: Bool?
        let seasonFee: Double?
        let clearSeasonFee: Bool?
    }

    struct AdminSeasonTeamResponse: Content {
        let id: UUID
        let team: AdminSeasonTeamOverview
        let hasPaidSeasonFee: Bool?
        let seasonFee: Double?
        let wins: Int
        let draws: Int
        let losses: Int
        let points: Int
    }

    struct AdminSeasonTeamOverview: Content {
        let id: UUID
        let sid: String?
        let logo: String
        let name: String
        let shortName: String?
        let leagueCode: String?
        let averageAge: String
        let membershipSince: String?
    }
}

// MARK: - Handlers
extension AdminController {

    /// Returns the season's administrative team records. For legacy seasons,
    /// records are inferred once from match participants (or the league's teams
    /// when no matches exist). This does not alter matches or competition state.
    func getSeasonTeams(req: Request) async throws -> [AdminSeasonTeamResponse] {
        let season = try await requireSeason(req: req, param: "id")
        let seasonID = try season.requireID()

        var records = try await SeasonTeam.query(on: req.db)
            .filter(\.$season.$id == seasonID)
            .with(\.$team)
            .all()

        if records.isEmpty {
            let matches = try await Match.query(on: req.db)
                .filter(\.$season.$id == seasonID)
                .all()

            var teamIDs = Set(matches.flatMap { [$0.$homeTeam.id, $0.$awayTeam.id] })

            if teamIDs.isEmpty, let leagueID = season.$league.id {
                let leagueTeams = try await Team.query(on: req.db)
                    .filter(\.$league.$id == leagueID)
                    .all()
                teamIDs = Set(try leagueTeams.map { try $0.requireID() })
            }

            for teamID in teamIDs {
                try await SeasonTeam(seasonID: seasonID, teamID: teamID).save(on: req.db)
            }

            records = try await SeasonTeam.query(on: req.db)
                .filter(\.$season.$id == seasonID)
                .with(\.$team)
                .all()
        }

        let seasonMatches = try await Match.query(on: req.db)
            .filter(\.$season.$id == seasonID)
            .all()

        return try records
            .sorted { $0.team.teamName.localizedCaseInsensitiveCompare($1.team.teamName) == .orderedAscending }
            .map {
                let stats = adminSeasonStats(teamID: try $0.team.requireID(), matches: seasonMatches)
                return AdminSeasonTeamResponse(
                    id: try $0.requireID(),
                    team: try adminSeasonTeamOverview($0.team),
                    hasPaidSeasonFee: $0.hasPaidSeasonFee,
                    seasonFee: $0.seasonFee,
                    wins: stats.wins,
                    draws: stats.draws,
                    losses: stats.losses,
                    points: stats.wins * 3 + stats.draws
                )
            }
    }

    func patchSeasonTeam(req: Request) async throws -> AdminSeasonTeamResponse {
        let season = try await requireSeason(req: req, param: "id")
        let seasonID = try season.requireID()
        guard let recordID = req.parameters.get("seasonTeamId", as: UUID.self),
              let record = try await SeasonTeam.find(recordID, on: req.db),
              record.$season.id == seasonID else {
            throw Abort(.notFound, reason: "Season team record not found.")
        }

        let patch = try req.content.decode(PatchSeasonTeamRequest.self)
        if let fee = patch.seasonFee {
            guard fee >= 0 else {
                throw Abort(.badRequest, reason: "Season fee cannot be negative.")
            }
            record.seasonFee = fee
        } else if patch.clearSeasonFee == true {
            record.seasonFee = nil
        }
        if let paid = patch.hasPaidSeasonFee {
            record.hasPaidSeasonFee = paid
        }

        try await record.save(on: req.db)
        try await record.$team.load(on: req.db)
        let matches = try await Match.query(on: req.db)
            .filter(\.$season.$id == seasonID)
            .all()
        let stats = adminSeasonStats(teamID: try record.team.requireID(), matches: matches)

        return AdminSeasonTeamResponse(
            id: try record.requireID(),
            team: try adminSeasonTeamOverview(record.team),
            hasPaidSeasonFee: record.hasPaidSeasonFee,
            seasonFee: record.seasonFee,
            wins: stats.wins,
            draws: stats.draws,
            losses: stats.losses,
            points: stats.wins * 3 + stats.draws
        )
    }

    private func adminSeasonTeamOverview(_ team: Team) throws -> AdminSeasonTeamOverview {
        AdminSeasonTeamOverview(
            id: try team.requireID(),
            sid: team.sid,
            logo: team.logo,
            name: team.teamName,
            shortName: team.shortName,
            leagueCode: team.leagueCode,
            averageAge: team.averageAge,
            membershipSince: team.membershipSince
        )
    }

    func getSeasonTransfers(req: Request) async throws -> [Transfer] {
        let season = try await requireSeason(req: req, param: "id")
        return try await Transfer.query(on: req.db)
            .filter(\.$seasonID == season.requireID())
            .sort(\.$created, .descending)
            .sort(\.$id)
            .all()
    }

    func getSeasonYellowCards(req: Request) async throws -> [LeaderBoard] {
        try await seasonCards(req, type: .yellowCard)
    }

    struct SeasonBlockedPlayer: Content {
        let playerid: UUID
        let name: String
        let image: String?
        let teamName: String
        let teamimg: String
        let until: Date?
        let remainingMatches: Int?
    }

    func getSeasonBlockedPlayers(req: Request) async throws -> [SeasonBlockedPlayer] {
        let teams = try await getSeasonTeams(req: req).map { $0.team }
        let byID = Dictionary(teams.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard !teams.isEmpty else { return [] }
        let players = try await Player.query(on: req.db)
            .filter(\.$team.$id ~~ Array(byID.keys))
            .sort(\.$name).all()
        let now = Date()
        let active = try await DisciplinarySuspensions(db: req.db)
            .active(for: players.compactMap(\.id), at: now)
        let records = Dictionary(grouping: active, by: \.playerId)
        return players.compactMap { player in
            guard let id = player.id, let teamID = player.$team.id, let team = byID[teamID] else { return nil }
            let bans = records[id] ?? []
            let until = (bans.compactMap(\.endsAt) + [player.effectiveBlockdate].compactMap { $0 })
                .filter { $0 > now }.max()
            let indefinite = player.eligibility == .Gesperrt && player.effectiveBlockdate == nil
            guard !bans.isEmpty || until != nil || indefinite || player.staffMatchSuspended == true else { return nil }
            return SeasonBlockedPlayer(playerid: id, name: player.name, image: player.image,
                teamName: team.name, teamimg: team.logo, until: until,
                remainingMatches: bans.compactMap(\.remainingMatches).max())
        }
    }

    private func seasonCards(_ req: Request, type: MatchEventType) async throws -> [LeaderBoard] {
        let season = try await requireSeason(req: req, param: "id")
        return try await LeaderboardService.fetch(
            leagueID: nil, eventType: type, primaryOnly: false,
            seasonID: season.requireID(), on: req.db
        ).get()
    }

    func getSeasonByID(req: Request) async throws -> Season {
        let season = try await requireSeason(req: req, param: "id")
        try await season.syncDateRange(on: req.db)
        return season
    }

    /// ✅ GET /admin/seasons/:id/bundle
    /// Uses Season.gameday (no body, no query params)
    /// Returns Season + matches for that gameday + all referees + all stadiums
    func getSeasonBundle(req: Request) async throws -> SeasonBundleResponse {
        let season = try await requireSeason(req: req, param: "id")
        let seasonId = try season.requireID()
        let gd = season.gameday ?? 0

        guard gd >= 0 else {
            throw Abort(.badRequest, reason: "Season.gameday must be >= 0.")
        }

        let allMatches = try await Match.query(on: req.db)
            .filter(\.$season.$id == seasonId)
            .all()

        let gamedays: [Int] = Array(
            Set(allMatches.map { $0.details.gameday })
        ).sorted()

        // Matches for the season’s current gameday
        let matches = try await Match.query(on: req.db)
            .filter(\.$season.$id == seasonId)
            .filter(Match.FieldKeys.gameday, .equal, gd) // FieldKey JSON filter
            .sort(Match.FieldKeys.date, .ascending)
            .all()

        // All referees (map to DTO to avoid encoding children)
        let refereeModels = try await Referee.query(on: req.db)
            .sort(\.$name, .ascending)
            .all()

        let referees: [AdminRefereeOverview] = try refereeModels.map { r in
            AdminRefereeOverview(
                id: try r.requireID(),
                userId: r.$user.id,
                balance: r.balance,
                name: r.name,
                phone: r.phone,
                identification: r.identification,
                image: r.image,
                nationality: r.nationality
            )
        }

        // All stadiums
        let stadiums = try await Stadium.query(on: req.db)
            .sort(\.$name, .ascending)
            .all()

        return SeasonBundleResponse(
            season: season,
            gameday: gd,
            gamedays: gamedays,
            matches: matches,
            referees: referees,
            stadiums: stadiums
        )
    }

    func getCurrentGameday(req: Request) async throws -> Int {
        let season = try await requireSeason(req: req, param: "id")
        return season.gameday ?? 0
    }

    func getMatchesForGameday(req: Request) async throws -> [Match] {
        let season = try await requireSeason(req: req, param: "id")
        let seasonId = try season.requireID()
        let body = try req.content.decode(MatchesForGamedayRequest.self)

        guard body.gameday >= 0 else {
            throw Abort(.badRequest, reason: "gameday must be >= 0.")
        }

        let matches = try await Match.query(on: req.db)
            .filter(\.$season.$id == seasonId)
            .filter(Match.FieldKeys.gameday, .equal, body.gameday)
            .sort(Match.FieldKeys.date, .ascending)
            .all()
        return try await LineupProfiles.refresh(matches, on: req.db).get()
    }

    func patchSeason(req: Request) async throws -> Season {
        let season = try await requireSeason(req: req, param: "id")
        let patch = try req.content.decode(PatchSeasonRequest.self)

        if let leagueId = patch.leagueId { season.$league.id = leagueId }

        if let name = patch.name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw Abort(.badRequest, reason: "Season name cannot be empty.")
            }
            season.name = trimmed
        }

        if let details = patch.details { season.details = details }
        if let primary = patch.primary { season.primary = primary }
        if let table = patch.table { season.table = table }
        if let winner = patch.winner { season.winner = winner }
        if let runnerup = patch.runnerup { season.runnerup = runnerup }

        if patch.clearSeasonBreak == true {
            season.seasonBreak = nil
        } else if let seasonBreak = patch.seasonBreak {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"

            guard let start = formatter.date(from: seasonBreak.startDate),
                  let end = formatter.date(from: seasonBreak.endDate),
                  formatter.string(from: start) == seasonBreak.startDate,
                  formatter.string(from: end) == seasonBreak.endDate,
                  start <= end else {
                throw Abort(.badRequest, reason: "Bitte geben Sie einen gültigen Zeitraum für die Saisonpause an.")
            }
            season.seasonBreak = seasonBreak
        }

        if let gameday = patch.gameday {
            guard gameday >= 0 else {
                throw Abort(.badRequest, reason: "gameday must be >= 0.")
            }
            season.gameday = gameday
        }

        try await season.save(on: req.db)
        return season
    }

    func patchMatchReferee(req: Request) async throws -> Match {
        let (_, match) = try await requireSeasonAndMatch(req: req)
        let previous = FixtureNotice(match)
        let body = try req.content.decode(PatchMatchRefereeRequest.self)

        if let refId = body.refereeId {
            guard let _ = try await Referee.find(refId, on: req.db) else {
                throw Abort(.notFound, reason: "Referee not found.")
            }
            match.$referee.id = refId
        } else {
            match.$referee.id = nil
        }

        try await match.save(on: req.db)
        await previous.saved(match, req: req)
        return match
    }

    func patchMatchTime(req: Request) async throws -> Match {
        let (season, match) = try await requireSeasonAndMatch(req: req)
        let previous = FixtureNotice(match)
        let body = try req.content.decode(PatchMatchTimeRequest.self)

        var details = match.details
        details.date = body.date
        match.details = details

        try await match.save(on: req.db)
        try await season.syncDateRange(on: req.db)
        await previous.saved(match, req: req)
        return match
    }

    func patchMatchLocation(req: Request) async throws -> Match {
        let (_, match) = try await requireSeasonAndMatch(req: req)
        let previous = FixtureNotice(match)
        let body = try req.content.decode(PatchMatchLocationRequest.self)

        if let stadiumId = body.stadiumId {
            guard let _ = try await Stadium.find(stadiumId, on: req.db) else {
                throw Abort(.notFound, reason: "Stadium not found.")
            }
        }

        var details = match.details
        details.stadium = body.stadiumId

        if let location = body.location {
            let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
            details.location = trimmed.isEmpty ? nil : trimmed
        }

        match.details = details

        try await match.save(on: req.db)
        await previous.saved(match, req: req)
        return match
    }
    
    // MARK: POST /admin/seasons/:id/gameday/complete
    /// Increments season.gameday by 1 unless it is already the max available gameday.
    func completeGameday(req: Request) async throws -> Int {
        let season = try await requireSeason(req: req, param: "id")
        let seasonId = try season.requireID()

        // Collect all unique gamedays available in this season (from matches)
        let matches = try await Match.query(on: req.db)
            .filter(\.$season.$id == seasonId)
            .all()

        let gamedays = Array(Set(matches.map { $0.details.gameday })).sorted()
        let maxGameday = gamedays.last ?? 0

        let current = season.gameday ?? 0
        let next = min(current + 1, maxGameday)

        season.gameday = next
        try await season.save(on: req.db)

        return next
    }

}

// MARK: - Helpers
private extension AdminController {

    func adminSeasonStats(teamID: UUID, matches: [Match]) -> (wins: Int, draws: Int, losses: Int) {
        let stats = TeamStatisticsService.aggregate(teamID: teamID, matches: matches)
        return (stats.wins, stats.draws, stats.losses)
    }

    func requireSeason(req: Request, param: String) async throws -> Season {
        guard let id = req.parameters.get(param, as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid season ID.")
        }
        guard let season = try await Season.find(id, on: req.db) else {
            throw Abort(.notFound, reason: "Season not found.")
        }
        return season
    }

    func requireSeasonAndMatch(req: Request) async throws -> (Season, Match) {
        let season = try await requireSeason(req: req, param: "id")
        let seasonId = try season.requireID()

        guard let matchId = req.parameters.get("matchId", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid match ID.")
        }
        guard let match = try await Match.find(matchId, on: req.db) else {
            throw Abort(.notFound, reason: "Match not found.")
        }

        guard match.$season.id == seasonId else {
            throw Abort(.badRequest, reason: "Match does not belong to this season.")
        }

        return (season, match)
    }
}
