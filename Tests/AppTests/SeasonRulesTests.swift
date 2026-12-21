@testable import App
import Fluent
import FluentMongoDriver
import XCTVapor

final class SeasonRulesTests: XCTestCase {
    func testFourConsecutiveAppearancesTriggerSuspension() {
        XCTAssertTrue(YellowCardSuspension.triggersSuspension(previousAppearances: [true, true, true]))
        XCTAssertFalse(YellowCardSuspension.triggersSuspension(previousAppearances: [true, false, true, true]))
        XCTAssertFalse(YellowCardSuspension.triggersSuspension(previousAppearances: [true, true]))
        XCTAssertFalse(YellowCardSuspension.triggersSuspension(previousAppearances: []))
    }

    func testTransferSeasonUsesViennaJuneBoundary() throws {
        let player = UUID()
        let formatter = ISO8601DateFormatter()
        let may = try XCTUnwrap(formatter.date(from: "2026-05-31T21:59:59Z"))
        let june = try XCTUnwrap(formatter.date(from: "2026-05-31T22:00:00Z"))
        let january = try XCTUnwrap(formatter.date(from: "2026-12-31T23:00:00Z"))
        XCTAssertEqual(TransferSeasonClaim.key(playerID: player, date: may), "season:2025:\(player)")
        XCTAssertEqual(TransferSeasonClaim.key(playerID: player, date: june), "season:2026:\(player)")
        XCTAssertEqual(TransferSeasonClaim.key(playerID: player, date: january), "season:2026:\(player)")
        XCTAssertEqual(TransferCalendar.season(containing: may).end, june)
    }

    func testMongoTransferAndSuspensionLifecycleAcrossSeasons() async throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT"), UInt16(port) != nil else {
            throw XCTSkip("Set SEASON_TEST_MONGO_PORT to an isolated local MongoDB replica set.")
        }
        let app = Application(.testing)
        let name = "oekfb_season_test_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(name)"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }

        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.auth.login(User(id: UUID(), userID: "Admin", type: .admin, firstName: "Test",
                            lastName: "Admin", email: "test@example.com", passwordHash: "hash"))
        let league = UUID()
        let origin = makeTeam(leagueID: league, name: "Origin")
        let target = makeTeam(leagueID: league, name: "Target")
        try await origin.create(on: app.db)
        try await target.create(on: app.db)
        let originID = try origin.requireID()
        let targetID = try target.requireID()
        let player = Player(sid: "SID-EXACT-001", image: nil, team_oeid: nil, email: "player@example.com",
                            name: "Test Player", number: "1", birthday: "", teamID: originID,
                            nationality: "", position: "", eligibility: .Spielberechtigt, registerDate: "",
                            identification: nil, status: true)
        player.transferred = true
        try await player.create(on: app.db)
        let playerID = try player.requireID()
        let first = Season(leagueId: league, name: "First", details: 1, primary: true)
        let second = Season(leagueId: league, name: "Second", details: 1, primary: false)
        try await first.create(on: app.db)
        try await second.create(on: app.db)
        try await SeasonTransferRulesMigration().prepare(on: app.db)
        try await AdminTransferOverrideMigration().prepare(on: app.db)
        let settings = TransferSettings(isTransferOpen: false, fromDate: "", to: "", name: nil,
                                        created: nil, minAppVersion: "")
        try await settings.create(on: app.db)
        try await TransferCalendarMigration().prepare(on: app.db)

        try await SeasonTransfers.setOpen(true, on: app.db)
        let anotherLeague = UUID()
        let closedTeam = makeTeam(leagueID: anotherLeague, name: "Closed league")
        let closedSeason = Season(leagueId: anotherLeague, name: "Closed", details: 1, primary: true)
        try await closedTeam.create(on: app.db)
        try await closedSeason.create(on: app.db)
        let controller = AppController(path: "app")
        req.parameters.set("teamID", to: try target.requireID().uuidString)
        let targetIsOpen = try await controller.isTeamTransferWindowOpen(req: req)
        XCTAssertTrue(targetIsOpen)
        req.parameters.set("teamID", to: try closedTeam.requireID().uuidString)
        let otherIsOpen = try await controller.isTeamTransferWindowOpen(req: req)
        XCTAssertTrue(otherIsOpen)

        // Newly registered teams may have a league with no primary season at all.
        closedSeason.primary = false
        try await closedSeason.update(on: app.db)
        let newTeamIsOpen = try await controller.isTeamTransferWindowOpen(req: req)
        XCTAssertTrue(newTeamIsOpen)
        let newTeamPage = try await controller.getTransferOptionsPage(req: req)
        XCTAssertTrue(newTeamPage.items.contains { $0.id == playerID })
        try req.query.encode(["search": "sid-exact"])
        let newTeamSearch = try await controller.getTransferOptionsPage(req: req)
        XCTAssertEqual(newTeamSearch.items.map(\.id), [playerID])
        let withoutSeason = try await SeasonTransfers.create(
            playerID: playerID, targetID: closedTeam.requireID(), req: req
        )
        XCTAssertNil(withoutSeason.seasonID)
        try await SeasonTransfers.withdraw(id: withoutSeason.requireID(), req: req)

        let secondBefore = try await Season.find(second.id, on: app.db)
        XCTAssertNil(secondBefore?.transferOpen)
        let outcomes = await withTaskGroup(of: Transfer?.self, returning: [Transfer].self) { group in
            for _ in 0..<2 {
                group.addTask { try? await SeasonTransfers.create(playerID: playerID, targetID: targetID, req: req) }
            }
            var created: [Transfer] = []
            for await outcome in group {
                if let outcome { created.append(outcome) }
            }
            return created
        }
        XCTAssertEqual(outcomes.count, 1)
        let pending = try XCTUnwrap(outcomes.first)
        XCTAssertEqual(pending.seasonID, first.id)
        let requester = User(id: UUID(), userID: "Team", type: .team, firstName: "Test",
                             lastName: "Team", email: "team@example.com", passwordHash: "hash")
        req.auth.login(requester)
        do {
            try await SeasonTransfers.withdraw(id: pending.requireID(), req: req)
            XCTFail("Only the requesting team can withdraw this transfer.")
        } catch let error as Abort {
            XCTAssertEqual(error.status, .forbidden)
        }

        target.$user.id = requester.id
        try await target.update(on: app.db)
        try await SeasonTransfers.withdraw(id: pending.requireID(), req: req)
        let withdrawn = try await Transfer.find(pending.id, on: app.db)
        XCTAssertEqual(withdrawn?.withdrawn, true)
        XCTAssertEqual(withdrawn?.status, .abgelehnt)

        let retry = try await SeasonTransfers.create(playerID: playerID, targetID: targetID, req: req)
        _ = try await SeasonTransfers.respond(id: retry.requireID(), accept: true, req: req, fromEmail: true)
        req.parameters.set("teamID", to: try target.requireID().uuidString)
        let history = try await controller.getTeamTransferHistory(req: req)
        XCTAssertEqual(history.count, 2)
        XCTAssertTrue(history.allSatisfy { $0.seasonName == first.name })

        let used = try await SeasonTransfers.options(for: origin, on: app.db)
        XCTAssertTrue(used.isEmpty)
        let moved = try await Player.find(playerID, on: app.db)
        XCTAssertEqual(moved?.$team.id, targetID)

        let lineup = Blankett(name: "Target", dress: nil, logo: nil, players: [
            PlayerOverview(id: playerID, sid: player.sid, name: player.name, number: 1)
        ])
        let now = Date()
        for day in 1...4 {
            let game = Match(details: MatchDetails(gameday: day, date: now.addingTimeInterval(Double(day - 4) * 86_400)),
                             homeTeamId: targetID, awayTeamId: originID, homeBlanket: lineup, awayBlanket: nil,
                             score: Score(home: 0, away: 0), status: .completed, seasonId: first.id)
            try await game.create(on: app.db)
            let card = CardRequest(playerId: playerID, teamId: targetID, minute: 10, name: nil, image: nil, number: nil)
            _ = try await YellowCardSuspension.record(matchID: game.requireID(), card: card, req: req)
            let updated = try await Player.find(playerID, on: app.db)
            XCTAssertEqual(updated?.eligibility, day == 4 ? .Gesperrt : .Spielberechtigt)
        }

        let suspended = try await Player.find(playerID, on: app.db)
        XCTAssertEqual(suspended?.yellowCardSuspensionSeasonID, first.id)
        let upcoming = Match(details: MatchDetails(gameday: 5, date: now), homeTeamId: targetID,
                             awayTeamId: originID, homeBlanket: lineup, awayBlanket: nil,
                             score: Score(home: 0, away: 0), status: .pending, seasonId: first.id)
        do {
            try await YellowCardSuspension.validateLineup(for: upcoming, on: app.db)
            XCTFail("Expected an active suspension to block this lineup.")
        } catch let error as Abort {
            XCTAssertEqual(error.status, .forbidden)
        }
        upcoming.$season.id = second.id
        do {
            try await YellowCardSuspension.validateLineup(for: upcoming, on: app.db)
            XCTFail("Changing the season does not end an active disciplinary suspension.")
        } catch let error as Abort {
            XCTAssertEqual(error.status, .forbidden)
        }

        first.primary = false
        second.primary = true
        try await first.update(on: app.db)
        try await second.update(on: app.db)
        let newlyOpen = try await SeasonTransfers.isOpen(on: app.db)
        XCTAssertTrue(newlyOpen)
        let eligible = try await SeasonTransfers.options(for: origin, on: app.db)
        XCTAssertTrue(eligible.isEmpty)
        origin.$user.id = requester.id
        try await origin.update(on: app.db)

        let crossLeaguePlayer = Player(sid: "CROSS", image: nil, team_oeid: nil, email: nil,
                                       name: "Cross-League Player", number: "2", birthday: "", teamID: originID,
                                       nationality: "", position: "", eligibility: .Gesperrt, registerDate: "",
                                       identification: nil, status: true)
        try await crossLeaguePlayer.create(on: app.db)
        let crossLeaguePlayerID = try crossLeaguePlayer.requireID()
        closedTeam.$user.id = requester.id
        closedTeam.$league.id = nil
        try await closedTeam.update(on: app.db)
        let crossLeagueTargetID = try closedTeam.requireID()

        let recentPlayer = Player(sid: "RECENT", image: nil, team_oeid: nil, email: nil,
                                  name: "Recent Player", number: "3", birthday: "", teamID: originID,
                                  nationality: "", position: "", eligibility: .Spielberechtigt, registerDate: "",
                                  identification: nil, status: true)
        try await recentPlayer.create(on: app.db)
        let recentPlayerID = try recentPlayer.requireID()
        let recentLineup = Blankett(name: "Origin", dress: nil, logo: nil, players: [
            PlayerOverview(id: recentPlayerID, sid: recentPlayer.sid, name: recentPlayer.name, number: 3)
        ])
        let recentMatch = Match(details: MatchDetails(gameday: 6, date: now), homeTeamId: originID,
                                awayTeamId: targetID, homeBlanket: recentLineup, awayBlanket: nil,
                                score: Score(home: 0, away: 0), status: .completed, seasonId: second.id)
        try await recentMatch.create(on: app.db)

        try await SeasonTransfers.setOpen(false, on: app.db)
        let crossLeagueOptions = try await SeasonTransfers.options(for: closedTeam, on: app.db)
        XCTAssertTrue(crossLeagueOptions.contains { $0.id == crossLeaguePlayerID })
        XCTAssertFalse(crossLeagueOptions.contains { $0.id == recentPlayerID })
        do {
            _ = try await SeasonTransfers.create(playerID: recentPlayerID, targetID: crossLeagueTargetID, req: req)
            XCTFail("An active player cannot be requested outside the transfer window.")
        } catch let error as Abort {
            XCTAssertEqual(error.status, .forbidden)
        }
        let crossLeagueTransfer = try await SeasonTransfers.create(
            playerID: crossLeaguePlayerID, targetID: crossLeagueTargetID, req: req
        )
        XCTAssertNil(crossLeagueTransfer.seasonID)
        let pendingOptions = try await SeasonTransfers.options(for: target, on: app.db)
        XCTAssertFalse(pendingOptions.contains { $0.id == crossLeaguePlayerID })

        do {
            _ = try await SeasonTransfers.respond(id: crossLeagueTransfer.requireID(), accept: true, req: req)
            XCTFail("Only the player or an ÖKFB administrator can confirm the transfer.")
        } catch let error as Abort {
            XCTAssertEqual(error.status, .forbidden)
        }
        try await SeasonTransfers.setOpen(true, on: app.db)
        let completed = try await SeasonTransfers.respond(
            id: crossLeagueTransfer.requireID(), accept: true, req: req, fromEmail: true
        )
        XCTAssertNotNil(completed.completedAt)
        let transferredPlayer = try await Player.find(crossLeaguePlayerID, on: app.db)
        XCTAssertEqual(transferredPlayer?.$team.id, crossLeagueTargetID)
        let afterTransfer = try await SeasonTransfers.options(for: origin, on: app.db)
        XCTAssertFalse(afterTransfer.contains { $0.id == crossLeaguePlayerID })
        do {
            _ = try await SeasonTransfers.create(playerID: crossLeaguePlayerID, targetID: originID, req: req)
            XCTFail("Changing teams or leagues cannot reset the player's transfer allowance.")
        } catch let error as Abort {
            XCTAssertEqual(error.status, .conflict)
        }
        let revoked = try await SeasonTransfers.respond(
            id: crossLeagueTransfer.requireID(), accept: false, req: req, fromEmail: true
        )
        XCTAssertNotNil(revoked.revokedAt)
        let restored = try await Player.find(crossLeaguePlayerID, on: app.db)
        XCTAssertEqual(restored?.$team.id, originID)
        let replacement = try await SeasonTransfers.create(playerID: crossLeaguePlayerID, targetID: crossLeagueTargetID, req: req)
        _ = try await SeasonTransfers.respond(id: replacement.requireID(), accept: true, req: req, fromEmail: true)

        second.primary = false
        try await second.update(on: app.db)
        let third = Season(leagueId: league, name: "Third", details: 1, primary: true)
        third.transferOpen = true
        try await third.create(on: app.db)
        let afterSeasonChange = try await SeasonTransfers.options(for: origin, on: app.db)
        XCTAssertFalse(afterSeasonChange.contains { $0.id == playerID })

        let additionalPlayers = (0..<205).map { index in
            Player(sid: "PAGE-\(index)", image: nil, team_oeid: nil, email: nil,
                   name: String(format: "Player [League] %03d", index), number: "", birthday: "",
                   teamID: targetID, nationality: "", position: "", eligibility: .Spielberechtigt,
                   registerDate: "", identification: nil, status: true)
        }
        try await additionalPlayers.create(on: app.db)
        let legacyOptions = try await SeasonTransfers.options(for: origin, on: app.db)
        XCTAssertEqual(legacyOptions.count, 200)

        req.parameters.set("teamID", to: originID.uuidString)
        try req.query.encode(["search": "[league]"])
        let firstPage = try await controller.getTransferOptionsPage(req: req)
        XCTAssertEqual(firstPage.items.count, 50)
        XCTAssertEqual(firstPage.items.first?.name, "Player [League] 000")
        let cursor = try XCTUnwrap(firstPage.next)
        XCTAssertEqual(cursor.name, "Player [League] 049")

        // A request removes a player from the first page while the team is browsing.
        _ = try await SeasonTransfers.create(playerID: additionalPlayers[0].requireID(), targetID: originID, req: req)
        var page = firstPage
        var followingNames: [String] = []
        while let next = page.next {
            try req.query.encode(["search": "[league]", "afterName": next.name, "afterID": next.id.uuidString])
            page = try await controller.getTransferOptionsPage(req: req)
            followingNames.append(contentsOf: page.items.map(\.name))
        }
        XCTAssertEqual(followingNames, (50..<205).map { String(format: "Player [League] %03d", $0) })
    }

    func testAdminOverrideRecordsCompletedTransferAndSupersedesPendingRequest() async throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT"), UInt16(port) != nil else {
            throw XCTSkip("Set SEASON_TEST_MONGO_PORT to an isolated local MongoDB replica set.")
        }
        let app = Application(.testing)
        let databaseName = "oekfb_override_test_\(UUID().uuidString)"
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(databaseName)"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }

        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.auth.login(User(id: UUID(), userID: "Admin", type: .admin, firstName: "Test",
                            lastName: "Admin", email: "test@example.com", passwordHash: "hash"))
        let leagueID = UUID()
        let origin = makeTeam(leagueID: leagueID, name: "Origin")
        let target = makeTeam(leagueID: leagueID, name: "Target")
        try await origin.create(on: app.db)
        try await target.create(on: app.db)
        let originID = try origin.requireID()
        let targetID = try target.requireID()
        let primary = Season(leagueId: leagueID, name: "Primary", details: 1, primary: true)
        try await primary.create(on: app.db)
        try await SeasonTransferRulesMigration().prepare(on: app.db)
        try await AdminTransferOverrideMigration().prepare(on: app.db)
        try await SeasonTransfers.setOpen(true, on: app.db)
        let player = Player(sid: "OVERRIDE", image: nil, team_oeid: nil, email: nil,
                            name: "Test Player", number: "1", birthday: "", teamID: originID,
                            nationality: "", position: "", eligibility: .Spielberechtigt, registerDate: "",
                            identification: nil, status: true)
        try await player.create(on: app.db)
        let playerID = try player.requireID()
        let legacyPlayer = Player(sid: "LEGACY", image: nil, team_oeid: nil, email: nil,
                                  name: "Legacy Player", number: "2", birthday: "", teamID: originID,
                                  nationality: "", position: "", eligibility: .Spielberechtigt, registerDate: "",
                                  identification: nil, status: true)
        try await legacyPlayer.create(on: app.db)
        let legacyID = try legacyPlayer.requireID()
        let legacyTransfer = Transfer(team: originID, player: legacyID, status: .angenommen,
                                      playerName: legacyPlayer.name, playerImage: "", teamName: origin.teamName,
                                      teamImage: "", origin: targetID)
        try await legacyTransfer.create(on: app.db)
        try await TransferCalendarMigration().prepare(on: app.db)
        let previousSeasonTransfer = Transfer(team: originID, player: playerID, status: .angenommen,
                                              playerName: player.name, playerImage: "", teamName: origin.teamName,
                                              teamImage: "", origin: targetID)
        previousSeasonTransfer.completedAt = TransferCalendar.season(containing: Date()).start.addingTimeInterval(-1)
        try await previousSeasonTransfer.create(on: app.db)
        let optionsBeforeOverride = try await SeasonTransfers.options(for: target, on: app.db)
        XCTAssertEqual(optionsBeforeOverride.compactMap(\.id), [playerID])

        let pending = try await SeasonTransfers.create(playerID: playerID, targetID: targetID, req: req)
        let override = try await SeasonTransfers.create(playerID: playerID, targetID: targetID, req: req, admin: true)
        XCTAssertEqual(override.adminOverride, true)
        XCTAssertEqual(override.seasonID, primary.id)
        let superseded = try await Transfer.find(pending.requireID(), on: app.db)
        XCTAssertEqual(superseded?.status, .abgelaufen)
        let eligibleAfterOverride = try await SeasonTransfers.options(for: origin, on: app.db)
        XCTAssertTrue(eligibleAfterOverride.isEmpty)
        XCTAssertNotNil(override.completedAt)
    }

    private func makeTeam(leagueID: UUID, name: String) -> Team {
        Team(sid: name, userId: nil, leagueId: leagueID, leagueCode: nil, points: 0,
             coverimg: "", logo: "", teamName: name, foundationYear: nil, membershipSince: nil,
             averageAge: nil, coach: nil, trikot: Trikot(home: "", away: ""),
             usremail: nil, usrpass: nil, usrtel: nil)
    }

}
