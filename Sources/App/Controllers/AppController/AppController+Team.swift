//
//  File.swift
//  oekfbbackend
//
//  Created by Alon Yakoby on 09.12.25.
//

import Foundation
import Vapor
import Fluent

// MARK: - AppController player & team endpoints
struct UpdateTrainerRequest: Content {
    let name: String?
    let email: String?
    let nationality: String?
    let image: File?   // ⬅️ MUST be File for upload
}

struct UpdateTeamFotoRequest: Content {
    let coverimg: File
}

struct TeamFotoResponse: Content {
    let coverimg: String?
}

// MARK: - TEAM ENDPOINTS
extension AppController {
    
    func setupTeamRoutes(on root: RoutesBuilder) {
        let team = root.grouped("team")

        team.get("sid", ":sid", use: getTeamBySID)
        let ownedTeam = team.grouped(":teamID").grouped(TeamParameterAccessMiddleware(parameter: "teamID"))
        ownedTeam.get(use: getTeamByID)
        ownedTeam.get("fixtures", use: getFixturesByTeamID)
        ownedTeam.patch("players", ":playerID", use: updateTeamPlayer)
        ownedTeam.delete("players", ":playerID", "membership", use: PlayerAccounts.removeTeamPlayer)
        ownedTeam.get("balance", use: getTeamBalance)
        ownedTeam.get("overdraft", use: setOverdraftLimit)
        ownedTeam.get("overdraftInfo", use: getOverdraftInfo)
        ownedTeam.get("teamfoto", use: getTeamFoto)
        ownedTeam.on(.PUT, "president", body: .collect(maxSize: "10mb"), use: updateTeamPresident)
        ownedTeam.delete("president", use: removeTeamPresident)
        ownedTeam.on(.PUT, "teamfoto", body: .collect(maxSize: "11mb"), use: updateTeamFoto)

        // Trainer (kept as-is but grouped neatly)
        let trainer = root.grouped("trainer", ":teamID")
            .grouped(TeamParameterAccessMiddleware(parameter: "teamID"))
        trainer.on(.PUT, body: .collect(maxSize: "10mb"), use: updateTeamTrainer)
        trainer.on(.PUT, "alt", body: .collect(maxSize: "10mb"), use: updateTeamAltTrainer)
        trainer.get(use: getTrainer)
        trainer.get("alt", use: getAltTrainer)

    }

    struct UpdateTeamPlayerRequest: Content {
        let bank: Bool?
        let isCaptain: Bool?
    }

    // PATCH /app/team/:teamID/players/:playerID
    // Bench status and captain assignment can only be changed for a player on
    // the authenticated team's roster. Assigning captain clears any previous one.
    func updateTeamPlayer(req: Request) async throws -> Player.Public {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let playerID = try req.parameters.require("playerID", as: UUID.self)
        let body = try req.content.decode(UpdateTeamPlayerRequest.self)
        guard body.bank != nil || body.isCaptain != nil else {
            throw Abort(.badRequest, reason: "No updatable fields provided.")
        }
        _ = try await ApplicationAccess.requireTeam(teamID, req: req)
        guard let player = try await Player.query(on: req.db)
            .filter(\.$id == playerID)
            .filter(\.$team.$id == teamID)
            .first()
        else { throw Abort(.notFound, reason: "Player not found in this team.") }

        try await req.db.transaction { database async throws -> Void in
            if body.isCaptain == true {
                let currentCaptains = try await Player.query(on: database)
                    .filter(\.$team.$id == teamID)
                    .filter(\.$isCaptain == true)
                    .all()
                for captain in currentCaptains where captain.id != playerID {
                    captain.isCaptain = false
                    try await ClubMembership.savePlayer(captain, on: database)
                }
            }
            if let bank = body.bank { player.bank = bank }
            if let isCaptain = body.isCaptain { player.isCaptain = isCaptain }
            try await ClubMembership.savePlayer(player, on: database)
        }
        return player.asPublic()
    }

    // GET /app/team/:teamID/teamfoto
    func getTeamFoto(req: Request) async throws -> TeamFotoResponse {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(teamID, req: req)
        let coverImage = try await team.resolvedCoverImage(on: req.db).get()
        return TeamFotoResponse(coverimg: coverImage)
    }

    // PUT /app/team/:teamID/teamfoto (multipart/form-data, coverimg file)
    func updateTeamFoto(req: Request) async throws -> TeamFotoResponse {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(teamID, req: req)
        let payload = try req.content.decode(UpdateTeamFotoRequest.self)
        try UploadValidation.validate(payload.coverimg, allowed: [.jpeg, .png])

        let firebaseManager = req.application.firebaseManager
        try await firebaseManager.authenticate().get()
        let url = try await firebaseManager.uploadFile(
            file: payload.coverimg,
            to: "teams/\(teamID.uuidString)/coverimg/\(UUID().uuidString)"
        ).get()

        team.coverimg = url
        try await ClubMembership.saveProfile(team, on: req.db)
        return TeamFotoResponse(coverimg: url)
    }

    // MARK: - Overdraft Info DTO
    struct TeamOverdraftInfoResponse: Content {
        /// Can be nil (unknown/not set), false, or true depending on stored value
        let overdraft: Bool?
        /// Can be nil if not set
        let overdraftDate: Date?
    }

    // GET /app/team/:teamID/overdraftInfo
    func getOverdraftInfo(req: Request) async throws -> TeamOverdraftInfoResponse {
        let teamID = try req.parameters.require("teamID", as: UUID.self)

        guard let team = try await Team.find(teamID, on: req.db) else {
            throw Abort(.notFound, reason: "Team not found.")
        }

        return TeamOverdraftInfoResponse(
            overdraft: team.overdraft,
            overdraftDate: team.overdraftDate
        )
    }

    // GET /app/team/:teamID
    func getTeamByID(req: Request) async throws -> AppModels.AppTeam {
        guard let teamID = req.parameters.get("teamID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid team ID.")
        }

        guard let team = try await Team.query(on: req.db)
            .filter(\.$id == teamID)
            .with(\.$league)
            .with(\.$players)
            .first()
        else {
            throw Abort(.notFound, reason: "Team not found.")
        }
        try ApplicationAccess.authorize(team: team, req: req)

        let leagueOverview = try team.league?.toAppLeagueOverview()
        ?? AppModels.AppLeagueOverview(id: UUID(), name: "Unknown", code: "", state: .wien, logo: nil)

        let teamOverview = try await team.toAppTeamOverview(league: leagueOverview, req: req).get()

        let rosterPlayers = team.players.filter { !$0.isFrozen }.captainFirst
        let ids = rosterPlayers.compactMap(\.id)
        let leagues = Dictionary(uniqueKeysWithValues: ids.map { ($0, team.$league.id) })
        let playerStats = try await PlayerStatisticsService.calculate(playerIDs: ids, activeLeagueIDs: leagues, on: req.db).get()
        let playerOverviews = try await rosterPlayers.asyncMap { player in
            let pair = player.id.flatMap { playerStats[$0] }
            return try await player.toAppPlayer(team: teamOverview, stats: pair?.all ?? PlayerStatisticsService.emptyStats(), seasonStats: pair?.season, req: req)
        }
        
        return try await team.toAppTeam(league: leagueOverview, players: playerOverviews, statistics: TeamStatsPair(all: teamOverview.stats ?? TeamStatisticsService.emptyStats(), season: teamOverview.seasonStats ?? TeamStatisticsService.emptyStats()), req: req).get()
    }

    // MARK: - GET /app/team/:teamID/balance
    func getTeamBalance(req: Request) async throws -> Double {
        guard let teamID = req.parameters.get("teamID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid team ID.")
        }

        guard let team = try await Team.query(on: req.db)
            .filter(\.$id == teamID)
            .first()
        else {
            throw Abort(.notFound, reason: "Team not found.")
        }

        // normalize: return 0.0 if nil (or return nil if you prefer optional)
        return team.balance ?? 0.0
    }

    // GET /app/team/sid/:sid
    func getTeamBySID(req: Request) async throws -> AppModels.AppTeam {
        guard let sid = req.parameters.get("sid", as: String.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid team SID.")
        }

        guard let team = try await Team.query(on: req.db)
            .filter(\.$sid == sid)
            .with(\.$league)
            .with(\.$players)
            .first()
        else {
            throw Abort(.notFound, reason: "Team not found.")
        }
        try ApplicationAccess.authorize(team: team, req: req)

        let leagueOverview = try team.league?.toAppLeagueOverview()
        ?? AppModels.AppLeagueOverview(id: UUID(), name: "Unknown", code: "", state: .wien, logo: nil)

        let teamOverview = try await team.toAppTeamOverview(league: leagueOverview, req: req).get()

        let rosterPlayers = team.players.filter { !$0.isFrozen }.captainFirst
        let ids = rosterPlayers.compactMap(\.id)
        let leagues = Dictionary(uniqueKeysWithValues: ids.map { ($0, team.$league.id) })
        let playerStats = try await PlayerStatisticsService.calculate(playerIDs: ids, activeLeagueIDs: leagues, on: req.db).get()
        let playerOverviews = try await rosterPlayers.asyncMap { player in
            let pair = player.id.flatMap { playerStats[$0] }
            return try await player.toAppPlayer(team: teamOverview, stats: pair?.all ?? PlayerStatisticsService.emptyStats(), seasonStats: pair?.season, req: req)
        }

        return try await team.toAppTeam(league: leagueOverview, players: playerOverviews, statistics: TeamStatsPair(all: teamOverview.stats ?? TeamStatisticsService.emptyStats(), season: teamOverview.seasonStats ?? TeamStatisticsService.emptyStats()), req: req).get()
    }
    
    func getFixturesByTeamID(req: Request) async throws -> [GameDayGroup] {
        guard let teamID = req.parameters.get("teamID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid team ID.")
        }

        // 1️⃣ Load the team and its league
        guard let team = try await Team.query(on: req.db)
            .filter(\.$id == teamID)
            .with(\.$league)
            .first()
        else {
            throw Abort(.notFound, reason: "Team not found.")
        }

        guard let league = team.league else {
            throw Abort(.notFound, reason: "No league associated with this team.")
        }

        // Optional query parameter ?onlyPrimary=true
        let onlyPrimary = (try? req.query.get(Bool.self, at: "onlyPrimary")) ?? false

        var query = Match.query(on: req.db).group(.or) {
            $0.filter(\.$homeTeam.$id == teamID)
            $0.filter(\.$awayTeam.$id == teamID)
        }.with(\.$homeTeam).with(\.$awayTeam).with(\.$season) { $0.with(\.$league) }
        if onlyPrimary {
            let ids = try await Season.query(on: req.db).filter(\.$league.$id == league.id)
                .filter(\.$primary == true).all(\.$id)
            guard !ids.isEmpty else { return [] }
            query = query.filter(\.$season.$id ~~ ids)
        }
        let matches = try await query.all()

        // 4️⃣ Group by gameday and sort by date
        let grouped = Dictionary(grouping: matches) { $0.details.gameday }
            .sorted { $0.key < $1.key }

        let leagueOverview = try league.toAppLeagueOverview()
        var groups: [GameDayGroup] = []

        for (day, matchesForDay) in grouped {
            let sortedMatches = matchesForDay.sorted {
                ($0.details.date ?? .distantPast) < ($1.details.date ?? .distantPast)
            }

            let appMatches: [AppModels.AppMatchOverview] = try await sortedMatches.asyncMap { match in
                let home = match.homeTeam
                let away = match.awayTeam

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

                let season = try match.season?.toAppSeason() ?? AppModels.AppSeason(
                    id: match.$season.id?.uuidString ?? "00000000-0000-0000-0000-000000000000",
                    league: league.name,
                    leagueId: try league.requireID(),
                    name: "Ohne Saisonzuordnung"
                )

                return AppModels.AppMatchOverview(
                    id: try match.requireID(),
                    details: match.details,
                    score: match.score,
                    season: season,
                    away: awayOverview,
                    home: homeOverview,
                    homeBlanket: (match.homeBlanket ?? Blankett(
                        name: home.teamName,
                        dress: home.trikot.home,
                        logo: home.logo,
                        players: []
                    )).toMini(),
                    awayBlanket: (match.awayBlanket ?? Blankett(
                        name: away.teamName,
                        dress: away.trikot.away,
                        logo: away.logo,
                        players: []
                    )).toMini(),
                    status: match.status,
                    firstHalfStartDate: match.firstHalfEndDate,
                    secondHalfStartDate: match.secondHalfStartDate
                )
            }

            groups.append(GameDayGroup(
                gameday: day,
                date: matchesForDay.compactMap(\.details.date).min(),
                matches: appMatches
            ))
        }

        return groups
    }

    // PUT /app/team/:teamID/trainer
    func updateTeamTrainer(_ req: Request) async throws -> HTTPStatus {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let payload = try req.content.decode(UpdateTrainerRequest.self)

        // If all optional fields are nil -> 400
        if payload.name == nil && payload.email == nil && payload.nationality == nil && payload.image == nil {
            throw Abort(.badRequest, reason: "No updatable fields provided.")
        }

        guard let team = try await Team.find(teamID, on: req.db) else {
            throw Abort(.notFound, reason: "Team not found")
        }

        let existingCoach = team.coach

        // If there is no existing coach and no name was provided,
        // we don't have a non-empty name for Trainer.name (non-optional).
        if existingCoach == nil && payload.name == nil {
            throw Abort(
                .badRequest,
                reason: "Trainer name is required when setting a trainer for the first time."
            )
        }

        // --- Firebase upload for trainer image (if a file was sent) ---

        var finalImageURL: String? = existingCoach?.image

        if let imageFile = payload.image, imageFile.data.readableBytes > 0 {
            try UploadValidation.validate(imageFile, allowed: [.jpeg, .png])
            let firebaseManager = req.application.firebaseManager

            // e.g. trainers/<teamUUID>/trainer_image
            let basePath = "trainers/\(teamID.uuidString)"
            let trainerImagePath = "\(basePath)/trainer_image"

            // authenticate & upload, get public download URL back
            try await firebaseManager.authenticate().get()
            let uploadedURL = try await firebaseManager
                .uploadFile(file: imageFile, to: trainerImagePath)
                .get()

            finalImageURL = uploadedURL
        }

        let updatedCoach = Trainer(
            name: payload.name ?? existingCoach?.name ?? "Unbekannt",
            email: payload.email ?? existingCoach?.email,
            image: finalImageURL,
            nationality: payload.nationality ?? existingCoach?.nationality
        )

        team.coach = updatedCoach

        try await ClubMembership.saveProfile(team, on: req.db)
        return .ok
    }

    // GET /app/team/:teamID/trainer
    func getTrainer(req: Request) async throws -> Trainer {
        let teamID = try req.parameters.require("teamID", as: UUID.self)

        guard let team = try await Team.find(teamID, on: req.db) else {
            throw Abort(.notFound, reason: "Team not found.")
        }

        guard let coach = team.coach else {
            throw Abort(.notFound, reason: "Trainer not set for this team.")
        }

        return coach
    }
    
    // GET /app/team/:teamID/trainer
    func getAltTrainer(req: Request) async throws -> Trainer {
        let teamID = try req.parameters.require("teamID", as: UUID.self)

        guard let team = try await Team.find(teamID, on: req.db) else {
            throw Abort(.notFound, reason: "Team not found.")
        }

        guard let altCoach = team.altCoach else {
            throw Abort(.notFound, reason: "Trainer not set for this team.")
        }

        return altCoach
    }

    // GET /app/team/:teamID/overdraft
    func setOverdraftLimit(req: Request) async throws -> HTTPStatus {
        let fees = try await FeeService.forRequest(req)
        let teamID = try req.parameters.require("teamID", as: UUID.self)

        guard let team = try await Team.find(teamID, on: req.db) else {
            throw Abort(.notFound, reason: "Team not found.")
        }

        // 1) balance must exist
        guard let balance = team.balance else {
            throw Abort(.badRequest, reason: "Team balance not available")
        }

        // 2) overdraft must not already be set
        guard team.overdraft == false else {
            throw Abort(.badRequest, reason: "Overdraft already set")
        }

        // 3) balance must be below 0
        guard balance < 0 else {
            throw Abort(.badRequest, reason: "Balance is non-negative; overdraft cannot be applied")
        }

        team.overdraft = true

        // 4) next Tuesday @ 12:00 Europe/Vienna (same logic as your original)
        let calendar = Calendar(identifier: .gregorian)
        let now = Date.viennaNow
        let weekday = calendar.component(.weekday, from: now)

        // Tuesday is 3 in Gregorian calendar where Sunday = 1
        let daysUntilTuesday = (3 - weekday + 7) % 7
        let nextTuesday = calendar.date(
            byAdding: .day,
            value: (daysUntilTuesday == 0 ? 7 : daysUntilTuesday),
            to: now
        )!

        var tuesdayComponents = calendar.dateComponents([.year, .month, .day], from: nextTuesday)
        tuesdayComponents.hour = 12
        tuesdayComponents.minute = 0
        tuesdayComponents.second = 0

        let overdraftDate = calendar.date(from: tuesdayComponents)!
        let viennaTimeZone = TimeZone(identifier: "Europe/Vienna")!
        let viennaOverdraftDate = overdraftDate.addingTimeInterval(
            TimeInterval(viennaTimeZone.secondsFromGMT(for: overdraftDate))
        )

        team.overdraftDate = viennaOverdraftDate

        // 5) create Rechnung + decrease balance
        let year = calendar.component(.year, from: Date.viennaNow)
        let randomFiveDigitNumber = String(format: "%05d", Int.random(in: 0..<100000))
        let invoiceNumber = "\(year)\(randomFiveDigitNumber)"

        let rechnungAmount = fees.fee(.overdraft).euros

        let rechnung = Rechnung(
            team: team.id,
            teamName: team.teamName,
            number: invoiceNumber,
            summ: rechnungAmount,
            topay: nil,
            previousBalance: team.balance,
            kennzeichen: "Overdraft"
        )

        rechnung.appliedFee = fees.fee(.overdraft)
        try await rechnung.save(on: req.db)

        team.balance = balance - rechnungAmount
        try await team.save(on: req.db)

        return .ok
    }

    // PUT /app/trainer/:teamID/alt
    func updateTeamAltTrainer(_ req: Request) async throws -> HTTPStatus {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let payload = try req.content.decode(UpdateTrainerRequest.self)

        // If all optional fields are nil -> 400
        if payload.name == nil && payload.email == nil && payload.nationality == nil && payload.image == nil {
            throw Abort(.badRequest, reason: "No updatable fields provided.")
        }

        guard let team = try await Team.find(teamID, on: req.db) else {
            throw Abort(.notFound, reason: "Team not found")
        }

        let existingAltCoach = team.altCoach

        // If there is no existing alt coach and no name was provided,
        // we don't have a non-empty name for Trainer.name (non-optional).
        if existingAltCoach == nil && payload.name == nil {
            throw Abort(
                .badRequest,
                reason: "Trainer name is required when setting an alternative trainer for the first time."
            )
        }

        // --- Firebase upload for alt trainer image (if a file was sent) ---
        var finalImageURL: String? = existingAltCoach?.image

        if let imageFile = payload.image, imageFile.data.readableBytes > 0 {
            try UploadValidation.validate(imageFile, allowed: [.jpeg, .png])
            let firebaseManager = req.application.firebaseManager

            // e.g. trainers/<teamUUID>/alt_trainer_image
            let basePath = "trainers/\(teamID.uuidString)"
            let altTrainerImagePath = "\(basePath)/alt_trainer_image"

            try await firebaseManager.authenticate().get()
            let uploadedURL = try await firebaseManager
                .uploadFile(file: imageFile, to: altTrainerImagePath)
                .get()

            finalImageURL = uploadedURL
        }

        let updatedAltCoach = Trainer(
            name: payload.name ?? existingAltCoach?.name ?? "Unbekannt",
            email: payload.email ?? existingAltCoach?.email,
            image: finalImageURL,
            nationality: payload.nationality ?? existingAltCoach?.nationality
        )

        team.altCoach = updatedAltCoach

        try await ClubMembership.saveProfile(team, on: req.db)
        return .ok
    }

    func updateTeamPresident(_ req: Request) async throws -> HTTPStatus {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(teamID, req: req)
        let payload = try req.content.decode(UpdateTrainerRequest.self)
        let existing = team.president
        guard let name = (payload.name ?? existing?.name)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            throw Abort(.badRequest, reason: "President name is required.")
        }

        var image = existing?.image
        if let file = payload.image {
            try UploadValidation.validate(file, allowed: [.jpeg, .png])
            let firebase = req.application.firebaseManager
            try await firebase.authenticate().get()
            image = try await firebase.uploadFile(
                file: file, to: "teams/\(teamID.uuidString)/president/\(UUID().uuidString)"
            ).get()
        }

        let email = payload.email ?? existing?.email
        let nationality = payload.nationality ?? existing?.nationality
        team.president = Trainer(
            name: name,
            email: email == "" ? nil : email,
            image: image,
            nationality: nationality == "" ? nil : nationality
        )
        try await ClubMembership.saveProfile(team, on: req.db)
        return .ok
    }

    func removeTeamPresident(_ req: Request) async throws -> HTTPStatus {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(teamID, req: req)
        team.president = nil
        try await ClubMembership.saveProfile(team, on: req.db)
        return .noContent
    }

}
