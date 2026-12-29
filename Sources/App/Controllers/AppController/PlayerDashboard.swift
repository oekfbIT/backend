import Vapor
import Fluent
import MongoKitten

extension PlayerAccounts {
    struct Club: Content {
        let id: UUID
        let name: String
        let shortName: String?
        let logo: String
        init(_ team: Team) throws {
            id = try team.requireID()
            name = team.teamName
            shortName = team.shortName
            logo = team.logo
        }
    }
    struct Fixture: Content {
        let id: UUID
        let date: Date
        let location: String?
        let home: Club
        let away: Club
        let number: Int?
        let taken: [Int]
        let restriction: String?
    }
    enum HealthStatus: String, Codable { case healthy, injured, away }
    struct HealthUpdate: Content { let status: HealthStatus }

    @Sendable static func updateHealth(_ req: Request) async throws -> HTTPStatus {
        let (_, player) = try await owner(req)
        let id = try player.requireID().uuidString
        let input = try req.content.decode(HealthUpdate.self)
        let profiles = try DisciplineService(db: req.db).collection("player_private_profiles")
        let fields: Document = ["health": input.status.rawValue]
        try MongoCommentaryStore.check(try await profiles.upsert(["$set": fields], where: ["_id": id]).get())
        return .noContent
    }

    struct Dashboard: Content {
        var birthDate: String?
        let health: HealthStatus?
        let seasonTransferUsed: Bool
        let transferable: Bool
        let id: UUID
        let name: String
        let image: String?
        let position: String
        let number: String
        let team: Club?
        let memberships: [Membership]
        let stats: PlayerStats
        let fixture: Fixture?
        let teamChatEnabled: Bool
        let teamChatUnread: Int
        let playerTransfersEnabled: Bool
        let transferWindowOpen: Bool
        let onTransferMarket: Bool
        let transfers: [Transfer]
        let departures: [PlayerDeparture]
        let personalFineBalanceMinor: Int?
        let personalFineBlocked: Bool
    }

    static func validateEntry(_ player: Player, match: Match, date: Date, db: Database) async throws {
        guard player.bank != true, player.eligibility == .Spielberechtigt else {
            throw Abort(.forbidden, reason: "Du bist für die Aufstellung nicht freigegeben.")
        }
        try YellowCardSuspension.requireEligible(player, for: match, at: date)
        try await DisciplinarySuspensions(db: db).requireEligible([player.requireID()], for: match, at: date)
    }

    @Sendable static func dashboard(_ req: Request) async throws -> Dashboard {
        let (user, player) = try await owner(req)
        let id = try player.requireID()
        let memberships = try await memberships(player, on: req.db)
        let activeIDs = memberships.isEmpty ? [id] : memberships.filter { !$0.frozen }.map(\.id)
        var chatUnread = 0
        if TeamChat.enabled, let teamID = player.$team.id {
            if let member = try? await TeamChat.sharedPlayerMember(player, teamID: teamID, userID: user.requireID().uuidString, req: req) {
                chatUnread = (try? await TeamChat.unread(member, req: req)) ?? 0
            }
        }
        var club: Club?
        var fixture: Fixture?
        if let team = try await player.$team.get(on: req.db) {
            club = try Club(team)
            if let match = try await DisciplinarySuspensions(db: req.db).nextFixture(for: team.requireID()),
               let date = match.details.date {
                let home = try await match.$homeTeam.get(on: req.db)
                let away = try await match.$awayTeam.get(on: req.db)
                let roster = (home.id == team.id ? match.homeBlanket : match.awayBlanket)?.players ?? []
                let number = roster.first { $0.id == id }?.number
                var restriction: String?
                do { try await validateEntry(player, match: match, date: date, db: req.db) }
                catch let error as Abort where error.status == .forbidden { restriction = error.reason }
                if try await !TeamChat.selfManagedLineup(team.requireID(), req: req) {
                    restriction = "Die Mannschaftsleitung verwaltet die Aufstellung."
                }
                if number == nil && roster.count >= 12 { restriction = "Die Aufstellung ist voll." }
                fixture = try Fixture(id: match.requireID(), date: date, location: match.details.location,
                    home: Club(home), away: Club(away), number: number,
                    taken: roster.filter { $0.id != id }.map(\.number), restriction: restriction)
            }
        }
        let wallet = PlayerDebtWallet(db: req.db)
        let pending = try await wallet.hasPendingPersonalFine(for: id)
        let balance = try await wallet.state(for: id).balance
        let windowOpen = try await SeasonTransfers.isOpen(on: req.db)
        let transfer = try await SeasonTransfers.profileStatus(for: player, windowOpen: windowOpen, on: req.db)
        let profile = try await DisciplineService(db: req.db).collection("player_private_profiles")
            .findOne(["_id": id.uuidString]).get()
        let health = (profile?["health"] as? String).flatMap(HealthStatus.init(rawValue:))
        return try await Dashboard(birthDate: player.birthday, health: health, seasonTransferUsed: transfer.used, transferable: transfer.transferable,
            id: id, name: player.name, image: player.image, position: player.position,
            number: player.number, team: club, memberships: memberships, stats: player.getStats(on: req.db).get(), fixture: fixture,
            teamChatEnabled: TeamChat.enabled, teamChatUnread: chatUnread, playerTransfersEnabled: PlayerTransferRollout.enabled, transferWindowOpen: windowOpen, onTransferMarket: player.$team.id == nil && (player.lastDepartureID != nil || player.poolRegistration == true),
            transfers: Transfer.query(on: req.db).filter(\.$player ~~ activeIDs).sort(\.$created, .descending).all(),
            departures: PlayerDeparture.query(on: req.db).filter(\.$playerID == id).sort(\.$departedAt, .descending).all(),
            personalFineBalanceMinor: balance < 0 ? balance : nil, personalFineBlocked: balance < 0 || pending)
    }

    struct Jersey: Content { let number: Int }
    @Sendable static func setNumber(_ req: Request) async throws -> HTTPStatus {
        try await edit(req, number: req.content.decode(Jersey.self).number)
    }
    @Sendable static func withdraw(_ req: Request) async throws -> HTTPStatus {
        try await edit(req, number: nil)
    }

    static func edit(_ req: Request, number: Int?, joinOnly: Bool = false) async throws -> HTTPStatus {
        let player: Player
        if let team = req.parameters.get("teamId", as: UUID.self) {
            player = try await teamPlayer(req, teamID: team)
        } else {
            player = try await owner(req).1
        }
        let id = try player.requireID()
        let matchID = try req.parameters.require("id", as: UUID.self)
        let store = DisciplineService(db: req.db)
        let conflict = Abort(.conflict, reason: "Spiel oder Aufstellung geändert. Bitte aktualisieren.")
        // Compare the original BSON side on write so simultaneous edits cannot overwrite teammates.
        guard !player.isFrozen, let teamID = player.$team.id,
              let snapshot = try await store.collection(Match.schema).findOne(["_id": matchID.uuidString]).get(),
              let match = try await DisciplinarySuspensions(db: req.db).nextFixture(for: teamID),
              match.id == matchID, let date = match.details.date, date > Date(),
              let team = try await Team.find(teamID, on: req.db) else { throw conflict }
        guard try await TeamChat.selfManagedLineup(teamID, req: req) else {
            throw Abort(.forbidden, reason: "Die Mannschaftsleitung hat die Selbstaufstellung nicht freigegeben.")
        }
        let home = match.$homeTeam.id == teamID
        let side = home ? "homeBlanket" : "awayBlanket"
        var sheet = (home ? match.homeBlanket : match.awayBlanket) ??
            Blankett(name: team.teamName, dress: home ? team.trikot.home : team.trikot.away, logo: team.logo, players: [])
        let index = sheet.players.firstIndex { $0.id == id }
        if joinOnly && index != nil { return .noContent }
        let takenNumbers = Set(sheet.players.filter { $0.id != id }.map(\.number))
        var selectedNumber = number
        if joinOnly {
            let preferred = Int(player.number)
            selectedNumber = preferred.flatMap { (1...99).contains($0) && !takenNumbers.contains($0) ? $0 : nil }
                ?? (1...99).first { !takenNumbers.contains($0) }
        }
        if let number = selectedNumber {
            guard (1...99).contains(number) else { throw Abort(.badRequest, reason: "Nummer von 1 bis 99 eingeben.") }
            try await validateEntry(player, match: match, date: date, db: req.db)
            guard !sheet.players.contains(where: { $0.id != id && $0.number == number }) else {
                throw Abort(.conflict, reason: "Diese Nummer ist bereits vergeben.")
            }
            if let index { sheet.players[index].number = number }
            else {
                guard sheet.players.count < 12 else { throw Abort(.conflict, reason: "Die Aufstellung ist voll.") }
                sheet.players.append(.init(id: id, sid: player.sid, name: player.name, number: number,
                    image: player.image, yellowCard: 0, redYellowCard: 0, redCard: 0))
            }
        } else {
            guard !joinOnly, let index else { throw conflict }
            sheet.players.remove(at: index)
        }
        var filter: Document = ["_id": matchID.uuidString, "status": GameStatus.pending.rawValue,
                                "details.date": ["$gt": Date(), "$eq": date] as Document]
        filter[home ? "homeTeam" : "awayTeam"] = teamID.uuidString
        filter[side] = snapshot[side] ?? Null()
        var fields = Document()
        fields[side] = try BSONEncoder().encode(sheet)
        guard try await store.set(Match.schema, where: filter, changes: ["$set": fields]) else { throw conflict }
        do { try await StatsCacheManager.invalidatePlayerStats(for: [id], on: req.db).get() }
        catch { req.logger.warning("Player lineup cache invalidation failed: \(error)") }
        return .noContent
    }
}
