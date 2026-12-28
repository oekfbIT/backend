//
//  AppController+Transfer.swift
//  oekfbbackend
//
//  Created by Alon Yakoby on 18.12.25.
//

import Foundation
import Vapor
import Fluent

// MARK: - Transfer Endpoints (App)
extension AppController {

    struct TransferPlayerOption: Content {
        let id: UUID?
        let sid: String
        let image: String?
        let name: String
        let number: String
        let team: UUID?
        let nationality: String
        let position: String
        let eligibility: PlayerEligibility
        let status: Bool?
        let isCaptain: Bool?
        var goals: Int? = nil
        var appearances: Int? = nil
    }

    struct TeamTransferHistoryEntry: Content {
        let transfer: Transfer
        let seasonName: String?
    }

    struct TransferOptionsPage: Content {
        let items: [TransferPlayerOption]
        let next: SeasonTransfers.OptionsCursor?
        let supportsFilters: Bool
        var supportsMarketSort: Bool = true
        var supportsAppearances: Bool = true
    }

    private struct TransferOptionsQuery: Content {
        var afterName: String?
        var afterID: UUID?
        var search: String?
        var leagueID: UUID?
        var withoutTeam: Bool?
        var eligibility: PlayerEligibility?
        var nationality: String?
        var sort: SeasonTransfers.MarketSort?
        var minimumGoals: Int?
        var minimumAppearances: Int?
    }

    func setupTransferRoutes(on root: RoutesBuilder) {
        let transfers = root.grouped("transfer")

        // listing
        transfers.grouped(AdminOnlyMiddleware()).get(use: indexTransfers)

        // single
        transfers.get(":id", use: getTransferByID)

        // create (app flow)
        transfers.post("create", use: createTransfer)

        // Opt-in recruitment of players who left a team through the player account.
        let recruitment = transfers.grouped("v2")
        recruitment.post("create", use: createRecruitmentTransfer)
        recruitment.get("options", ":teamID", "page", use: getRecruitmentOptionsPage)
        recruitment.get("options", ":teamID", "nationalities", use: getRecruitmentNationalities)

        // confirm / reject
        transfers.get("confirm", ":id", use: confirmTransfer)
        transfers.get("reject", ":id", use: rejectTransfer)
        transfers.post("withdraw", ":id", use: withdrawTransfer)

        // relations
        transfers.get("history", "seasons", use: transferHistory)
        transfers.get("league", ":leagueID", use: leagueTransfers)
        transfers.get("team", ":teamID", use: getTransfersByTeam)
        transfers.get("team", ":teamID", "history", use: getTeamTransferHistory)
        transfers.get("player", ":playerID", use: getTransfersByPlayer)

        // options
        transfers.get("options", ":teamID", use: getTransfersOptions)
        transfers.get("options", ":teamID", "page", use: getTransferOptionsPage)
        // ✅ NEW: transfer market open check
        transfers.get("isOpen", use: isTransferMarketOpen)
        transfers.get("isOpen", ":teamID", use: isTeamTransferWindowOpen)

    }

    // MARK: - GET /app/transfer
    struct LeagueTransfer: Content {
        let id, player: UUID
        let playerName, playerImage, teamName, teamImage: String
        let originName, originImage: String?
        let date: Date?
    }

    struct TransferHistory: Content {
        let seasons: [Int]
        let selected: Int
        let items: [LeagueTransfer]
    }

    func transferHistory(req: Request) async throws -> TransferHistory {
        func accepted() -> QueryBuilder<Transfer> {
            Transfer.query(on: req.db).filter(\.$status == .angenommen).filter(\.$revokedAt == nil)
        }
        let calendar = TransferCalendar.calendar
        let current = TransferCalendar.season(containing: Date()).start
        let latest = calendar.component(.year, from: current)
        let oldest = try await accepted().filter(\.$created != nil).sort(\.$created, .ascending).first()
        let first = calendar.component(.year, from: TransferCalendar.season(containing: oldest?.created ?? current).start)
        let seasons = Array((min(first, latest)...latest).reversed())
        let selected = req.query[Int.self, at: "season"] ?? latest
        guard seasons.contains(selected),
              let start = calendar.date(from: DateComponents(year: selected, month: 6, day: 1)) else {
            throw Abort(.badRequest, reason: "Invalid transfer season")
        }
        let query = accepted()
        filterTransfers(query, in: TransferCalendar.season(containing: start))
        let items = try await query.all().map(publicTransfer)
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        return TransferHistory(seasons: seasons, selected: selected, items: items)
    }

    private func filterTransfers(_ query: QueryBuilder<Transfer>, in period: DateInterval) {
        query.group(.or) { dates in
            dates.group(.and) { $0.filter(\.$completedAt >= period.start).filter(\.$completedAt < period.end) }
            dates.group(.and) {
                $0.filter(\.$completedAt == nil).filter(\.$created >= period.start).filter(\.$created < period.end)
            }
        }
    }

    private func publicTransfer(_ move: Transfer) throws -> LeagueTransfer {
        let date = move.completedAt ?? move.created
        return LeagueTransfer(id: try move.requireID(), player: move.player,
            playerName: move.playerName, playerImage: move.playerImage,
            teamName: move.teamName, teamImage: move.teamImage,
            originName: move.originName, originImage: move.originImage, date: date)
    }

    func leagueTransfers(req: Request) async throws -> [LeagueTransfer] {
        guard let league = req.parameters.get("leagueID", as: UUID.self) else {
            throw Abort(.badRequest)
        }
        let seasons = try await Season.query(on: req.db).filter(\.$league.$id == league).all()
        let current = try await Team.query(on: req.db).filter(\.$league.$id == league).all(\.$id)
        var members: [Date: Set<UUID>] = [:]
        for season in seasons {
            guard let start = season.startDate, let rows = season.table?.table, !rows.isEmpty else { continue }
            members[TransferCalendar.season(containing: start).start, default: []].formUnion(rows.map(\.id))
        }
        let teams = Set(current.compactMap { $0 })
        let candidates = Array(members.values.reduce(teams) { $0.union($1) })
        let ids = Set(seasons.compactMap(\.id))
        guard !candidates.isEmpty || !ids.isEmpty else { return [] }
        let query = Transfer.query(on: req.db).filter(\.$status == .angenommen)
            .filter(\.$revokedAt == nil)
            .group(.or) { group in
                if !ids.isEmpty { group.filter(\.$seasonID ~~ Array(ids)) }
                if !candidates.isEmpty {
                    group.filter(\.$origin ~~ candidates)
                    group.filter(\.$team ~~ candidates)
                }
            }
        let period = TransferCalendar.season(containing: Date())
        if req.query[String.self, at: "scope"] != "alltime" {
            filterTransfers(query, in: period)
        }
        let moves = try await query.all()
        return try moves.compactMap { move -> LeagueTransfer? in
            let date = move.completedAt ?? move.created
            let year = date.map { TransferCalendar.season(containing: $0).start }
            let clubs = year.flatMap { members[$0] } ?? teams
            // The recorded season belongs to the destination. Check departures independently.
            let arrival = move.seasonID.map(ids.contains) ?? clubs.contains(move.team)
            guard arrival || move.origin.map(clubs.contains) == true else { return nil }
            return try publicTransfer(move)
        }.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    func indexTransfers(req: Request) async throws -> Page<Transfer> {
        let pageRequest = try req.query.decode(PageRequest.self)

        return try await Transfer.query(on: req.db)
            .sort(\.$created, .descending)
            .paginate(pageRequest)
    }

    // MARK: - GET /app/transfer/:id
    func getTransferByID(req: Request) async throws -> Transfer {
        guard let id = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid transfer ID.")
        }

        guard let transfer = try await Transfer.find(id, on: req.db) else {
            throw Abort(.notFound, reason: "Transfer not found.")
        }

        try await authorize(transfer: transfer, req: req)

        return transfer
    }

    private func authorize(transfer: Transfer, req: Request) async throws {
        let user = try req.auth.require(User.self)
        if user.type == .admin { return }

        let userID = try user.requireID()
        let candidateIDs = [transfer.team, transfer.origin].compactMap { $0 }
        let ownsParticipant = try await Team.query(on: req.db)
            .filter(\.$id ~~ candidateIDs)
            .filter(\.$user.$id == userID)
            .count() > 0
        guard ownsParticipant else {
            throw Abort(.forbidden, reason: "This transfer does not belong to your account.")
        }
    }

    // MARK: - POST /app/transfer/create
    func createTransfer(req: Request) async throws -> Transfer {
        let dto = try req.content.decode(TransferRequest.self)
        return try await SeasonTransfers.request(playerID: dto.player, targetID: dto.team, req: req)
    }

    func createRecruitmentTransfer(req: Request) async throws -> Transfer {
        let dto = try req.content.decode(TransferRequest.self)
        return try await SeasonTransfers.request(playerID: dto.player, targetID: dto.team, req: req, includeDeparted: PlayerTransferRollout.enabled)
    }

    func rejectTransfer(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("id", as: UUID.self)
        _ = try await SeasonTransfers.respond(id: id, accept: false, req: req)
        return .ok
    }

    func withdrawTransfer(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("id", as: UUID.self)
        try await SeasonTransfers.withdraw(id: id, req: req)
        return .noContent
    }

    func confirmTransfer(req: Request) async throws -> Player.Public {
        let id = try req.parameters.require("id", as: UUID.self)
        let transfer = try await SeasonTransfers.respond(id: id, accept: true, req: req)
        guard let player = try await Player.find(transfer.player, on: req.db) else { throw Abort(.notFound) }
        return player.asPublic()
    }

    // MARK: - GET /app/transfer/team/:teamID
    func getTransfersByTeam(req: Request) async throws -> [Transfer] {
        guard let teamID = req.parameters.get("teamID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid team ID.")
        }
        _ = try await ApplicationAccess.requireTeam(teamID, req: req)

        return try await Transfer.query(on: req.db)
            .filter(\.$team == teamID)
            .all()
    }

    func getTeamTransferHistory(req: Request) async throws -> [TeamTransferHistoryEntry] {
        let transfers = try await getTransfersByTeam(req: req)
        let seasonIDs = Set(transfers.compactMap(\.seasonID))
        var names: [UUID: String] = [:]
        if !seasonIDs.isEmpty {
            let seasons = try await Season.query(on: req.db).filter(\.$id ~~ Array(seasonIDs)).all()
            for season in seasons { names[try season.requireID()] = season.name }
        }
        return transfers.sorted { ($0.created ?? .distantPast) > ($1.created ?? .distantPast) }.map {
            TeamTransferHistoryEntry(transfer: $0, seasonName: $0.seasonID.flatMap { names[$0] })
        }
    }

    // MARK: - GET /app/transfer/player/:playerID
    func getTransfersByPlayer(req: Request) async throws -> [Transfer] {
        guard let playerID = req.parameters.get("playerID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid player ID.")
        }
        _ = try await ApplicationAccess.requirePlayer(playerID, req: req)

        return try await Transfer.query(on: req.db)
            .filter(\.$player == playerID)
            .all()
    }

    // MARK: - GET /app/transfer/options/:teamID
    func getTransfersOptions(req: Request) async throws -> [TransferPlayerOption] {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(teamID, req: req)
        let players = try await SeasonTransfers.options(for: team, on: req.db)
        return transferPlayerOptions(players)
    }

    func getTransferOptionsPage(req: Request) async throws -> TransferOptionsPage {
        try await transferOptionsPage(req: req, includeDeparted: false)
    }

    func getRecruitmentOptionsPage(req: Request) async throws -> TransferOptionsPage {
        try await transferOptionsPage(req: req, includeDeparted: PlayerTransferRollout.enabled)
    }

    func getRecruitmentNationalities(req: Request) async throws -> [String] {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        _ = try await ApplicationAccess.requireTeam(teamID, req: req)
        let values = try await Player.query(on: req.db)
            .filter(\.$frozenHistoryTargetID == nil)
            .filter(\.$eligibility ~~ [.Spielberechtigt, .Gesperrt])
            .all(\.$nationality)
        return Set(values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }).sorted()
    }

    private func transferOptionsPage(req: Request, includeDeparted: Bool) async throws -> TransferOptionsPage {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(teamID, req: req)
        let query = try req.query.decode(TransferOptionsQuery.self)
        let search = (query.search ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let size = SeasonTransfers.optionsPageSize
        guard search.count <= 100, (query.nationality?.count ?? 0) <= 100, (query.afterName == nil) == (query.afterID == nil) else {
            throw Abort(.badRequest, reason: "Ungültige Suchanfrage.")
        }

        let after: SeasonTransfers.OptionsCursor?
        if let name = query.afterName, let id = query.afterID {
            after = .init(name: name, id: id)
        } else {
            after = nil
        }
        if let minimum = query.minimumGoals, minimum < 1 { throw Abort(.badRequest) }
        if let minimum = query.minimumAppearances, minimum < 1 { throw Abort(.badRequest) }
        let needsAppearances = query.sort == .appearances || query.minimumAppearances != nil
        let appearances = needsAppearances ? try await SeasonTransfers.lineupAppearances(leagueID: query.leagueID, on: req.db) : nil
        let needsGoals = query.sort == .goals || query.minimumGoals != nil
        let goals = needsGoals ? try await SeasonTransfers.allTimeGoals(leagueID: query.leagueID, on: req.db) : nil
        let players = try await SeasonTransfers.options(
            for: team, after: after, limit: size + 1, search: search, includeDeparted: includeDeparted,
            leagueID: query.leagueID, withoutTeam: query.withoutTeam, eligibility: query.eligibility,
            nationality: query.nationality, sort: query.sort ?? .name, goals: goals ?? [:],
            minimumGoals: query.minimumGoals, appearances: appearances ?? [:],
            minimumAppearances: query.minimumAppearances, on: req.db
        )
        let items = Array(players.prefix(size))
        let next: SeasonTransfers.OptionsCursor?
        if players.count > size, let last = items.last {
            next = .init(name: last.name, id: try last.requireID())
        } else {
            next = nil
        }
        return TransferOptionsPage(items: transferPlayerOptions(items, goals: goals, appearances: appearances), next: next, supportsFilters: true, supportsMarketSort: true)
    }

    private func transferPlayerOptions(_ players: [Player], goals: [UUID: Int]? = nil, appearances: [UUID: Int]? = nil) -> [TransferPlayerOption] {
        players.map {
            TransferPlayerOption(
                id: $0.id,
                sid: $0.sid,
                image: $0.image,
                name: $0.name,
                number: $0.number,
                team: $0.$team.id,
                nationality: $0.nationality,
                position: $0.position,
                eligibility: $0.eligibility,
                status: $0.status,
                isCaptain: $0.isCaptain,
                goals: $0.id.flatMap { goals?[$0, default: 0] },
                appearances: $0.id.flatMap { appearances?[$0, default: 0] }
            )
        }
    }
    
    // MARK: - GET /app/transfer/isOpen
    func isTransferMarketOpen(req: Request) async throws -> Bool {
        try await SeasonTransfers.isOpen(on: req.db)
    }

    func isTeamTransferWindowOpen(req: Request) async throws -> Bool {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(teamID, req: req)
        return try await SeasonTransfers.canRecruit(for: team, on: req.db)
    }

}
