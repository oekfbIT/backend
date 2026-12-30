@testable import App
import Fluent
import FluentMongoDriver
import XCTVapor
import MongoKitten

final class SeasonRulesTests: XCTestCase {
    func testMarketNameDirections() {
        let a = UUID(), b = UUID(), c = UUID()
        let names = [(a, "Anna Ziegler"), (b, "Béla"), (c, "Carl von Adler")]
        typealias Sort = SeasonTransfers.MarketSort
        XCTAssertEqual(Sort.firstName.orderedNames(names), [a, b, c])
        XCTAssertEqual(Sort.firstNameDesc.orderedNames(names), [c, b, a])
        XCTAssertEqual(Sort.lastName.orderedNames(names), [c, b, a])
        XCTAssertEqual(Sort.lastNameDesc.orderedNames(names), [a, b, c])
    }

    func testMarketGoalOrderAndTiedPages() throws {
        let ids = (0..<5).map { _ in UUID() }
        let goals = [ids[1]: 3, ids[2]: 3, ids[4]: 9]
        let first = try SeasonTransfers.rankedIDs(ids, goals: goals, after: nil, limit: 2)
        XCTAssertEqual(first, [ids[4], ids[1]])
        let next = try SeasonTransfers.rankedIDs(ids, goals: goals, after: first.last, limit: 3)
        XCTAssertEqual(next, [ids[2], ids[0], ids[3]])
        XCTAssertThrowsError(try SeasonTransfers.rankedIDs(ids, goals: goals, after: UUID(), limit: 2))
    }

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

        let counts = try await SeasonTransfers.lineupAppearances(leagueID: league, on: app.db)
        XCTAssertEqual(counts[playerID], 4)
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
        XCTAssertEqual(transferredPlayer?.bank, false)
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
        XCTAssertEqual(restored?.bank, true)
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
        let transferredPlayer = try await Player.find(playerID, on: app.db)
        XCTAssertEqual(transferredPlayer?.bank, false)
        let superseded = try await Transfer.find(pending.requireID(), on: app.db)
        XCTAssertEqual(superseded?.status, .abgelaufen)
        let eligibleAfterOverride = try await SeasonTransfers.options(for: origin, on: app.db)
        XCTAssertTrue(eligibleAfterOverride.isEmpty)
        XCTAssertNotNil(override.completedAt)
    }

    func testRecruitingAcceptExpiresOtherApplications() async throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT") else { throw XCTSkip("Isolated MongoDB required") }
        let app = Application(.testing)
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/oekfb_recruiting_\(UUID())"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        let oldRollout = Environment.get("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED")
        setenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED", "false", 1)
        defer {
            if let oldRollout { setenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED", oldRollout, 1) }
            else { unsetenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED") }
        }
        let league = UUID()
        try await League(id: league, state: nil, teamcount: 6, code: "REC", name: "Recruiting Test", visibility: true)
            .create(on: app.db)
        let origin = makeTeam(leagueID: league, name: "Old Team")
        let team = makeTeam(leagueID: league, name: "Recruiting Team")
        team.coverimg = "https://example.org/team.jpg"
        let manager = User(id: UUID(), userID: "manager", type: .team, firstName: "Team", lastName: "Manager", email: "manager@example.com", passwordHash: "hash")
        team.$user.id = manager.id
        try await origin.create(on: app.db)
        try await team.create(on: app.db)
        var otherIDs: [UUID] = []
        for index in 1...4 {
            let other = makeTeam(leagueID: league, name: "Other Team \(index)")
            other.$user.id = manager.id
            try await other.create(on: app.db)
            otherIDs.append(try other.requireID())
        }
        let teamID = try team.requireID()
        let player = try Player(sid: "RECRUIT", image: nil, team_oeid: nil, email: nil, name: "Applicant", number: "12",
                                birthday: "", teamID: origin.requireID(), nationality: "", position: "", eligibility: .Spielberechtigt,
                                registerDate: "", identification: nil, status: true)
        try await player.create(on: app.db)
        let playerID = try player.requireID()
        let account = User(id: UUID(), userID: "candidate", type: .player, firstName: "Test", lastName: "Applicant", email: "player@example.com", passwordHash: "hash")
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: playerID,
                                                          fields: ["userId": try account.requireID().uuidString])
        try await SeasonTransferRulesMigration().prepare(on: app.db)
        try await TransferCalendarMigration().prepare(on: app.db)
        try await SeasonTransfers.setOpen(false, on: app.db)
        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.parameters.set("teamId", to: teamID.uuidString)
        req.auth.login(manager)
        try req.content.encode(Recruiting.Profile(open: true, description: "Training am Dienstag"))
        _ = try await Recruiting.save(req)
        req.auth.login(account)
        let market = try await Recruiting.market(req)
        XCTAssertFalse(market.transferOpen)
        XCTAssertFalse(market.applicationsEnabled)
        XCTAssertFalse(market.transferable)
        XCTAssertEqual(market.clubs.count, 6)
        XCTAssertEqual(market.clubs.first { $0.id == teamID.uuidString }?.coverimg, team.coverimg)
        XCTAssertTrue(market.clubs.filter { otherIDs.contains(UUID(uuidString: $0.id)!) }.allSatisfy { $0.coverimg == team.coverimg })
        XCTAssertEqual(market.clubs.filter(\.profile.open).map(\.id), [teamID.uuidString])
        try req.content.encode(Recruiting.Apply(note: "Ich möchte mitspielen."))
        do { _ = try await Recruiting.apply(req); XCTFail("Closed window must block new applications") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        try await SeasonTransfers.setOpen(true, on: app.db)
        let openMarket = try await Recruiting.market(req)
        XCTAssertTrue(openMarket.applicationsEnabled)
        _ = try await Recruiting.apply(req)
        _ = try await Recruiting.apply(req)
        for otherID in otherIDs {
            req.parameters.set("teamId", to: otherID.uuidString)
            req.auth.login(manager)
            try req.content.encode(Recruiting.Profile(open: true))
            _ = try await Recruiting.save(req)
            req.auth.login(account)
            try req.content.encode(Recruiting.Apply(note: nil))
            _ = try await Recruiting.apply(req)
        }
        req.parameters.set("teamId", to: teamID.uuidString)
        let playerHistory = try await Recruiting.market(req)
        XCTAssertEqual(playerHistory.applications.map(\.status), Array(repeating: "pending", count: 5))
        let cancelTeam = try XCTUnwrap(otherIDs.first)
        let toCancel = try XCTUnwrap(playerHistory.applications.first { $0.team == cancelTeam.uuidString })
        req.parameters.set("id", to: toCancel.id)
        _ = try await Recruiting.cancel(req)
        _ = try await Recruiting.cancel(req)
        req.parameters.set("teamId", to: cancelTeam.uuidString)
        _ = try await Recruiting.apply(req)
        req.parameters.set("teamId", to: teamID.uuidString)

        try await SeasonTransfers.setOpen(false, on: app.db)

        req.auth.login(manager)
        let inbox = try await Recruiting.settings(req)
        XCTAssertEqual(inbox.applications.count, 1)
        XCTAssertFalse(inbox.transferOpen)
        XCTAssertFalse(inbox.transfersEnabled)
        req.parameters.set("id", to: try XCTUnwrap(inbox.applications.first?.id))
        do { _ = try await Recruiting.accept(req); XCTFail("Closed window must block acceptance") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        let unchanged = try await Player.find(playerID, on: app.db)
        XCTAssertEqual(unchanged?.$team.id, origin.id)

        try await SeasonTransfers.setOpen(true, on: app.db)
        let openInbox = try await Recruiting.settings(req)
        XCTAssertTrue(openInbox.transfersEnabled)
        _ = try await Recruiting.accept(req)
        _ = try await Recruiting.accept(req)
        let moved = try await Player.find(playerID, on: app.db)
        XCTAssertEqual(moved?.$team.id, teamID)
        XCTAssertEqual(moved?.bank, false)
        let transfers = try await Transfer.query(on: app.db).filter(\.$player == playerID).all()
        XCTAssertEqual(transfers.count, 1)
        XCTAssertEqual(transfers.first?.status, .angenommen)
        let resolved = try await Recruiting.settings(req)
        XCTAssertEqual(resolved.applications.first?.status, "accepted")
        for otherID in otherIDs {
            req.parameters.set("teamId", to: otherID.uuidString)
            let otherInbox = try await Recruiting.settings(req)
            let application = try XCTUnwrap(otherInbox.applications.first { $0.status != "cancelled" })
            XCTAssertEqual(application.status, "expired")
            req.parameters.set("id", to: application.id)
            do { _ = try await Recruiting.accept(req); XCTFail("An expired application cannot be accepted") }
            catch let abort as Abort { XCTAssertEqual(abort.status, .conflict) }
        }
        req.auth.login(account)
        let finalHistory = try await Recruiting.market(req)
        XCTAssertTrue(finalHistory.transferOpen)
        XCTAssertFalse(finalHistory.transferable)
        XCTAssertFalse(finalHistory.applicationsEnabled)
        req.parameters.set("teamId", to: try XCTUnwrap(otherIDs.first).uuidString)
        try req.content.encode(Recruiting.Apply(note: nil))
        do { _ = try await Recruiting.apply(req); XCTFail("A completed transfer must block new applications") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        XCTAssertEqual(finalHistory.applications.filter { $0.status == "accepted" }.count, 1)
        XCTAssertEqual(finalHistory.applications.filter { $0.status == "expired" }.count, 4)
        XCTAssertEqual(finalHistory.applications.first { $0.id == toCancel.id }?.status, "cancelled")
        req.parameters.set("id", to: try XCTUnwrap(finalHistory.applications.first { $0.status == "accepted" }?.id))
        do { _ = try await Recruiting.cancel(req); XCTFail("An accepted application cannot be cancelled") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .conflict) }
    }

    func testDepartedPlayerWaitsForOpenWindowAndCanTransferOnce() async throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT"), UInt16(port) != nil else {
            throw XCTSkip("Set SEASON_TEST_MONGO_PORT to an isolated local MongoDB replica set.")
        }
        let app = Application(.testing)
        let databaseName = "oekfb_departure_test_\(UUID().uuidString)"
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(databaseName)"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.auth.login(User(id: UUID(), userID: "Admin", type: .admin, firstName: "Test", lastName: "Admin", email: "test@example.com", passwordHash: "hash"))
        let leagueID = UUID()
        let origin = makeTeam(leagueID: leagueID, name: "Origin")
        let target = makeTeam(leagueID: leagueID, name: "Target")
        try await origin.create(on: app.db)
        try await target.create(on: app.db)
        let targetID = try target.requireID()
        let player = try Player(sid: "DEPARTED", image: nil, team_oeid: nil, email: nil, name: "Departed Player", number: "1", birthday: "", teamID: origin.requireID(), nationality: "Österreich", position: "", eligibility: .Spielberechtigt, registerDate: "", identification: nil, status: true)
        try await player.create(on: app.db)
        let id = try player.requireID()
        try await SeasonTransferRulesMigration().prepare(on: app.db)
        try await TransferCalendarMigration().prepare(on: app.db)
        try await PlayerDepartureMigration().prepare(on: app.db)
        let upcoming = try Match(details: MatchDetails(gameday: 1, date: Date().addingTimeInterval(3600)), homeTeamId: origin.requireID(), awayTeamId: targetID, homeBlanket: Blankett(name: origin.teamName, dress: nil, logo: nil, players: [PlayerOverview(id: id, sid: player.sid, name: player.name, number: 1)]), awayBlanket: nil, score: Score(home: 0, away: 0), status: .pending, seasonId: nil)
        try await upcoming.create(on: app.db)
        try await SeasonTransfers.setOpen(false, on: app.db)
        let filteredRoster = try await SeasonTransfers.options(for: target, leagueID: leagueID,
            withoutTeam: false, eligibility: .Spielberechtigt, nationality: "Österreich", on: app.db)
        XCTAssertEqual(filteredRoster.compactMap(\.id), [id])
        let otherStatus = try await SeasonTransfers.options(for: target, leagueID: leagueID,
            eligibility: .Gesperrt, on: app.db)
        XCTAssertTrue(otherStatus.isEmpty)
        let otherCountry = try await SeasonTransfers.options(for: target, nationality: "Deutschland", on: app.db)
        XCTAssertTrue(otherCountry.isEmpty)
        let pendingCounts = try await SeasonTransfers.lineupAppearances(leagueID: nil, on: app.db)
        XCTAssertNil(pendingCounts[id])
        let qualified = try await SeasonTransfers.options(for: target, sort: .appearances,
            appearances: [id: 5], minimumAppearances: 5, on: app.db)
        XCTAssertEqual(qualified.compactMap(\.id), [id])
        let belowMinimum = try await SeasonTransfers.options(for: target, sort: .appearances,
            appearances: [id: 4], minimumAppearances: 5, on: app.db)
        XCTAssertTrue(belowMinimum.isEmpty)

        let previousRollout = Environment.get("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED")
        setenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED", "false", 1)
        defer {
            if let previousRollout { setenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED", previousRollout, 1) }
            else { unsetenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED") }
        }
        let uid = UUID()
        let admin = try req.auth.require(User.self)
        req.auth.login(User(id: uid, userID: "Player", type: .player, firstName: "Test", lastName: "Player", email: "player@example.com", passwordHash: "hash"))
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: id, fields: ["userId": uid.uuidString])
        try req.content.encode(PlayerAccounts.DepartureRequest(teamId: origin.requireID(), reason: "Test reason"))
        do {
            _ = try await PlayerAccounts.leaveTeam(req)
            XCTFail("Player departures must be unavailable before rollout")
        } catch let error as Abort { XCTAssertEqual(error.status, .serviceUnavailable) }
        setenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED", "true", 1)
        let originID = try origin.requireID()
        req.parameters.set("teamId", to: originID.uuidString)
        _ = try await TeamChat.status(req)
        _ = try await TeamChat.roster(req)
        _ = try await TeamInventory.access(req)
        func assertPrivateTeamAccessRevoked(_ request: Request) async throws {
            do {
                _ = try await TeamChat.status(request)
                XCTFail("Former members must lose Team Hub and chat authorization")
            } catch let error as Abort { XCTAssertEqual(error.status, .forbidden) }
            do {
                _ = try await TeamChat.roster(request)
                XCTFail("Former members must lose roster access")
            } catch let error as Abort { XCTAssertEqual(error.status, .forbidden) }
            do {
                _ = try await TeamInventory.access(request)
                XCTFail("Former members must lose inventory access")
            } catch let error as Abort { XCTAssertEqual(error.status, .forbidden) }
        }
        let status = try await PlayerAccounts.leaveTeam(req)
        XCTAssertEqual(status, .noContent)
        _ = try await PlayerAccounts.leaveTeam(req)
        try await assertPrivateTeamAccessRevoked(req)

        let removedPlayer = Player(sid: "REMOVED", image: nil, team_oeid: nil, email: nil, name: "Removed Player",
            number: "2", birthday: "", teamID: originID, nationality: "", position: "", eligibility: .Spielberechtigt,
            registerDate: "", identification: nil, status: true)
        try await removedPlayer.create(on: app.db)
        let removedPlayerID = try removedPlayer.requireID()
        let removedUserID = UUID()
        let removedUser = User(id: removedUserID, userID: "Removed", type: .player, firstName: "Test", lastName: "Removed",
            email: "removed@example.com", passwordHash: "hash")
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: removedPlayerID,
            fields: ["userId": removedUserID.uuidString])
        let removedRequest = Request(application: app, on: app.eventLoopGroup.next())
        removedRequest.parameters.set("teamId", to: originID.uuidString)
        removedRequest.auth.login(removedUser)
        _ = try await TeamChat.roster(removedRequest)

        let managerID = UUID()
        origin.$user.id = managerID
        try await origin.update(on: app.db)
        let manager = User(id: managerID, userID: "Manager", type: .team, firstName: "Test", lastName: "Manager",
            email: "manager@example.com", passwordHash: "hash")
        let managerRequest = Request(application: app, on: app.eventLoopGroup.next())
        managerRequest.auth.login(manager)
        managerRequest.parameters.set("teamID", to: originID.uuidString)
        managerRequest.parameters.set("playerID", to: removedPlayerID.uuidString)
        _ = try await ApplicationAccess.requireTeam(originID, req: managerRequest)
        let removedStatus = try await PlayerAccounts.removeTeamPlayer(managerRequest)
        XCTAssertEqual(removedStatus, .noContent)
        try await assertPrivateTeamAccessRevoked(removedRequest)
        let departed = try await Player.find(id, on: app.db)
        XCTAssertNil(departed?.$team.id)
        let fixture = try await Match.find(upcoming.requireID(), on: app.db)
        XCTAssertEqual(fixture?.homeBlanket?.players.count, 0)
        let departures = try await PlayerDeparture.query(on: app.db).filter(\.$playerID == id).all()
        XCTAssertEqual(departures.count, 1)
        XCTAssertEqual(departures.first?.reason, "Test reason")
        XCTAssertEqual(departures.first?.windowOpen, false)
        let playerUser = try req.auth.require(User.self)
        req.auth.login(admin)
        let closedOptions = try await SeasonTransfers.options(for: target, includeDeparted: true, on: app.db)
        XCTAssertFalse(closedOptions.contains { $0.id == id })
        do {
            _ = try await SeasonTransfers.create(playerID: id, targetID: targetID, req: req, includeDeparted: true)
            XCTFail("Departed players must wait for an open window even without recent appearances")
        } catch let error as Abort { XCTAssertEqual(error.status, .forbidden) }
        try await SeasonTransfers.setOpen(true, on: app.db)
        let teamless = try await SeasonTransfers.options(for: target, includeDeparted: true,
            withoutTeam: true, nationality: "Österreich", on: app.db)
        XCTAssertEqual(teamless.compactMap(\.id), [id])
        let assigned = try await SeasonTransfers.options(for: target, includeDeparted: true, withoutTeam: false, on: app.db)
        XCTAssertFalse(assigned.contains { $0.id == id })

        let marketTeam = makeTeam(leagueID: leagueID, name: "ÖKFB Transfermarkt")
        try await marketTeam.create(on: app.db)
        let marketPlayer = Player(sid: "MARKET", image: nil, team_oeid: nil, email: nil, name: "Market Player",
            number: "3", birthday: "", teamID: try marketTeam.requireID(), nationality: "Österreich", position: "",
            eligibility: .Spielberechtigt, registerDate: "", identification: nil, status: true)
        try await marketPlayer.create(on: app.db)
        let marketPlayerID = try marketPlayer.requireID()
        let withPool = try await SeasonTransfers.options(for: target, includeDeparted: true,
            withoutTeam: true, nationality: "Österreich", on: app.db)
        XCTAssertEqual(Set(withPool.compactMap(\.id)), [id, marketPlayerID])
        marketTeam.teamName = "ÖKFB TRANSFER MARKET"
        try await marketTeam.update(on: app.db)
        let englishMarket = try await SeasonTransfers.options(for: target, includeDeparted: true,
            withoutTeam: true, on: app.db)
        XCTAssertTrue(englishMarket.contains { $0.id == marketPlayerID })
        let onlyClubPlayers = try await SeasonTransfers.options(for: target, includeDeparted: true, withoutTeam: false, on: app.db)
        XCTAssertFalse(onlyClubPlayers.contains { $0.id == marketPlayerID })
        let onlyLeague = try await SeasonTransfers.options(for: target, includeDeparted: true, leagueID: leagueID, on: app.db)
        XCTAssertFalse(onlyLeague.contains { $0.id == marketPlayerID })

        let legacyOptions = try await SeasonTransfers.options(for: target, on: app.db)
        XCTAssertFalse(legacyOptions.contains { $0.id == id })
        do {
            _ = try await SeasonTransfers.create(playerID: id, targetID: targetID, req: req)
            XCTFail("Legacy transfer creation must not accept departed players")
        } catch let error as Abort { XCTAssertEqual(error.status, .notFound) }
        let controller = AppController(path: "app")
        req.parameters.set("teamID", to: targetID.uuidString)
        setenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED", "false", 1)
        let prereleasePage = try await controller.getRecruitmentOptionsPage(req: req)
        XCTAssertFalse(prereleasePage.items.contains { $0.id == id })
        setenv("PLAYER_SELF_SERVICE_TRANSFERS_ENABLED", "true", 1)
        let legacyPage = try await controller.getTransferOptionsPage(req: req)
        XCTAssertFalse(legacyPage.items.contains { $0.id == id })
        let recruitmentPage = try await controller.getRecruitmentOptionsPage(req: req)
        XCTAssertTrue(recruitmentPage.items.contains { $0.id == id })
        try req.content.encode(TransferRequest(team: targetID, player: id))
        let debtWallet = PlayerDebtWallet(db: app.db)
        try await debtWallet.book(playerID: id, key: "fine-request", delta: -2000)
        let request = try await controller.createRecruitmentTransfer(req: req)
        XCTAssertEqual(request.status, .warten)
        XCTAssertEqual(request.departureID, departed?.lastDepartureID)
        req.auth.login(playerUser)
        req.parameters.set("id", to: try request.requireID().uuidString)
        try req.content.encode(PlayerAccounts.TransferResponse(accept: true))
        try await SeasonTransfers.setOpen(false, on: app.db)
        do {
            _ = try await PlayerAccounts.respondToTransfer(req)
            XCTFail("Acceptance must enforce the window again")
        } catch let error as Abort { XCTAssertEqual(error.status, .forbidden) }
        try await SeasonTransfers.setOpen(true, on: app.db)
        _ = try await PlayerAccounts.respondToTransfer(req)
        let balance = try await debtWallet.state(for: id).balance
        XCTAssertEqual(balance, -2000)
        let decision = DisciplinaryDecision(verdict: .init(kind: .fine, reason: "Test", amountCents: 2000,
            startsAt: nil, endsAt: nil), issuedAt: Date(), authorId: uid)
        let previous = try origin.requireID()
        let subjects = [id, UUID()].map { playerID in
            DisciplinarySubject(playerId: playerID, teamId: previous, name: "Test", number: 1, side: .home,
                provisional: decision, final: decision, closedOnDepartureAt: Date(), personalFine: true)
        }
        let review = DisciplinaryReview(recordingId: nil, incidentType: nil, minute: nil, subjects: subjects)
        let caseID = UUID()
        _ = try await DisciplineService(db: app.db).collection(Strafsenat.schema).insert([
            "_id": caseID.uuidString, "matchID": try upcoming.requireID().uuidString,
            "review": try BSONEncoder().encode(review)]).get()
        req.auth.login(admin)
        req.parameters.set("teamID", to: targetID.uuidString)
        let notices = try await DisciplineRoutes.teamCases(req: req).first { $0.id == caseID }?.subjects
        XCTAssertEqual(notices?.map(\.playerId), [id])
        XCTAssertEqual(notices?.first?.personalDebtMinor, 2000)
        XCTAssertNotNil(notices?.first?.final)
        let transferred = try await Player.find(id, on: app.db)
        XCTAssertEqual(transferred?.$team.id, targetID)
    }

    private func makeTeam(leagueID: UUID, name: String) -> Team {
        Team(sid: name, userId: nil, leagueId: leagueID, leagueCode: nil, points: 0,
             coverimg: "", logo: "", teamName: name, foundationYear: nil, membershipSince: nil,
             averageAge: nil, coach: nil, trikot: Trikot(home: "", away: ""),
             usremail: nil, usrpass: nil, usrtel: nil)
    }

}
