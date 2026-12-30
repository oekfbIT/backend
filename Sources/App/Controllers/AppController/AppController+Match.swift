//
//  AppController+Match.swift
//  oekfbbackend
//
//  Created by Alon Yakobichvili
//

import Foundation
import Vapor
import Fluent
import MongoKitten

// MARK: - MATCH ENDPOINTS
extension AppController {
    // GET /app/match/:matchID
    func getMatchByID(req: Request) async throws -> AppModels.AppMatch {
        guard let matchID = req.parameters.get("matchID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid match ID.")
        }

        let query = Match.query(on: req.db)
            .filter(\.$id == matchID)
            .with(\.$homeTeam)
            .with(\.$awayTeam)
            .with(\.$season) { $0.with(\.$league) }
            .with(\.$events)

        guard let match = try await query.first() else {
            throw Abort(.notFound, reason: "Match not found.")
        }

        guard let season = match.season else {
            throw Abort(.notFound, reason: "Season not found for this match.")
        }

        guard let league = season.league else {
            throw Abort(.notFound, reason: "League not found for this match.")
        }

        let leagueOverview = try league.toAppLeagueOverview()
        let appSeason = try season.toAppSeason()

        let home = match.homeTeam
        let away = match.awayTeam

        let homeID = try home.requireID()
        let awayID = try away.requireID()

        let homeForm = try await Team.getRecentForm(for: homeID, on: req.db, onlyPrimarySeason: true)
        let awayForm = try await Team.getRecentForm(for: awayID, on: req.db, onlyPrimarySeason: true)

        let homeOverview = AppModels.AppTeamOverview(
            id: homeID,
            sid: home.sid ?? "",
            league: leagueOverview,
            points: home.points,
            logo: home.logo,
            name: home.teamName,
            shortName: home.shortName,
            stats: try? await StatsCacheManager.getTeamStats(for: homeID, on: req.db).get()
        )

        let awayOverview = AppModels.AppTeamOverview(
            id: awayID,
            sid: away.sid ?? "",
            league: leagueOverview,
            points: away.points,
            logo: away.logo,
            name: away.teamName,
            shortName: away.shortName,
            stats: try? await StatsCacheManager.getTeamStats(for: awayID, on: req.db).get()
        )

        let appEvents = try await MatchEvent.toAppMatchEvents(match.events, on: req)

        var homeBlanket = match.homeBlanket ?? Blankett(
            name: home.teamName, dress: home.trikot.home, logo: home.logo, players: []
        )
        var awayBlanket = match.awayBlanket ?? Blankett(
            name: away.teamName, dress: away.trikot.away, logo: away.logo, players: []
        )
        if [.completed, .abbgebrochen, .submitted].contains(match.status) {
            let rosters = try await RefereeReport.reportRosters(for: match, on: req.db)
            homeBlanket.players = rosters.home
            awayBlanket.players = rosters.away
        }
        homeBlanket.coach = home.coach ?? homeBlanket.coach
        homeBlanket.altCoach = home.altCoach
        awayBlanket.coach = away.coach ?? awayBlanket.coach
        awayBlanket.altCoach = away.altCoach


        var report: String?
        if let user = req.auth.get(User.self) {
            if user.type == .admin && user.hasPermission(.disciplineManage) {
                report = match.bericht
            } else if user.type == .referee, let referee = try await match.$referee.get(on: req.db),
                      referee.$user.id == user.id {
                report = match.bericht
            }
        }

        let fixtureSuspended = match.status == .pending
            ? try await DisciplinarySuspensions(db: req.db).playersBlocked(for: match.requireID()) : nil
        let profiles = try await LineupProfiles.load(homeBlanket.players + awayBlanket.players, on: req.db).get()
        let blocked = Set(fixtureSuspended ?? [])
        homeBlanket.players = profiles.resolved(homeBlanket.players, suspended: blocked)
        awayBlanket.players = profiles.resolved(awayBlanket.players, suspended: blocked)
        return AppModels.AppMatch(
            id: try match.requireID(),
            details: match.details,
            score: match.score,
            season: appSeason,
            away: awayOverview,
            home: homeOverview,
            homeBlanket: homeBlanket.asPublic(),
            awayBlanket: awayBlanket.asPublic(),
            events: appEvents,
            status: match.status,
            firstHalfStartDate: match.firstHalfStartDate,
            secondHalfStartDate: match.secondHalfStartDate,
            firstHalfEndDate: match.firstHalfEndDate,
            secondHalfEndDate: match.secondHalfEndDate,
            homeForm: homeForm,
            awayForm: awayForm,
            bericht: report,
            reportSubmitted: match.hasSubmittedReport,
            fixtureSuspendedPlayerIds: fixtureSuspended
        )
    }
}

// MARK: - Match Endpoints
extension AppController {
    
    struct IsAnyGameLiveResponse: Content {
        let isAnyGameLive: Bool
    }

    func setupMatchRoutes(on route: RoutesBuilder) {
        // live score
        route.get("match", "livescore", use: getLiveScore)

        // matchday / season matchday / date (NOT inside :matchID group)
        route.get("match", "matchday", ":day", use: matchesForMatchday)
        route.get("match", "season", ":seasonID", "matchday", ":day", use: matchesForMatchdayForSeason)
        route.get("match", "date", ":date", use: matchesForDate)

        // NEW: available dates (primary seasons only)
        route.get("match", "availableDates", use: availableMatchDates)
        route.get("matches","isAnyGameLive", use: isAnyGameLive)

        // ✅ single param name for everything under here: :matchID
        route.group("match", ":matchID") { match in
            let assigned = match.grouped(MatchAccessMiddleware())
            assigned.get(use: getMatchByID)
            assigned.get("league", use: getLeagueFromMatch)
            assigned.patch("restart", use: restartClock)
            assigned.get("resetGame", use: resetGame)
            assigned.get("resetHalftime", use: resetHalftime)

            assigned.post("toggle", use: toggleDress)
            assigned.post("problem", use: FixtureIssue.report)
            assigned.post("goal", use: addGoal)
            assigned.put("goal", ":goalID", "assist", use: setGoalAssist)
            assigned.post("redCard", use: addRedCard)
            assigned.post("greenCard", use: addGreenCard)
            assigned.post("yellowCard", use: addYellowCard)
            assigned.post("yellowRedCard", use: addYellowRedCard)

            assigned.post("lineup", "swap", use: swapLineupPlayers)
            assigned.post("homeBlankett", "addPlayer", use: addPlayerToHomeBlankett)
            assigned.post("awayBlankett", "addPlayer", use: addPlayerToAwayBlankett)

            assigned.delete(":playerId", "homeBlankett", "removePlayer", use: removePlayerFromHomeBlankett)
            assigned.delete(":playerId", "awayBlankett", "removePlayer", use: removePlayerFromAwayBlankett)

            assigned.patch("startGame", use: startGame)
            assigned.patch("endFirstHalf", use: endFirstHalf)
            assigned.patch("startSecondHalf", use: startSecondHalf)
            assigned.patch("endGame", use: endGame)
            assigned.patch("submit", use: completeGame)
            assigned.on(.POST, "disciplinary-report", "transcribe", body: .collect(maxSize: "7mb"), use: RefereeReport.transcribe)
            assigned.on(.POST, "disciplinary-report", body: .collect(maxSize: "7mb"), use: RefereeReport.incident)
            assigned.patch("noShowGame", use: noShowGame)
            assigned.patch("teamcancel", use: teamCancelGame)
            assigned.on(.POST, "cancel", body: .collect(maxSize: "7mb"), use: RefereeReport.cancel)
            assigned.patch("spielabbruch", use: spielabbruch)
            assigned.patch("done", use: done)

            // Referees may only remove events from matches assigned to them.
            // MatchAccessMiddleware runs before the event mutation handler.
            assigned.delete("event", ":id", use: deleteAssignedMatchEvent)

        }

        // legacy keep (same param name)
        route.grouped("match", "league", ":matchID")
            .grouped(MatchAccessMiddleware())
            .get(use: getLeagueFromMatch)
    }

    // GET /app/match/livescore
    func getLiveScore(req: Request) async throws -> [LeagueMatches] {
        // Load ONLY what we need; no eager-load home/away teams to avoid missing-parent crashes.
        let matches = try await Match.query(on: req.db)
            .filter(\.$status ~~ [.first, .second, .halftime])
            .all()

        // Reuse your safe lookup + mapping (skips dangling refs).
        let lookup = try await buildMatchLookup(matches: matches, on: req.db)

        var mapped: [AppModels.AppMatchOverview] = []
        mapped.reserveCapacity(matches.count)

        for m in matches {
            if let ov = try await toAppMatchOverviewSafe(match: m, lookup: lookup, req: req) {
                mapped.append(ov)
            }
        }

        // Group by league name (season.league is String in your AppModels)
        let grouped = Dictionary(grouping: mapped) { $0.season.league }

        let leagues: [LeagueMatches] = grouped
            .map { leagueName, items in
                let sorted = items.sorted { lhs, rhs in
                    let lDate = lhs.details.date ?? .distantFuture
                    let rDate = rhs.details.date ?? .distantFuture
                    if lDate != rDate { return lDate < rDate }
                    return lhs.home.name < rhs.home.name
                }
                return LeagueMatches(league: leagueName.isEmpty ? "Nicht Gennant" : leagueName, matches: sorted)
            }
            .sorted { $0.league.localizedCaseInsensitiveCompare($1.league) == .orderedAscending }

        return leagues
    }

    // POST /app/match/:matchID/toggle
    func toggleDress(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)

        struct ToggleRequest: Content { let team: String }
        let toggleRequest = try req.content.decode(ToggleRequest.self)

        let store = DisciplineService(db: req.db)
        guard let original = try await store.collection(Match.schema).findOne(["_id": matchId.uuidString]).get() else {
            throw Abort(.notFound, reason: "Match not found")
        }

        guard let match = try await Match.query(on: req.db)
            .filter(\.$id == matchId)
            .with(\.$homeTeam)
            .with(\.$awayTeam)
            .first()
        else { throw Abort(.notFound, reason: "Match not found") }

        let user = try req.auth.require(User.self)
        if user.type == .team {
            try ApplicationAccess.authorize(team: match.homeTeam, req: req)
            guard toggleRequest.team.lowercased() == "home", match.status == .pending,
                  try await TransferSettings.query(on: req.db).first()?.isDressChangeOpen == true else {
                throw Abort(.forbidden, reason: "Nur das Heimteam kann die Garnitur innerhalb des Änderungsfensters wechseln.")
            }
        }

        switch toggleRequest.team.lowercased() {
        case "home":
            guard let homeBlanket = match.homeBlanket else {
                throw Abort(.badRequest, reason: "Home blanket not found")
            }
            match.homeBlanket?.dress =
                (homeBlanket.dress == match.homeTeam.trikot.home)
                ? match.homeTeam.trikot.away
                : match.homeTeam.trikot.home

        case "away":
            guard let awayBlanket = match.awayBlanket else {
                throw Abort(.badRequest, reason: "Away blanket not found")
            }
            match.awayBlanket?.dress =
                (awayBlanket.dress == match.awayTeam.trikot.home)
                ? match.awayTeam.trikot.away
                : match.awayTeam.trikot.home

        default:
            throw Abort(.badRequest, reason: "Invalid team specified. Must be 'home' or 'away'.")
        }

        let home = toggleRequest.team.lowercased() == "home"
        try await saveLineupSide(home ? match.homeBlanket : match.awayBlanket, field: home ? "homeBlanket" : "awayBlanket",
                                 match: match, original: original, store: store)
        return .ok
    }

    /// DELETE /app/match/:matchID/event/:id
    /// Both ids are checked so an assigned referee cannot pair an authorized
    /// match id with an event belonging to a different match.
    func deleteAssignedMatchEvent(req: Request) async throws -> HTTPStatus {
        // MatchAccessMiddleware also allows teams to manage their lineups.
        let user = try req.auth.require(User.self)
        guard user.type == .admin || user.type == .referee else { throw Abort(.forbidden) }
        let matchID = try req.parameters.require("matchID", as: UUID.self)
        let eventID = try req.parameters.require("id", as: UUID.self)
        return try await MatchEventController(path: "events")
            .deleteEvent(req: req, eventID: eventID, expectedMatchID: matchID).get()
    }

    // POST /app/match/:matchID/goal
    func addGoal(req: Request) async throws -> HTTPStatus {
        try await GoalEvents.record(req: req, matchID: req.parameters.require("matchID", as: UUID.self), notify: true)
    }

    func setGoalAssist(req: Request) async throws -> HTTPStatus {
        try await GoalEvents.setAssist(req: req, matchID: req.parameters.require("matchID", as: UUID.self),
                                       goalID: req.parameters.require("goalID", as: UUID.self))
    }

    func addGreenCard(req: Request) async throws -> HTTPStatus {
        try await addCardEvent(req: req, cardType: .greenCard)
    }

    // POST /app/match/:matchID/redCard
    func addRedCard(req: Request) async throws -> HTTPStatus {
        let cardRequest = try req.content.decode(CardRequest.self)

        _ = try await addCardEvent(req: req, cardType: .redCard)

        let calendar = Calendar.current
        let currentDate = Date.viennaNow
        guard let futureDate = calendar.date(byAdding: .day, value: 8, to: currentDate) else {
            throw Abort(.internalServerError, reason: "Failed to calculate block date")
        }

        var components = calendar.dateComponents([.year, .month, .day], from: futureDate)
        components.hour = 7; components.minute = 0; components.second = 0
        guard let blockDate = calendar.date(from: components) else {
            throw Abort(.internalServerError, reason: "Failed to set block date to 7 AM")
        }

        guard let player = try await Player.find(cardRequest.playerId, on: req.db) else {
            throw Abort(.notFound, reason: "Player not found")
        }

        try await DisciplinarySuspensions(db: req.db).registerAutomatic(
            player, matchId: req.parameters.require("matchID", as: UUID.self), source: "redCard", endsAt: blockDate
        )

        return .ok
    }

    // POST /app/match/:matchID/yellowCard
    func addYellowCard(req: Request) async throws -> HTTPStatus {
        let card = try req.content.decode(CardRequest.self)
        let matchID = try req.parameters.require("matchID", as: UUID.self)
        return try await YellowCardSuspension.record(matchID: matchID, card: card, req: req, notify: true)
    }

    // POST /app/match/:matchID/yellowRedCard
    func addYellowRedCard(req: Request) async throws -> HTTPStatus {
        let cardRequest = try req.content.decode(CardRequest.self)
        let matchID = try req.parameters.require("matchID", as: UUID.self)

        _ = try await addCardEvent(req: req, cardType: .yellowRedCard)

        let calendar = Calendar.current
        let currentDate = Date.viennaNow
        guard let futureDate = calendar.date(byAdding: .day, value: 8, to: currentDate) else {
            throw Abort(.internalServerError, reason: "Failed to calculate block date")
        }

        var components = calendar.dateComponents([.year, .month, .day], from: futureDate)
        components.hour = 7; components.minute = 0; components.second = 0
        guard let blockDate = calendar.date(from: components) else {
            throw Abort(.internalServerError, reason: "Failed to set block date to 7 AM")
        }

        guard let player = try await Player.find(cardRequest.playerId, on: req.db) else {
            throw Abort(.notFound, reason: "Player not found")
        }

        try await DisciplinarySuspensions(db: req.db).registerAutomatic(
            player, matchId: req.parameters.require("matchID", as: UUID.self), source: "yellowRedCard", endsAt: blockDate
        )

        if let lastYellow = try await MatchEvent.query(on: req.db)
            .filter(\.$player.$id == (player.id ?? UUID()))
            .filter(\.$match.$id == matchID)
            .filter(\.$type == .yellowCard)
            .sort(\._$id, .descending)
            .first()
        {
            try await lastYellow.delete(on: req.db)
        }

        if let match = try await Match.find(matchID, on: req.db) {
            try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        }

        return .ok
    }

    // MARK: - Blankett players (home/away)

    // POST /app/match/:matchID/homeBlankett/addPlayer
    func addPlayerToHomeBlankett(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)

        struct PlayerRequest: Content {
            let playerId: UUID
            let number: Int
            let coach: Trainer?
        }
        let playerRequest = try req.content.decode(PlayerRequest.self)

        let store = DisciplineService(db: req.db)
        guard let original = try await store.collection(Match.schema).findOne(["_id": matchId.uuidString]).get() else {
            throw Abort(.notFound, reason: "Match not found")
        }

        guard let match = try await Match.find(matchId, on: req.db) else {
            throw Abort(.notFound, reason: "Match with ID \(matchId) not found.")
        }
        if try req.auth.require(User.self).type == .team {
            try ApplicationAccess.authorize(team: try await match.$homeTeam.get(on: req.db), req: req)
            guard match.status == .pending else { throw Abort(.conflict) }
        }


        guard match.status == .pending else {
            throw Abort(.conflict, reason: "Players can only be added to the lineup while the match is pending.")
        }

        if match.homeBlanket == nil {
            let homeTeam = try await match.$homeTeam.get(on: req.db)
            match.homeBlanket = Blankett(
                name: homeTeam.teamName,
                dress: homeTeam.trikot.home,
                logo: nil,
                players: [],
                coach: playerRequest.coach
            )
        }

        if (match.homeBlanket?.players.count ?? 0) >= 12 {
            throw Abort(.conflict, reason: "Home team already has 12 players.")
        }

        guard let player = try await Player.find(playerRequest.playerId, on: req.db) else {
            throw Abort(.notFound, reason: "Player with ID \(playerRequest.playerId) not found.")
        }
        let homeTeam = try await match.$homeTeam.get(on: req.db)
        guard player.$team.id == homeTeam.id else {
            throw Abort(.badRequest, reason: "Player does not belong to the home team.")
        }
        try await PlayerAccounts.validateEntry(player, match: match, date: match.details.date ?? Date(), db: req.db)

        if let index = match.homeBlanket?.players.firstIndex(where: { $0.id == player.id }) {
            match.homeBlanket?.players[index].number = playerRequest.number
        } else {
            guard let pid = player.id else {
                throw Abort(.internalServerError, reason: "Player ID is missing.")
            }
            match.homeBlanket?.players.append(
                PlayerOverview(
                    id: pid,
                    sid: player.sid,
                    name: player.name,
                    number: playerRequest.number,
                    image: nil,
                    yellowCard: 0,
                    redYellowCard: 0,
                    redCard: 0
                )
            )
        }

        try await saveLineupSide(match.homeBlanket, field: "homeBlanket", match: match, original: original, store: store)
        do {
            try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        } catch {
            req.logger.warning("Failed to invalidate statistics after adding a player to the home lineup: \(error)")
        }
        return .ok
    }

    // POST /app/match/:matchID/awayBlankett/addPlayer
    func addPlayerToAwayBlankett(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)

        struct PlayerRequest: Content {
            let playerId: UUID
            let number: Int
            let coach: Trainer?
        }
        let playerRequest = try req.content.decode(PlayerRequest.self)

        let store = DisciplineService(db: req.db)
        guard let original = try await store.collection(Match.schema).findOne(["_id": matchId.uuidString]).get() else {
            throw Abort(.notFound, reason: "Match not found")
        }

        guard let match = try await Match.find(matchId, on: req.db) else {
            throw Abort(.notFound, reason: "Match with ID \(matchId) not found.")
        }
        if try req.auth.require(User.self).type == .team {
            try ApplicationAccess.authorize(team: try await match.$awayTeam.get(on: req.db), req: req)
            guard match.status == .pending else { throw Abort(.conflict) }
        }


        guard match.status == .pending else {
            throw Abort(.conflict, reason: "Players can only be added to the lineup while the match is pending.")
        }

        if match.awayBlanket == nil {
            let awayTeam = try await match.$awayTeam.get(on: req.db)
            match.awayBlanket = Blankett(
                name: awayTeam.teamName,
                dress: awayTeam.trikot.away,
                logo: nil,
                players: [],
                coach: playerRequest.coach
            )
        }

        if (match.awayBlanket?.players.count ?? 0) >= 12 {
            throw Abort(.conflict, reason: "Away team already has 12 players.")
        }

        guard let player = try await Player.find(playerRequest.playerId, on: req.db) else {
            throw Abort(.notFound, reason: "Player with ID \(playerRequest.playerId) not found.")
        }
        let awayTeam = try await match.$awayTeam.get(on: req.db)
        guard player.$team.id == awayTeam.id else {
            throw Abort(.badRequest, reason: "Player does not belong to the away team.")
        }
        try await PlayerAccounts.validateEntry(player, match: match, date: match.details.date ?? Date(), db: req.db)

        guard let playerId = player.id else {
            throw Abort(.internalServerError, reason: "Player ID is missing.")
        }

        if let index = match.awayBlanket?.players.firstIndex(where: { $0.id == playerId }) {
            match.awayBlanket?.players[index].number = playerRequest.number
        } else {
            match.awayBlanket?.players.append(
                PlayerOverview(
                    id: playerId,
                    sid: player.sid,
                    name: player.name,
                    number: playerRequest.number,
                    image: nil,
                    yellowCard: 0,
                    redYellowCard: 0,
                    redCard: 0
                )
            )
        }

        try await saveLineupSide(match.awayBlanket, field: "awayBlanket", match: match, original: original, store: store)
        do {
            try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        } catch {
            req.logger.warning("Failed to invalidate statistics after adding a player to the away lineup: \(error)")
        }
        return .ok
    }

    // DELETE /app/match/:matchID/:playerId/homeBlankett/removePlayer
    func removePlayerFromHomeBlankett(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        let playerId = try req.parameters.require("playerId", as: UUID.self)

        let store = DisciplineService(db: req.db)
        guard let original = try await store.collection(Match.schema).findOne(["_id": matchId.uuidString]).get() else {
            throw Abort(.notFound, reason: "Match not found")
        }

        guard let match = try await Match.find(matchId, on: req.db) else {
            throw Abort(.notFound, reason: "Match not found")
        }
        if try req.auth.require(User.self).type == .team {
            try ApplicationAccess.authorize(team: try await match.$homeTeam.get(on: req.db), req: req)
            guard match.status == .pending else { throw Abort(.conflict) }
        }


        guard let homeBlanket = match.homeBlanket else {
            throw Abort(.badRequest, reason: "Home blanket not found")
        }

        guard let index = homeBlanket.players.firstIndex(where: { $0.id == playerId }) else {
            throw Abort(.badRequest, reason: "Player not found in home blanket")
        }

        match.homeBlanket?.players.remove(at: index)
        try await saveLineupSide(match.homeBlanket, field: "homeBlanket", match: match, original: original, store: store)
        try await StatsCacheManager.invalidatePlayerStats(for: [playerId], on: req.db).get()
        return .ok
    }

    // DELETE /app/match/:matchID/:playerId/awayBlankett/removePlayer
    func removePlayerFromAwayBlankett(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        let playerId = try req.parameters.require("playerId", as: UUID.self)

        let store = DisciplineService(db: req.db)
        guard let original = try await store.collection(Match.schema).findOne(["_id": matchId.uuidString]).get() else {
            throw Abort(.notFound, reason: "Match not found")
        }

        guard let match = try await Match.find(matchId, on: req.db) else {
            throw Abort(.notFound, reason: "Match not found")
        }
        if try req.auth.require(User.self).type == .team {
            try ApplicationAccess.authorize(team: try await match.$awayTeam.get(on: req.db), req: req)
            guard match.status == .pending else { throw Abort(.conflict) }
        }


        guard let awayBlanket = match.awayBlanket else {
            throw Abort(.badRequest, reason: "Away blanket not found")
        }

        guard let index = awayBlanket.players.firstIndex(where: { $0.id == playerId }) else {
            throw Abort(.badRequest, reason: "Player not found in away blanket")
        }

        match.awayBlanket?.players.remove(at: index)
        try await saveLineupSide(match.awayBlanket, field: "awayBlanket", match: match, original: original, store: store)
        try await StatsCacheManager.invalidatePlayerStats(for: [playerId], on: req.db).get()
        return .ok
    }

    func swapLineupPlayers(req: Request) async throws -> HTTPStatus {
        struct Swap: Content {
            let home: Bool
            let first: UUID
            let second: UUID
        }
        let user = try req.auth.require(User.self)
        guard user.type == .team else { throw Abort(.forbidden) }
        let input = try req.content.decode(Swap.self)
        let id = try req.parameters.require("matchID", as: UUID.self)
        let store = DisciplineService(db: req.db)
        guard let original = try await store.collection(Match.schema).findOne(["_id": id.uuidString]).get(),
              let match = try await Match.find(id, on: req.db) else { throw Abort(.notFound) }
        let team = try await (input.home ? match.$homeTeam : match.$awayTeam).get(on: req.db)
        try ApplicationAccess.authorize(team: team, req: req)
        guard match.status == .pending,
              var sheet = input.home ? match.homeBlanket : match.awayBlanket,
              let a = sheet.players.firstIndex(where: { $0.id == input.first }),
              let b = sheet.players.firstIndex(where: { $0.id == input.second }), a != b else {
            throw Abort(.conflict, reason: "Aufstellung geändert. Bitte aktualisieren.")
        }
        sheet.players.swapAt(a, b)
        try await saveLineupSide(sheet, field: input.home ? "homeBlanket" : "awayBlanket",
                                 match: match, original: original, store: store)
        return .noContent
    }

    private func saveLineupSide(_ lineup: Blankett?, field: String, match: Match, original: Document, store: DisciplineService) async throws {
        guard let lineup else { throw Abort(.badRequest, reason: "Aufstellung nicht verfügbar.") }
        var filter: Document = ["_id": try match.requireID().uuidString, "status": match.status.rawValue]
        filter[field] = original[field] ?? Null()
        var fields = Document()
        fields[field] = try BSONEncoder().encode(lineup)
        guard try await store.set(Match.schema, where: filter, changes: ["$set": fields]) else {
            throw Abort(.conflict, reason: "Aufstellung geändert. Bitte aktualisieren.")
        }
    }

    // MARK: - Game state

    // PATCH /app/match/:matchID/startGame
    func startGame(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(matchId, on: req.db) else { throw Abort(.notFound) }
        guard match.reportSubmission != "cancellation", match.status != .cancelled else { throw Abort(.conflict) }
        try await YellowCardSuspension.validateLineup(for: match, on: req.db)
        try await MatchPushNotifier.Phase.start.apply(to: match, req: req)
        try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        return .ok
    }

    // PATCH /app/match/:matchID/endFirstHalf
    func endFirstHalf(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(matchId, on: req.db) else { throw Abort(.notFound) }
        try await MatchPushNotifier.Phase.halftime.apply(to: match, req: req)
        try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        return .ok
    }

    // PATCH /app/match/:matchID/startSecondHalf
    func startSecondHalf(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(matchId, on: req.db) else { throw Abort(.notFound) }
        try await MatchPushNotifier.Phase.secondHalf.apply(to: match, req: req)
        try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        return .ok
    }

    // PATCH /app/match/:matchID/endGame
    func endGame(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(matchId, on: req.db) else { throw Abort(.notFound) }
        try await MatchPushNotifier.Phase.finish.apply(to: match, req: req)
        try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        return .ok
    }

    // PATCH /app/match/:matchID/submit
    func completeGame(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("matchID", as: UUID.self)
        struct Spielbericht: Content { let text: String? }
        let input = try req.content.decode(Spielbericht.self)
        guard let match = try await Match.find(id, on: req.db) else { throw Abort(.notFound) }
        let referee = try await RefereeReport.authorize(match, req: req)
        return try await RefereeReport.complete(match: match, referee: referee, text: input.text, review: nil, req: req)
    }

    // PATCH /app/match/:matchID/noShowGame
    func noShowGame(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)

        struct NoShowRequest: Content { let winningTeam: String }
        let noShowRequest = try req.content.decode(NoShowRequest.self)

        guard let match = try await Match.find(matchId, on: req.db) else {
            throw Abort(.notFound)
        }

        let winningTeamId: UUID
        switch noShowRequest.winningTeam.lowercased() {
        case "home":
            match.score = Score(home: 6, away: 0)
            winningTeamId = match.$homeTeam.id
        case "away":
            match.score = Score(home: 0, away: 6)
            winningTeamId = match.$awayTeam.id
        default:
            throw Abort(.badRequest, reason: "Invalid winning team specified")
        }

        let previous = FixtureNotice(match)
        match.status = .cancelled
        try await match.save(on: req.db)
        // Statistics are a cache. A cache outage must not make a completed
        // cancellation appear to have failed to the team.
        do {
            try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        } catch {
            req.logger.warning("Unable to invalidate stats after no-show result: \(error)")
        }

        guard let team = try await Team.find(winningTeamId, on: req.db) else {
            throw Abort(.notFound, reason: "Winning team not found")
        }
        team.points += 3
        try await team.save(on: req.db)

        await previous.saved(match, req: req)
        return .ok
    }

    // PATCH /app/match/:matchID/teamcancel
    func teamCancelGame(req: Request) async throws -> HTTPStatus {
        struct CancellationRequest: Content { let winningTeam: String }
        let body = try req.content.decode(CancellationRequest.self)
        let id = try req.parameters.require("matchID", as: UUID.self)
        return try await MatchCancellationService.cancel(req: req, matchID: id, winningSide: body.winningTeam)
    }

    func spielabbruch(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(matchId, on: req.db) else { throw Abort(.notFound) }
        let previous = FixtureNotice(match)
        match.status = .abbgebrochen
        try await match.save(on: req.db)
        try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        await previous.saved(match, req: req)
        return .ok
    }

    // PATCH /app/match/:matchID/done
    func done(req: Request) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(matchId, on: req.db) else { throw Abort(.notFound) }

        if match.status == .done { return .ok }
        if match.reportResetAt != nil && !match.hasSubmittedReport {
            throw Abort(.conflict, reason: "Bitte zuerst einen neuen Spielbericht abgeben.")
        }
        guard match.status == .submitted || match.status == .completed else { throw Abort(.conflict) }
        let homeTeam = try await match.$homeTeam.get(on: req.db)
        let awayTeam = try await match.$awayTeam.get(on: req.db)
        func points(_ score: Score?) -> (Int, Int) {
            guard let score else { return (0, 0) }
            if score.home == score.away { return (1, 1) }
            return score.home > score.away ? (3, 0) : (0, 3)
        }
        let previous = points(match.previousFinalScore)
        let current = points(match.score)
        let service = DisciplineService(db: req.db)
        guard try await service.set(Match.schema, where: [
            "_id": matchId.uuidString, "status": match.status.rawValue
        ], changes: ["$set": ["status": GameStatus.done.rawValue] as Document,
                     "$unset": ["previousFinalScore": 1] as Document]) else { throw Abort(.conflict) }
        match.status = .done
        if current != previous {
            homeTeam.points += current.0 - previous.0
            awayTeam.points += current.1 - previous.1
            try await homeTeam.save(on: req.db)
            try await awayTeam.save(on: req.db)
        }
        try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()

        return .ok
    }

    struct RestartClockRequest: Content {
        enum Target: String, Codable { case game, first, second }
        let target: Target
        let expectedStatus: GameStatus
    }

    static func eventsToReset(_ events: [MatchEvent], half: Int?) -> [MatchEvent] {
        guard let half else { return events }
        let goals = Dictionary(uniqueKeysWithValues: events.filter { $0.type == .goal }.compactMap { goal in
            goal.id.map { ($0, goal.halfNumber) }
        })
        return events.filter { ($0.goalEventId.flatMap { goals[$0] } ?? $0.halfNumber) == half }
    }

    private func persistReset(_ match: Match, half: Int?, req: Request) async throws -> HTTPStatus {
        let id = try match.requireID()
        try await GoalEvents.withGoalWrites(on: req.db) { db in
            if half == nil || match.hasSubmittedReport || match.reportSubmission != nil || match.bericht != nil {
                try await RefereeReport.clearForReset(match, on: db)
            }
            let events = try await MatchEvent.query(on: db).filter(\.$match.$id == id).all()
            let removed = Set(try Self.eventsToReset(events, half: half).map { try $0.requireID() })
            Self.rebuildResult(match, keeping: try events.filter { !removed.contains(try $0.requireID()) })
            if !removed.isEmpty {
                try await MatchEvent.query(on: db).filter(\.$match.$id == id)
                    .filter(\.$id ~~ Array(removed)).delete()
            }
            try await match.save(on: db)
        }
        await GoalEvents.invalidate(match, req: req)
        return .ok
    }

    static func rebuildResult(_ match: Match, keeping events: [MatchEvent]) {
        match.score = Score(home: 0, away: 0)

        if var homeBlanket = match.homeBlanket {
            for i in 0..<homeBlanket.players.count {
                homeBlanket.players[i].yellowCard = 0
                homeBlanket.players[i].redYellowCard = 0
                homeBlanket.players[i].redCard = 0
            }
            match.homeBlanket = homeBlanket
        }

        if var awayBlanket = match.awayBlanket {
            for i in 0..<awayBlanket.players.count {
                awayBlanket.players[i].yellowCard = 0
                awayBlanket.players[i].redYellowCard = 0
                awayBlanket.players[i].redCard = 0
            }
            match.awayBlanket = awayBlanket
        }

        for event in events {
            if event.type == .goal {
                switch TeamStatisticsService.scoringAssignment(for: event, in: match) {
                case .home: match.score.home += 1
                case .away: match.score.away += 1
                case nil: break
                }
            } else if let player = event.$player.id, let side = TeamStatisticsService.assignment(for: event, in: match) {
                if side == .home {
                    updatePlayerCardStatus(in: &match.homeBlanket, playerId: player, cardType: event.type)
                } else {
                    updatePlayerCardStatus(in: &match.awayBlanket, playerId: player, cardType: event.type)
                }
            }
        }
    }

    func restartClock(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("matchID", as: UUID.self)
        let input = try req.content.decode(RestartClockRequest.self)
        guard let match = try await Match.find(id, on: req.db) else { throw Abort(.notFound) }
        _ = try await RefereeReport.authorize(match, req: req)
        guard match.status == input.expectedStatus,
              match.reportSubmission == nil || match.hasSubmittedReport,
              [.first, .halftime, .second, .completed, .abbgebrochen, .submitted, .done].contains(match.status)
                || (input.target == .game && match.status == .pending && match.hasSubmittedReport)
        else { throw Abort(.conflict) }

        if match.status == .done { match.previousFinalScore = match.score }
        if match.hasSubmittedReport || match.status == .done {
            match.reportSubmittedAt = match.reportSubmittedAt ?? Date()
        }
        switch input.target {
        case .game:
            match.status = .pending
            match.firstHalfStartDate = nil
            match.firstHalfEndDate = nil
            match.secondHalfStartDate = nil
        case .first:
            guard [.first, .halftime].contains(match.status) ||
                    (match.status == .abbgebrochen && match.secondHalfStartDate == nil)
            else { throw Abort(.conflict) }
            match.status = .first
            match.firstHalfStartDate = Date()
            match.firstHalfEndDate = nil
            match.secondHalfStartDate = nil
        case .second:
            guard [.second, .completed, .abbgebrochen, .submitted, .done].contains(match.status),
                  match.secondHalfStartDate != nil else { throw Abort(.conflict) }
            match.status = .second
            match.secondHalfStartDate = Date()
        }
        match.secondHalfEndDate = nil
        return try await persistReset(match, half: input.target == .game ? nil : (input.target == .first ? 1 : 2), req: req)
    }

    // GET /app/match/:matchID/resetGame
    func resetGame(req: Request) async throws -> HTTPStatus {
        // MatchAccessMiddleware also allows teams to manage their lineups.
        let user = try req.auth.require(User.self)
        guard user.type == .admin || user.type == .referee else { throw Abort(.forbidden) }
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(matchId, on: req.db) else { throw Abort(.notFound) }

        guard match.reportSubmission == nil || match.hasSubmittedReport else { throw Abort(.conflict) }
        if match.status == .done { match.previousFinalScore = match.score }
        match.status = .pending
        match.firstHalfStartDate = nil
        match.secondHalfStartDate = nil
        match.firstHalfEndDate = nil
        match.secondHalfEndDate = nil
        return try await persistReset(match, half: nil, req: req)
    }

    // GET /app/match/:matchID/resetHalftime
    func resetHalftime(req: Request) async throws -> HTTPStatus {
        // MatchAccessMiddleware also allows teams to manage their lineups.
        let user = try req.auth.require(User.self)
        guard user.type == .admin || user.type == .referee else { throw Abort(.forbidden) }
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(matchId, on: req.db) else { throw Abort(.notFound) }

        guard match.reportSubmission == nil else {
            throw Abort(.conflict, reason: "Ein eingereichter Spielbericht kann nicht zurückgesetzt werden.")
        }

        match.status = .halftime
        match.secondHalfStartDate = nil
        match.secondHalfEndDate = nil

        return try await persistReset(match, half: 2, req: req)
    }

    // GET /app/match/league/:matchID  OR  /app/match/:matchID/league
    func getLeagueFromMatch(req: Request) async throws -> League {
        let matchId = try req.parameters.require("matchID", as: UUID.self)

        guard let match = try await Match.find(matchId, on: req.db) else {
            throw Abort(.notFound, reason: "Match with ID \(matchId) not found.")
        }

        guard let seasonID = match.$season.id else {
            throw Abort(.notFound, reason: "Season not found for the match with ID \(matchId).")
        }

        guard let season = try await Season.find(seasonID, on: req.db) else {
            throw Abort(.notFound, reason: "Season with ID \(seasonID) not found.")
        }

        guard let leagueID = season.$league.id else {
            throw Abort(.notFound, reason: "League not found for the season with ID \(seasonID).")
        }

        guard let league = try await League.find(leagueID, on: req.db) else {
            throw Abort(.notFound, reason: "League with ID \(leagueID) not found.")
        }

        return league
    }
    
    // MARK: GET /admin/matches/isAnyGameLive
    func isAnyGameLive(req: Request) async throws -> IsAnyGameLiveResponse {
        let liveStatuses: [GameStatus] = [.first, .second, .halftime]

        let hasLiveMatch = try await Match.query(on: req.db)
            .filter(\.$status ~~ liveStatuses)
            .first() != nil

        return IsAnyGameLiveResponse(isAnyGameLive: hasLiveMatch)
    }

}

// MARK: - Private helpers
extension AppController {

    private func addCardEvent(req: Request, cardType: MatchEventType) async throws -> HTTPStatus {
        let matchId = try req.parameters.require("matchID", as: UUID.self)
        let cardRequest = try req.content.decode(CardRequest.self)

        guard let match = try await Match.find(matchId, on: req.db) else {
            throw Abort(.notFound, reason: "Match not found")
        }

        let assignment = try resolveCardAssignment(
            playerID: cardRequest.playerId,
            suppliedTeamID: cardRequest.teamId,
            match: match
        )
        if assignment == .home {
            updatePlayerCardStatus(in: &match.homeBlanket, playerId: cardRequest.playerId, cardType: cardType)
        } else {
            updatePlayerCardStatus(in: &match.awayBlanket, playerId: cardRequest.playerId, cardType: cardType)
        }

        try await match.save(on: req.db)

        let event = MatchEvent(
            matchId: match.id ?? UUID(),
            type: cardType,
            playerId: cardRequest.playerId,
            minute: cardRequest.minute,
            name: cardRequest.name,
            image: cardRequest.image,
            number: cardRequest.number,
            assign: assignment
        )

        guard let mid = match.id else {
            throw Abort(.internalServerError, reason: "Match ID is missing.")
        }
        event.recordedHalf = match.status == .second ? 2 : (match.status == .first ? 1 : nil)
        event.$match.id = mid

        try await event.save(on: req.db)
        MatchPushNotifier.fire(event, match: match, req: req)
        try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
        return .ok
    }


}

extension AppController {

    // MARK: - Public Endpoints

    /// GET /app/match/matchday/:day
    /// Across ALL leagues, but only for seasons marked as `primary == true`.
    func matchesForMatchday(req: Request) async throws -> [AppModels.AppMatchOverview] {
        let day = try req.parameters.require("day", as: Int.self)

        let activeSeasonIDs = try await Season.query(on: req.db)
            .filter(\.$primary == true)
            .all()
            .compactMap(\.id)

        guard !activeSeasonIDs.isEmpty else { return [] }

        let matches = try await Match.query(on: req.db)
            .filter(\.$season.$id ~~ activeSeasonIDs)
            .filter(Match.FieldKeys.gameday, .equal, day)
            .all()

        let lookup = try await buildMatchLookup(matches: matches, on: req.db)

        var mapped: [AppModels.AppMatchOverview] = []
        mapped.reserveCapacity(matches.count)

        for m in matches {
            if let ov = try await toAppMatchOverviewSafe(match: m, lookup: lookup, req: req) {
                mapped.append(ov)
            }
        }

        return mapped.sorted { lhs, rhs in
            let lDate = lhs.details.date ?? .distantFuture
            let rDate = rhs.details.date ?? .distantFuture
            if lDate != rDate { return lDate < rDate }

            let lLeague = lhs.season.league
            let rLeague = rhs.season.league
            if lLeague != rLeague { return lLeague < rLeague }

            return lhs.home.name < rhs.home.name
        }
    }

    /// GET /app/match/season/:seasonID/matchday/:day
    /// Matchday for a specific season.
    func matchesForMatchdayForSeason(req: Request) async throws -> [AppModels.AppMatchOverview] {
        let seasonID = try req.parameters.require("seasonID", as: UUID.self)
        let day = try req.parameters.require("day", as: Int.self)

        guard let _ = try await Season.query(on: req.db)
            .filter(\.$id == seasonID)
            .first()
        else {
            throw Abort(.notFound, reason: "Season not found.")
        }

        let matches = try await Match.query(on: req.db)
            .filter(\.$season.$id == seasonID)
            .filter(Match.FieldKeys.gameday, .equal, day)
            .all()

        let lookup = try await buildMatchLookup(matches: matches, on: req.db)

        var mapped: [AppModels.AppMatchOverview] = []
        mapped.reserveCapacity(matches.count)

        for m in matches {
            if let ov = try await toAppMatchOverviewSafe(match: m, lookup: lookup, req: req) {
                mapped.append(ov)
            }
        }

        return mapped.sorted { lhs, rhs in
            let lDate = lhs.details.date ?? .distantFuture
            let rDate = rhs.details.date ?? .distantFuture
            if lDate != rDate { return lDate < rDate }
            return lhs.home.name < rhs.home.name
        }
    }

    // MARK: - Matches For Date (league grouped only)

    /// Matches grouped by league (for the app).
    /// NOTE: intentionally NOT named `LeagueMatches` to avoid colliding with your live score type.
    struct AppLeagueMatches: Content {
        let league: String
        var matches: [AppModels.AppMatchOverview]
    }

    /// GET /app/match/date/:date
    /// `date` must be "yyyy-MM-dd" (no time).
    /// Returns matches on that calendar date across ALL leagues,
    /// but only for seasons marked as `primary == true`.
    ///
    /// Response: league-grouped matches ONLY.
    func matchesForDate(req: Request) async throws -> [AppLeagueMatches] {
        let dateString = try req.parameters.require("date", as: String.self)

        let (targetDate, utcCal) = try parseYMD(dateString)
        let startOfDay = utcCal.startOfDay(for: targetDate)
        guard let startOfNextDay = utcCal.date(byAdding: .day, value: 1, to: startOfDay) else {
            throw Abort(.internalServerError, reason: "Failed to compute day range.")
        }

        let activeSeasonIDs = try await Season.query(on: req.db)
            .filter(\.$primary == true)
            .all()
            .compactMap(\.id)

        guard !activeSeasonIDs.isEmpty else { return [] }

        // Keep filtering in MongoDB. Do not turn a legitimate empty date into
        // a read of every active-season match.
        let matchesForThatDate = try await Match.query(on: req.db)
            .filter(\.$season.$id ~~ activeSeasonIDs)
            .filter(Match.FieldKeys.date, .greaterThanOrEqual, startOfDay)
            .filter(Match.FieldKeys.date, .lessThan, startOfNextDay)
            .all()

        let lookup = try await buildMatchLookup(matches: matchesForThatDate, on: req.db)

        var mapped: [AppModels.AppMatchOverview] = []
        mapped.reserveCapacity(matchesForThatDate.count)

        for m in matchesForThatDate {
            if let ov = try await toAppMatchOverviewSafe(match: m, lookup: lookup, req: req) {
                mapped.append(ov)
            }
        }

        // Group by league string and sort
        let grouped = Dictionary(grouping: mapped) { $0.season.league }

        let leagues: [AppLeagueMatches] = grouped
            .map { leagueName, items in
                let sortedMatches = items.sorted { lhs, rhs in
                    let lDate = lhs.details.date ?? .distantFuture
                    let rDate = rhs.details.date ?? .distantFuture
                    if lDate != rDate { return lDate < rDate }
                    return lhs.home.name < rhs.home.name
                }
                return AppLeagueMatches(league: leagueName, matches: sortedMatches)
            }
            .sorted { $0.league.localizedCaseInsensitiveCompare($1.league) == .orderedAscending }

        return leagues
    }

    // MARK: - Available dates endpoint (primary seasons only)

    struct AvailableDatesResponse: Content {
        let dates: [String] // yyyy-MM-dd sorted
    }

    /// GET /app/match/availableDates
    ///
    /// Returns unique yyyy-MM-dd dates that actually have matches,
    /// considering ONLY matches whose season is `primary == true`.
    ///
    /// Optional query params:
    /// - from=yyyy-MM-dd
    /// - to=yyyy-MM-dd (inclusive)
    /// - around=yyyy-MM-dd + windowDays=int (default 180)
    ///
    /// Precedence:
    /// 1) from+to
    /// 2) around(+windowDays)
    /// 3) today(+/-windowDays)
    func availableMatchDates(req: Request) async throws -> AvailableDatesResponse {
        let fromStr = req.query[String.self, at: "from"]
        let toStr = req.query[String.self, at: "to"]
        let aroundStr = req.query[String.self, at: "around"]
        let windowDays = max(1, req.query[Int.self, at: "windowDays"] ?? 180)

        // calendar + parsing helper
        let utcCal = makeUTCCalendar()

        // Determine window [start, end)
        let start: Date
        let endExclusive: Date

        if let fromStr, let toStr {
            let (fromDate, _) = try parseYMD(fromStr)
            let (toDate, _) = try parseYMD(toStr)
            let s = utcCal.startOfDay(for: fromDate)
            // make `to` inclusive by adding 1 day
            guard let e = utcCal.date(byAdding: .day, value: 1, to: utcCal.startOfDay(for: toDate)) else {
                throw Abort(.badRequest, reason: "Invalid to date.")
            }
            start = s
            endExclusive = e
        } else {
            let anchorDate: Date
            if let aroundStr {
                (anchorDate, _) = try parseYMD(aroundStr)
            } else {
                anchorDate = Date()
            }

            let anchorStart = utcCal.startOfDay(for: anchorDate)
            guard
                let s = utcCal.date(byAdding: .day, value: -windowDays, to: anchorStart),
                let e = utcCal.date(byAdding: .day, value: windowDays + 1, to: anchorStart)
            else {
                throw Abort(.internalServerError, reason: "Failed to compute window.")
            }
            start = s
            endExclusive = e
        }

        let activeSeasonIDs = try await Season.query(on: req.db)
            .filter(\.$primary == true)
            .all()
            .compactMap(\.id)

        guard !activeSeasonIDs.isEmpty else {
            return AvailableDatesResponse(dates: [])
        }

        // An empty date range is a valid answer. Keeping the filter in MongoDB
        // prevents the previous fallback from loading every active match.
        let windowMatches = try await Match.query(on: req.db)
            .filter(\.$season.$id ~~ activeSeasonIDs)
            .filter(Match.FieldKeys.date, .greaterThanOrEqual, start)
            .filter(Match.FieldKeys.date, .lessThan, endExclusive)
            .all()

        let dates = uniqueDateStrings(from: windowMatches, utcCal: utcCal)
        return AvailableDatesResponse(dates: dates)
    }

    // MARK: - Safe Mapping (no eager-load)

    struct MatchLookup {
        let teamsByID: [UUID: Team]
        let seasonsByID: [UUID: Season] // league preloaded
    }

    func buildMatchLookup(matches: [Match], on db: Database) async throws -> MatchLookup {
        let teamIDs = Array(Set(matches.flatMap { [ $0.$homeTeam.id, $0.$awayTeam.id ] }))
        let seasonIDs = Array(Set(matches.compactMap { $0.$season.id }))

        let teams = try await Team.query(on: db)
            .filter(\.$id ~~ teamIDs)
            .all()

        let seasons = try await Season.query(on: db)
            .filter(\.$id ~~ seasonIDs)
            .with(\.$league)
            .all()

        let teamsByID: [UUID: Team] = Dictionary(uniqueKeysWithValues: teams.compactMap { t in
            guard let id = t.id else { return nil }
            return (id, t)
        })

        let seasonsByID: [UUID: Season] = Dictionary(uniqueKeysWithValues: seasons.compactMap { s in
            guard let id = s.id else { return nil }
            return (id, s)
        })

        return MatchLookup(teamsByID: teamsByID, seasonsByID: seasonsByID)
    }

    /// Converts a `Match` to `AppMatchOverview` without relying on eager-loaded parents.
    /// Returns nil when required references are missing.
    func toAppMatchOverviewSafe(
        match: Match,
        lookup: MatchLookup,
        req: Request
    ) async throws -> AppModels.AppMatchOverview? {
        guard let matchID = match.id else {
            req.logger.warning("Skipping match without id.")
            return nil
        }

        guard let seasonID = match.$season.id else {
            req.logger.warning("Skipping match \(matchID) because season id is nil.")
            return nil
        }
        guard let season = lookup.seasonsByID[seasonID] else {
            req.logger.warning("Skipping match \(matchID) because season \(seasonID) is missing.")
            return nil
        }
        guard let league = season.league else {
            req.logger.warning("Skipping match \(matchID) because league is missing on season \(seasonID).")
            return nil
        }

        let homeID = match.$homeTeam.id
        let awayID = match.$awayTeam.id

        guard let home = lookup.teamsByID[homeID] else {
            req.logger.warning("Skipping match \(matchID) because home team \(homeID) is missing.")
            return nil
        }
        guard let away = lookup.teamsByID[awayID] else {
            req.logger.warning("Skipping match \(matchID) because away team \(awayID) is missing.")
            return nil
        }

        let leagueOverview = try league.toAppLeagueOverview()
        let appSeason = try season.toAppSeason()

        let homeOverview = AppModels.AppTeamOverview(
            id: try home.requireID(),
            sid: home.sid ?? "",
            league: leagueOverview,
            points: home.points,
            logo: home.logo,
            name: home.teamName,
            shortName: home.shortName,
            stats: nil
        )

        let awayOverview = AppModels.AppTeamOverview(
            id: try away.requireID(),
            sid: away.sid ?? "",
            league: leagueOverview,
            points: away.points,
            logo: away.logo,
            name: away.teamName,
            shortName: away.shortName,
            stats: nil
        )

        let homeMini: MiniBlankett = match.homeBlanket?.toMini()
            ?? Blankett(
                name: home.teamName,
                dress: home.trikot.home,
                logo: home.logo,
                players: [],
                coach: home.coach
            ).toMini()

        let awayMini: MiniBlankett = match.awayBlanket?.toMini()
            ?? Blankett(
                name: away.teamName,
                dress: away.trikot.away,
                logo: away.logo,
                players: [],
                coach: away.coach
            ).toMini()

        return AppModels.AppMatchOverview(
            id: matchID,
            details: match.details,
            score: match.score,
            season: appSeason,
            away: awayOverview,
            home: homeOverview,
            homeBlanket: homeMini,
            awayBlanket: awayMini,
            status: match.status,
            firstHalfStartDate: match.firstHalfEndDate,
            secondHalfStartDate: match.secondHalfStartDate,
            reportSubmitted: match.hasSubmittedReport
        )
    }
}

// MARK: - File-private helpers

private func makeUTCCalendar() -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
    return cal
}

private func parseYMD(_ ymd: String) throws -> (Date, Calendar) {
    let utcCal = makeUTCCalendar()

    let fmt = DateFormatter()
    fmt.calendar = utcCal
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = TimeZone(secondsFromGMT: 0)
    fmt.dateFormat = "yyyy-MM-dd"

    guard let d = fmt.date(from: ymd) else {
        throw Abort(.badRequest, reason: "Invalid date format. Use yyyy-MM-dd.")
    }
    return (d, utcCal)
}

private func uniqueDateStrings(from matches: [Match], utcCal: Calendar) -> [String] {
    var set = Set<String>()
    set.reserveCapacity(matches.count)

    let fmt = DateFormatter()
    fmt.calendar = utcCal
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = TimeZone(secondsFromGMT: 0)
    fmt.dateFormat = "yyyy-MM-dd"

    for m in matches {
        guard let d = m.details.date else { continue }
        set.insert(fmt.string(from: d))
    }

    return set.sorted()
}
