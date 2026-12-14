//
//  File.swift
//  oekfbbackend
//
//  Created by Alon Yakoby on 09.12.25.
//

import Foundation
import Vapor
import Fluent

// MARK: - AppController player endpoints

struct UpdatePlayerRequest: Content {
    let email: String?
    let playerNumber: String?
    let bank: Bool?
    let image: File?
}

extension AppController {
    func setupPlayerRoutes(on root: RoutesBuilder) {
        let player = root.grouped("player")

        let ownedPlayer = player.grouped(":playerID")
            .grouped(PlayerParameterAccessMiddleware(parameter: "playerID"))
        ownedPlayer.get(use: getPlayerByID)
        ownedPlayer.on(.PUT, "email", body: .collect(maxSize: "11mb"), use: updatePlayerEmailAddress)
        player.get("sid", ":sid", use: getPlayerBySID)

        // Backwards-compatible alias used by older app versions.
        root.grouped(":playerID")
            .grouped(PlayerParameterAccessMiddleware(parameter: "playerID"))
            .on(.PUT, "email", body: .collect(maxSize: "11mb"), use: updatePlayerEmailAddress)

        // Team registration via app
        root.on(
            .POST,
            "register", "team",
            body: .collect(maxSize: "20mb"),
            use: registerTeamPlayer
        )
    }

    // GET /app/player/:playerID
    func getPlayerByID(req: Request) async throws -> AppModels.AppPlayer {
        guard let playerID = req.parameters.get("playerID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid player ID.")
        }

        let playerOptional = try await Player.query(on: req.db)
            .filter(\.$id == playerID)
            .with(\.$team) { $0.with(\.$league) }
            .first()

        guard let player = playerOptional, !player.isFrozen else {
            throw Abort(.notFound, reason: "Player not found.")
        }
        _ = try await ApplicationAccess.requirePlayer(try player.requireID(), req: req)

        guard let teamModel = player.team else {
            throw Abort(.notFound, reason: "Team not found for this player.")
        }
        guard let league = teamModel.league else {
            throw Abort(.notFound, reason: "League not found for this player.")
        }

        // events → AppMatchEvent

        let leagueOverview = try league.toAppLeagueOverview()

        let teamOverview = try await teamModel
            .toAppTeamOverview(league: leagueOverview, req: req)
            .get()

        // 0 or 1 next match, as array
        let nextMatches = try await teamModel.fetchNextAppNextMatches(on: req)
        let snapshot = try await PlayerStatisticsService.loadProfileHistory(for: playerID, on: req.db).get()
        let appEvents = try await MatchEvent.toAppMatchEvents(snapshot.events, on: req)
        let seasons = try await ClientController(path: "webClient")
            .seasonsForPlayerFast(player: player, league: league, req: req, snapshot: snapshot).get()
        let stats = snapshot.profileHistoryStats(activeLeagueID: league.id)

        return try await player.toAppPlayer(
            team: teamOverview,
            events: appEvents,
            nextMatches: nextMatches,
            stats: stats.all,
            seasonStats: stats.season,
            matches: seasons,
            req: req
        )
    }

    // GET /app/player/sid/:sid
    func getPlayerBySID(req: Request) async throws -> AppModels.AppPlayer {
        guard let sid = req.parameters.get("sid", as: String.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid player SID.")
        }

        let playerOptional = try await Player.query(on: req.db)
            .filter(\.$sid == sid)
            .filter(\.$frozenHistoryTargetID == nil)
            .with(\.$team) { $0.with(\.$league) }
            .first()

        guard let player = playerOptional, !player.isFrozen else {
            throw Abort(.notFound, reason: "Player not found.")
        }
        _ = try await ApplicationAccess.requirePlayer(try player.requireID(), req: req)

        guard let teamModel = player.team else {
            throw Abort(.notFound, reason: "Team not found for this player.")
        }
        guard let league = teamModel.league else {
            throw Abort(.notFound, reason: "League not found for this player.")
        }


        let leagueOverview = try league.toAppLeagueOverview()

        let teamOverview = try await teamModel
            .toAppTeamOverview(league: leagueOverview, req: req)
            .get()

        let nextMatches = try await teamModel.fetchNextAppNextMatches(on: req)
        let playerID = try player.requireID()
        let snapshot = try await PlayerStatisticsService.loadProfileHistory(for: playerID, on: req.db).get()
        let appEvents = try await MatchEvent.toAppMatchEvents(snapshot.events, on: req)
        let seasons = try await ClientController(path: "webClient")
            .seasonsForPlayerFast(player: player, league: league, req: req, snapshot: snapshot).get()
        let stats = snapshot.profileHistoryStats(activeLeagueID: league.id)

        return try await player.toAppPlayer(
            team: teamOverview,
            events: appEvents,
            nextMatches: nextMatches,
            stats: stats.all,
            seasonStats: stats.season,
            matches: seasons,
            req: req
        )
    }
    
    // PUT /app/player/:playerID/email
    func updatePlayerEmailAddress(_ req: Request) async throws -> HTTPStatus {
        let playerID = try req.parameters.require("playerID", as: UUID.self)
        let payload = try req.content.decode(UpdatePlayerRequest.self)

        if payload.email == nil && payload.playerNumber == nil && payload.image == nil && payload.bank == nil {
            throw Abort(.badRequest, reason: "No updatable fields provided.")
        }

        let player = try await ApplicationAccess.requirePlayer(playerID, req: req)

        if let image = payload.image {
            try UploadValidation.validate(image, allowed: [.jpeg, .png])
            let firebaseManager = req.application.firebaseManager
            try await firebaseManager.authenticate().get()
            player.image = try await firebaseManager.uploadFile(
                file: image,
                to: "players/\(playerID.uuidString)/image/\(UUID().uuidString)"
            ).get()
        }

        if let newEmail = payload.email {
            player.email = newEmail
        }

        if let newNumber = payload.playerNumber {
            player.number = newNumber
        }

        if let bank = payload.bank { player.bank = bank }

        try await player.save(on: req.db)
        return .ok // 200, empty body
    }

}
