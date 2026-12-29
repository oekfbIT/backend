@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class PulseCommunityTests: XCTestCase {
    func testPredictionScoringAndKickoff() throws {
        XCTAssertEqual(PulseCommunityController.predictionPoints(2, 1, 2, 1), 4)
        XCTAssertEqual(PulseCommunityController.predictionPoints(3, 2, 2, 1), 3)
        XCTAssertEqual(PulseCommunityController.predictionPoints(3, 1, 2, 1), 2)
        XCTAssertEqual(PulseCommunityController.predictionPoints(0, 0, 2, 2), 3)
        XCTAssertEqual(PulseCommunityController.predictionPoints(0, 1, 2, 1), 0)
        let formatter = ISO8601DateFormatter()
        let wall = try XCTUnwrap(formatter.date(from: "2027-07-07T18:00:00Z"))
        XCTAssertEqual(PulseStore.kickoff(wall), wall.addingTimeInterval(-7200))
        XCTAssertThrowsError(try PulseCommunityController.validateTip(hs: 21, away: 0, nick: "Name"))
        XCTAssertEqual(try PulseCommunityController.validateTip(hs: 1, away: 0, nick: "<b> Test </b>"), "Test")
        XCTAssertThrowsError(try StoryMedia.normalize(.init(data: ByteBuffer(string: "<svg/>"), filename: "image.jpg")))
    }

    func testCentralRecordsAndAuthorization() async throws {
        guard let port = Environment.get("REGISTRATION_TEST_MONGO_PORT"), Int(port) != nil else { throw XCTSkip("Set REGISTRATION_TEST_MONGO_PORT to isolated MongoDB.") }
        let app = Application(.testing)
        let database = "pulse_community_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(database)"), as: .mongo)
        let mongo = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? mongo.drop().wait(); app.shutdown() }
        try app.register(collection: PulseCommunityController())
        let owner = User(userID: "owner", type: .team, firstName: "Team", lastName: "Owner", verified: true, email: "owner@example.test", passwordHash: "test")
        let stranger = User(userID: "stranger", type: .team, firstName: "Team", lastName: "Other", verified: true, email: "other@example.test", passwordHash: "test")
        let refereeUser = User(userID: "ref", type: .referee, firstName: "Test", lastName: "Ref", verified: true, email: "ref@example.test", passwordHash: "test")
        let admin = User(userID: "admin", type: .admin, firstName: "Test", lastName: "Admin", verified: true, email: "admin@example.test", passwordHash: "test")
        admin.permissions = [.contentManage, .competitionsManage, .refereesManage]
        for (person, token) in [(owner,"owner"), (stranger,"stranger"), (refereeUser,"referee"), (admin,"admin")] {
            try await person.create(on: app.db)
            try await Token(userId: person.requireID(), token: token, source: .login, expiresAt: nil).create(on: app.db)
        }
        let league = League(state: .wien, teamcount: 2, code: "TEST", name: "Test", visibility: true)
        try await league.create(on: app.db)
        let season = Season(leagueId: league.id, name: "Test", details: 1, primary: true)
        try await season.create(on: app.db)
        func team(_ name: String, _ user: User, _ sid: String) -> Team {
            .init(sid: sid, userId: user.id, leagueId: league.id, leagueCode: "TEST", points: 0, coverimg: "", logo: "", teamName: name, foundationYear: nil, membershipSince: nil, averageAge: nil, coach: nil, trikot: .init(home: "", away: ""), usremail: nil, usrpass: nil, usrtel: nil)
        }
        let home = team("Home", owner, "1000"), away = team("Away", stranger, "1001")
        try await home.create(on: app.db); try await away.create(on: app.db)
        let ref = Referee(userId: refereeUser.id, name: "Referee", identification: nil, image: nil, nationality: nil)
        try await ref.create(on: app.db)
        let match = Match(details: .init(gameday: 1, date: Date.viennaNow.addingTimeInterval(3600), stadium: nil, location: nil), homeTeamId: try home.requireID(), awayTeamId: try away.requireID(), homeBlanket: nil, awayBlanket: nil, score: .init(home: 0, away: 0), status: .pending, refereeId: ref.id, seasonId: season.id)
        try await match.create(on: app.db)
        let id = try match.requireID(), teamId = try home.requireID(), tPath = "/webClient/pulse/tips"
        let device = "testdevice1234567890"
        func tip(_ route: String, _ goals: Int? = nil, _ device: String? = device) -> PulseCommunityController.TipRequest {
            .init(route: route, matchId: id, device: device, nick: goals == nil ? nil : "Test Nick", hs: goals, as: goals == nil ? nil : 1, league: "TEST", period: "season")
        }
        for goals in [3, 2] {
            try app.test(.POST, tPath, beforeRequest: { try $0.content.encode(tip("tip", goals)) }) { XCTAssertEqual($0.status, .ok) }
        }
        let store = PulseStore(db: app.db)
        let importedTip = PulseCommunityController.LegacyTip(matchId: id, device: device, nick: "Test Nick", league: "TEST", hs: 9, as: 1, kickoff: Date(), home: "Home", away: "Away", homeLogo: nil, awayLogo: nil, rhs: nil, ras: nil, points: nil, notified: true, void: nil, updatedAt: nil)
        for _ in 0..<2 {
            try app.test(.POST, "/admin/pulse/import-tips", beforeRequest: { req in req.headers.bearerAuthorization = .init(token: "admin"); try req.content.encode([importedTip]) }) { XCTAssertEqual($0.status, .ok) }
        }
        let tipCount = try await store.collection(PulseTip.collection).count().get()
        XCTAssertEqual(tipCount, 1)

        let appPath = "/app/pulse/tips"
        let install = UUID(), otherInstall = UUID(), leagueID = try league.requireID()
        func appTip(_ device: UUID, _ home: Int, _ away: Int) -> PulseCommunityController.AppTipSubmit {
            .init(matchId: id, device: device, homeGoals: home, awayGoals: away)
        }
        try app.test(.GET, "\(appPath)/leagues") { response in
            XCTAssertEqual(response.status, .ok)
            XCTAssertEqual(try response.content.decode([AppModels.AppLeagueOverview].self).first?.id, leagueID)
        }
        try app.test(.POST, "\(appPath)/submit", beforeRequest: { try $0.content.encode(appTip(install, 21, 0)) }) {
            XCTAssertEqual($0.status, .badRequest)
        }
        for goals in [2, 5] {
            try app.test(.POST, "\(appPath)/submit", beforeRequest: { try $0.content.encode(appTip(install, goals, 1)) }) { response in
                XCTAssertEqual(response.status, .ok)
                let result = try response.content.decode(PulseCommunityController.AppTipState.self)
                XCTAssertEqual(result.mine?.home, 2)
                XCTAssertEqual(result.community.total, 2)
                XCTAssertFalse(response.body.string.contains(install.uuidString))
            }
        }
        try app.test(.POST, "\(appPath)/submit", beforeRequest: { try $0.content.encode(appTip(otherInstall, 0, 0)) }) {
            XCTAssertEqual($0.status, .ok)
        }
        try app.test(.POST, tPath, beforeRequest: { try $0.content.encode(tip("matchStats")) }) {
            XCTAssertEqual(try $0.content.decode(PulseCommunityController.TipStats.self).n, 3)
        }
        match.details.date = Date.viennaNow.addingTimeInterval(-3600)
        try await match.update(on: app.db)
        try app.test(.POST, "\(appPath)/submit", beforeRequest: { try $0.content.encode(appTip(UUID(), 1, 1)) }) {
            XCTAssertEqual($0.status, .conflict)
        }
        match.status = .done; match.score = .init(home: 2, away: 1)
        try await match.update(on: app.db)
        let round = PulseCommunityController.AppTipRoundRequest(leagueId: leagueID, gameday: nil, device: install)
        try app.test(.POST, "\(appPath)/round", beforeRequest: { try $0.content.encode(round) }) { response in
            XCTAssertEqual(response.status, .ok)
            let result = try response.content.decode(PulseCommunityController.AppTipRound.self)
            let fixture = try XCTUnwrap(result.matches.first)
            XCTAssertEqual(result.gamedays, [1])
            XCTAssertEqual(result.gameday, 1)
            XCTAssertFalse(fixture.tip.open)
            XCTAssertEqual(fixture.tip.actual?.home, 2)
            XCTAssertEqual(fixture.tip.points, 4)
            XCTAssertEqual(fixture.tip.community.home, 2)
            XCTAssertEqual(fixture.tip.community.draw, 1)
        }
        try app.test(.POST, "\(appPath)/submit", beforeRequest: { try $0.content.encode(appTip(UUID(), 1, 1)) }) {
            XCTAssertEqual($0.status, .conflict)
        }
        try app.test(.POST, "\(appPath)/submit", beforeRequest: { try $0.content.encode(appTip(install, 3, 1)) }) {
            XCTAssertEqual(try $0.content.decode(PulseCommunityController.AppTipState.self).mine?.home, 2)
        }
        try app.test(.POST, tPath, beforeRequest: { try $0.content.encode(tip("tip", 4)) }) { XCTAssertEqual($0.status, .conflict) }
        try app.test(.POST, tPath, beforeRequest: { try $0.content.encode(tip("mine")) }) { response in
            XCTAssertEqual(response.status, .ok)
            let records = try response.content.decode([PulseCommunityController.TipPublic].self)
            XCTAssertEqual(records.first?.points, 4)
            XCTAssertFalse(response.body.string.contains(device))
        }
        try app.test(.POST, tPath, beforeRequest: { try $0.content.encode(tip("leaderboard")) }) { response in
            XCTAssertEqual(response.status, .ok)
            let result = try response.content.decode(PulseCommunityController.Leaderboard.self)
            XCTAssertEqual(result.rows.first?.points, 4)
            XCTAssertEqual(result.players, 1)
        }
        match.score = .init(home: 3, away: 0); try await match.update(on: app.db)
        try app.test(.POST, tPath, beforeRequest: { try $0.content.encode(tip("mine")) }) { response in
            XCTAssertEqual(try response.content.decode([PulseCommunityController.TipPublic].self).first?.points, 2)
        }
        let rating = PulseCommunityController.RatingInput(stars: 5, comment: "Private feedback")
        let ratingsPath = "/app/pulse/teams/\(teamId)/ratings/\(id)"
        try app.test(.PUT, ratingsPath, beforeRequest: { req in req.headers.bearerAuthorization = .init(token: "stranger"); try req.content.encode(rating) }) { XCTAssertEqual($0.status, .forbidden) }
        for _ in 0..<2 {
            try app.test(.PUT, ratingsPath, beforeRequest: { req in req.headers.bearerAuthorization = .init(token: "owner"); try req.content.encode(rating) }) { XCTAssertEqual($0.status, .ok) }
        }
        try app.test(.GET, "/app/pulse/referee/ratings", beforeRequest: { $0.headers.bearerAuthorization = .init(token: "referee") }) { response in
            XCTAssertEqual(response.status, .ok)
            XCTAssertEqual(try response.content.decode(PulseCommunityController.RatingSummary.self).count, 1)
            XCTAssertFalse(response.body.string.contains("Private feedback"))
        }
        try app.test(.GET, "/admin/pulse/ratings", beforeRequest: { $0.headers.bearerAuthorization = .init(token: "owner") }) { XCTAssertEqual($0.status, .forbidden) }
        let story = PulseStory(id: UUID().uuidString, teamId: teamId, teamName: "Home", teamLogo: "", url: "https://example.test/image.jpg", type: "image", caption: "Test", at: Date(), expires: Date().addingTimeInterval(3600), removed: false)
        try await store.save(story, collection: PulseStory.collection, id: story.id)
        let teamPath = "/app/pulse/teams/\(teamId)/stories"
        try app.test(.GET, teamPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "owner") }) {
            XCTAssertEqual(try $0.content.decode(PulseCommunityController.OwnStories.self).stories.count, 1)
        }
        try app.test(.POST, teamPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "stranger") }) {
            XCTAssertEqual($0.status, .forbidden)
        }
        try app.test(.POST, "/app/pulse/player/stories", beforeRequest: { $0.headers.bearerAuthorization = .init(token: "owner") }) {
            XCTAssertEqual($0.status, .forbidden)
        }
        struct Report: Content {
            let action: String
            let storyId: String
            let visitor: String
            let reasons: [String]
            let message: String
        }
        let report = Report(action: "report", storyId: story.id, visitor: "anon:testdevice1234567890", reasons: ["politics", "insults"], message: "Test")
        for _ in 0..<2 {
            try app.test(.POST, "/webClient/pulse/stories", beforeRequest: { try $0.content.encode(report) }) {
                XCTAssertEqual($0.status, .ok)
            }
        }
        let view = PulseCommunityController.StoryRequest(action: "view", teamIds: nil, storyIds: nil, storyId: story.id, visitor: "anon:testdevice1234567890")
        for _ in 0..<2 {
            try app.test(.POST, "/webClient/pulse/stories", beforeRequest: { try $0.content.encode(view) }) { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertEqual(try response.content.decode(PulseCommunityController.ViewReceipt.self).count, 1)
            }
        }
        try app.test(.DELETE, "/app/pulse/teams/\(teamId)/stories/\(story.id)", beforeRequest: { $0.headers.bearerAuthorization = .init(token: "stranger") }) { XCTAssertEqual($0.status, .forbidden) }
        try app.test(.DELETE, "/admin/pulse/stories/\(story.id)", beforeRequest: { $0.headers.bearerAuthorization = .init(token: "admin") }) { XCTAssertEqual($0.status, .ok) }
        try app.test(.POST, "/webClient/pulse/stories", beforeRequest: { try $0.content.encode(view) }) { XCTAssertEqual($0.status, .notFound) }
        let imported = PulseCommunityController.LegacyStoryView(teamId: teamId.uuidString, userId: "anon:testdevice1234567890", day: "2026-09-29")
        for _ in 0..<2 {
            try app.test(.POST, "/admin/pulse/import-views", beforeRequest: { req in req.headers.bearerAuthorization = .init(token: "admin"); try req.content.encode([imported]) }) { XCTAssertEqual($0.status, .ok) }
        }
        try app.test(.GET, "/admin/pulse/stories", beforeRequest: { $0.headers.bearerAuthorization = .init(token: "admin") }) { response in
            XCTAssertEqual(response.status, .ok)
            let dashboard = try response.content.decode(PulseCommunityController.StoryDashboard.self)
            XCTAssertEqual(dashboard.historicalViews, 1)
            XCTAssertEqual(dashboard.stories.first?.views, 1)
            XCTAssertEqual(dashboard.stories.first?.reports.count, 1)
            XCTAssertEqual(dashboard.legacyTeams.first?.teamName, "Home")
        }
        let account = User(userID: "player", type: .player, firstName: "Test", lastName: "Player", verified: true, email: "player@example.test", passwordHash: "test")
        try await account.create(on: app.db)
        try await Token(userId: account.requireID(), token: "player", source: .login, expiresAt: nil).create(on: app.db)
        let player = Player(sid: "p", image: nil, team_oeid: nil, email: nil, name: "Test", number: "1",
            birthday: "", teamID: teamId, nationality: "", position: "", eligibility: .Warten,
            registerDate: "", identification: nil, status: true, bank: false)
        try await player.create(on: app.db)
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: player.requireID(), fields: ["userId": account.requireID().uuidString])
        let playerPath = "/app/pulse/player/stories"
        let permissionPath = "/app/pulse/teams/\(teamId)/story-members"
        try app.test(.GET, permissionPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "owner") }) {
            XCTAssertEqual(try $0.content.decode([PulseCommunityController.StoryMember].self).first?.enabled, false)
        }
        for token in ["stranger", "owner"] {
            try app.test(.PUT, permissionPath + "/" + player.requireID().uuidString, beforeRequest: { req in
                req.headers.bearerAuthorization = .init(token: token)
                try req.content.encode(PulseCommunityController.PermissionChange(enabled: true))
            }) { XCTAssertEqual($0.status, token == "owner" ? .ok : .forbidden) }
        }
        for state in [PlayerEligibility.Warten, .Gesperrt, .Abgelehnt, .Spielberechtigt] {
            player.eligibility = state
            try await player.update(on: app.db)
            try app.test(.GET, playerPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "player") }) {
                let profile = try $0.content.decode(PulseCommunityController.OwnStories.self)
                XCTAssertEqual(profile.restriction == nil, state == .Spielberechtigt)
            }
            if state != .Spielberechtigt {
                try app.test(.POST, playerPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "player") }) {
                    XCTAssertEqual($0.status, .forbidden)
                }
            }
        }
        let archived = PulseStory(id: UUID().uuidString, teamId: teamId, teamName: "Home", teamLogo: "",
            url: "https://firebasestorage.googleapis.com/test", type: "image", caption: "private",
            at: Date().addingTimeInterval(-90000), expires: Date().addingTimeInterval(-3600), removed: false, playerId: player.id)
        try await store.save(archived, collection: PulseStory.collection, id: archived.id)
        try app.test(.GET, StoryMedia.link(archived)) { XCTAssertEqual($0.status, .notFound) }
        try app.test(.GET, playerPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "player") }) {
            XCTAssertEqual(try $0.content.decode(PulseCommunityController.OwnStories.self).stories.first?.id, archived.id)
        }
        try app.test(.GET, teamPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "owner") }) {
            XCTAssertEqual(try $0.content.decode(PulseCommunityController.OwnStories.self).stories.first?.id, archived.id)
        }
        let shared = PulseStory(id: UUID().uuidString, teamId: teamId, teamName: "Home", teamLogo: "",
            url: "https://example.test/clip", type: "video", caption: "shared", at: Date(),
            expires: Date().addingTimeInterval(3600), removed: false, uploaderName: "Team Lead",
            uploaderSid: "1000", publisher: owner.id)
        try await store.save(shared, collection: PulseStory.collection, id: shared.id)
        XCTAssertNil(PulseCommunityController.StoryPublic(shared).uploaderName)
        try app.test(.GET, playerPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "player") }) {
            let cards = try $0.content.decode(PulseCommunityController.OwnStories.self).stories
            XCTAssertEqual(cards.count, 2)
            XCTAssertEqual(cards.first?.canRemove, false)
            XCTAssertNil(cards.first?.uploaderId)
        }
        try app.test(.GET, teamPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "owner") }) {
            let card = try $0.content.decode(PulseCommunityController.OwnStories.self).stories.first
            XCTAssertEqual(card?.uploaderId, owner.id)
            XCTAssertEqual(card?.uploaderSid, "1000")
        }
        try app.test(.DELETE, playerPath + "/" + shared.id, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "player") }) {
            XCTAssertEqual($0.status, .notFound)
        }
        try app.test(.POST, "/admin/pulse/stories/\(archived.id)/review", beforeRequest: { request in
            request.headers.bearerAuthorization = .init(token: "admin")
            try request.content.encode(PulseCommunityController.Review(decision: "suspend", days: 7))
        }) { XCTAssertEqual($0.status, .ok) }
        try app.test(.POST, playerPath, beforeRequest: { $0.headers.bearerAuthorization = .init(token: "player") }) {
            XCTAssertEqual($0.status, .forbidden)
        }
        let viewsCount = try await store.collection(PulseStoryView.collection).count().get()
        XCTAssertEqual(viewsCount, 2)
    }
}
