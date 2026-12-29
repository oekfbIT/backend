@testable import App
import Fluent
import FluentMongoDriver
import XCTVapor

final class FollowSubscriptionsTests: XCTestCase {
    private struct List: Content {
        let items: [AppController.FollowItem]
        let accountName: String?
    }

    private struct Input: Content {
        let targetType: FollowTargetType
        let targetId: UUID
        let isActive = true
    }

    func testNotificationStreamIsolationAndMute() async throws {
        guard let port = Environment.get("FOLLOW_TEST_MONGO_PORT").flatMap(UInt16.init) else {
            throw XCTSkip("Requires isolated MongoDB through FOLLOW_TEST_MONGO_PORT.")
        }
        let app = Application(.testing)
        let dbName = "stream_" + UUID().uuidString
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(dbName)"), as: .mongo)
        let database = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? database.drop().wait(); app.shutdown() }
        app.middleware.use(ErrorMiddleware.default(environment: .testing))
        AppController(path: "app").setupFollowRoutes(on: app.grouped("app"))
        let path = "app/follow/notifications"
        let guest = UUID().uuidString
        let headers: HTTPHeaders = ["X-Follow-Guest": guest]
        let owner = "guest:" + guest
        let other = "guest:" + UUID().uuidString
        let req = Request(application: app, on: app.eventLoopGroup.next())
        let response = try await app.sendRequest(.POST, path, headers: headers) {
            try $0.content.encode(NotificationStream.Change(muted: ["matches"], seen: nil))
        }
        XCTAssertEqual(response.status, .noContent)
        let allowed = await NotificationStream.record([owner, other], title: "Game", body: "Goal",
            data: ["type": "follow.match.updated"], req: req)
        XCTAssertEqual(allowed, [other])
        let news = await NotificationStream.record([owner], title: "News", body: "Story", data: ["type": "story"], req: req)
        XCTAssertEqual(news, [owner])
        let feed = try await app.sendRequest(.GET, path, headers: headers)
        let state = try feed.content.decode(NotificationStream.State.self)
        XCTAssertEqual(state.items?.map(\.title), ["Game", "News"])
        let badge = try await app.sendRequest(.GET, path + "?view=badge", headers: headers)
        let summary = try badge.content.decode(NotificationStream.State.self)
        XCTAssertEqual(summary.unread, state.items?.map(\.id))
        XCTAssertNil(summary.items)
        let second = try await NotificationStream.load(other, req)
        XCTAssertEqual(second.items?.count, 1)
        XCTAssertEqual(second.items?.first?.id, state.items?.first?.id)
        for cursor in [100.0, 50.0] {
            _ = try await app.sendRequest(.POST, path, headers: headers) {
                try $0.content.encode(NotificationStream.Change(muted: nil, seen: cursor))
            }
        }
        let read = try await NotificationStream.load(owner, req)
        XCTAssertEqual(read.seen, 100)
        XCTAssertEqual(read.muted, ["matches"])
        let invalid = try await app.sendRequest(.GET, path, headers: ["Authorization": "Bearer expired", "X-Follow-Guest": guest])
        XCTAssertEqual(invalid.status, .unauthorized)
    }

    func testOwnershipExpiryAndRecipientDeduplication() async throws {
        guard let port = Environment.get("FOLLOW_TEST_MONGO_PORT").flatMap(UInt16.init) else {
            throw XCTSkip("Requires isolated MongoDB through FOLLOW_TEST_MONGO_PORT.")
        }
        let app = Application(.testing)
        let dbName = "follow_tests_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(dbName)"), as: .mongo)
        let database = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? database.drop().wait(); app.shutdown() }
        app.middleware.use(ErrorMiddleware.default(environment: .testing))
        AppController(path: "app").setupFollowRoutes(on: app.grouped("app"))
        try await CreateFollowSubscription().prepare(on: app.db)
        try await CreateFollowPushDevice().prepare(on: app.db)

        let guest = UUID()
        let installation = UUID()
        let guestHeaders: HTTPHeaders = ["X-Follow-Guest": guest.uuidString, "X-Follow-Installation": installation.uuidString]
        let otherGuest: HTTPHeaders = ["X-Follow-Guest": UUID().uuidString]
        let expoToken = "ExpoPushToken[isolated-test]"
        let player = User(userID: "player", type: .player, firstName: "Test", lastName: "Player",
                          email: "follow-player@example.org", passwordHash: "")
        let admin = User(userID: "admin", type: .admin, firstName: "Test", lastName: "Admin",
                         email: "follow-admin@example.org", passwordHash: "")
        try await player.create(on: app.db)
        try await admin.create(on: app.db)
        let playerSession = try player.createToken(source: .login)
        let adminSession = try admin.createToken(source: .login)
        try await playerSession.create(on: app.db)
        try await adminSession.create(on: app.db)
        let playerHeaders: HTTPHeaders = ["Authorization": "Bearer " + playerSession.value,
                                           "X-Follow-Installation": installation.uuidString]
        let adminHeaders: HTTPHeaders = ["Authorization": "Bearer " + adminSession.value]
        let league = League(state: .wien, teamcount: 2, code: "TEST", name: "Test League", visibility: true)
        try await league.create(on: app.db)
        let leagueID = try league.requireID()
        func makeTeam(_ name: String) -> Team {
            Team(sid: name, userId: nil, leagueId: leagueID, leagueCode: "TEST", points: 0,
                 coverimg: "", logo: "", teamName: name, foundationYear: nil, membershipSince: nil,
                 averageAge: nil, coach: nil, trikot: .init(home: "", away: ""),
                 usremail: nil, usrpass: nil, usrtel: nil)
        }
        let home = makeTeam("Home")
        let away = makeTeam("Away")
        try await home.create(on: app.db)
        try await away.create(on: app.db)
        let teamIDs = try [home.requireID(), away.requireID()]
        let match = Match(details: .init(gameday: 1, date: Date().addingTimeInterval(3600)), homeTeamId: teamIDs[0], awayTeamId: teamIDs[1],
                          homeBlanket: nil, awayBlanket: nil, score: .init(home: 0, away: 0), status: .pending)
        try await match.create(on: app.db)
        let matchID = try match.requireID()

        func follow(_ type: FollowTargetType, _ id: UUID, _ headers: HTTPHeaders) async throws -> UUID {
            let response = try await app.sendRequest(.POST, "app/follow", headers: headers) {
                try $0.content.encode(Input(targetType: type, targetId: id))
            }
            XCTAssertEqual(response.status, .ok, response.body.string)
            return try response.content.decode(AppController.FollowItem.self).id
        }

        func list(_ headers: HTTPHeaders) async throws -> [AppController.FollowItem] {
            let response = try await app.sendRequest(.GET, "app/follow", headers: headers)
            XCTAssertEqual(response.status, .ok, response.body.string)
            let result = try response.content.decode(List.self)
            if headers == guestHeaders { XCTAssertNil(result.accountName) }
            if headers == adminHeaders { XCTAssertEqual(result.accountName, "Test Admin") }
            return result.items
        }

        func bind(_ headers: HTTPHeaders) async throws {
            try await app.test(.PUT, "app/follow/device", headers: headers, beforeRequest: {
                try $0.content.encode(["expoPushToken": expoToken])
            }) { XCTAssertEqual($0.status, .noContent, $0.body.string) }
        }

        func recipients() async throws -> [String] {
            try await MatchPushNotifier.recipientTokens(
                matchId: matchID, teamIds: teamIDs, leagueId: leagueID, playerIds: [], on: app.db
            )
        }

        try await app.test(.GET, "app/follow") { XCTAssertEqual($0.status, .unauthorized) }
        var invalid = guestHeaders
        invalid.bearerAuthorization = .init(token: "invalid")
        try await app.test(.GET, "app/follow", headers: invalid) { XCTAssertEqual($0.status, .unauthorized) }

        let guestMatch = try await follow(.match, matchID, guestHeaders)
        let duplicate = try await follow(.match, matchID, guestHeaders)
        XCTAssertEqual(guestMatch, duplicate)
        let guestLeague = try await follow(.league, leagueID, guestHeaders)
        try await bind(guestHeaders)
        let guestRecipients = try await recipients()
        XCTAssertEqual(guestRecipients, [expoToken])
        try await app.test(.DELETE, "app/follow/\(guestLeague)", headers: otherGuest) {
            XCTAssertEqual($0.status, .noContent)
        }
        let guestFollows = try await list(guestHeaders)
        XCTAssertEqual(Set(guestFollows.map(\.id)), [guestMatch, guestLeague])

        XCTAssertEqual(guestFollows.first { $0.id == guestLeague }?.state, "wien")
        let fixture = try XCTUnwrap(guestFollows.first { $0.id == guestMatch })
        XCTAssertEqual(fixture.homeName, "Home")
        XCTAssertEqual(fixture.awayName, "Away")
        XCTAssertNotNil(fixture.kickoff)

        try await bind(playerHeaders)
        let recipientsAfterSwitch = try await recipients()
        XCTAssertTrue(recipientsAfterSwitch.isEmpty)
        let playerFollow = try await follow(.team, teamIDs[0], playerHeaders)
        let playerRecipients = try await recipients()
        XCTAssertEqual(playerRecipients, [expoToken])
        let adminFollows = try await list(adminHeaders)
        XCTAssertTrue(adminFollows.isEmpty)

        try await playerSession.delete(on: app.db)
        let recipientsAfterRevocation = try await recipients()
        XCTAssertTrue(recipientsAfterRevocation.isEmpty)
        try await app.test(.DELETE, "app/follow/device", headers: [
            "X-Follow-Installation": installation.uuidString,
        ]) { XCTAssertEqual($0.status, .noContent) }
        let binding = try await FollowPushDevice.find(installation, on: app.db)
        XCTAssertNil(binding)
        let savedAccountFollow = try await FollowSubscription.find(playerFollow, on: app.db)
        XCTAssertEqual(savedAccountFollow?.isActive, true)

        let staleMatch = try await Match.find(matchID, on: app.db)
        let req = Request(application: app, on: app.eventLoopGroup.next())
        try await MatchPushNotifier.Phase.finish.apply(to: match, req: req)
        try await MatchPushNotifier.Phase.finish.apply(to: XCTUnwrap(staleMatch), req: req)
        let completed = try await Match.find(matchID, on: app.db)
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertEqual(try XCTUnwrap(completed?.secondHalfEndDate).timeIntervalSince1970,
                       try XCTUnwrap(match.secondHalfEndDate).timeIntervalSince1970, accuracy: 0.001)
        let remainingGuestFollows = try await list(guestHeaders)
        XCTAssertEqual(remainingGuestFollows.map(\.id), [guestLeague])
        let historicalFollow = try await FollowSubscription.find(guestMatch, on: app.db)
        XCTAssertNotNil(historicalFollow)
        try await app.test(.DELETE, "app/follow/\(guestLeague)", headers: guestHeaders) {
            XCTAssertEqual($0.status, .noContent)
        }
        let removedFollow = try await FollowSubscription.find(guestLeague, on: app.db)
        XCTAssertEqual(removedFollow?.isActive, false)
        XCTAssertEqual(MatchPushNotifier.preview(.greenCard, match: match).reason, "greenCard")
        XCTAssertEqual(MatchPushNotifier.preview(.gameEnded, match: match).path, "/match/\(matchID)")
    }
}
