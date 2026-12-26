@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

private actor CapturedNotices {
    var deliveries: [(Set<String>, [String: String])] = []
    func save(_ tokens: Set<String>, data: [String: String]) { deliveries.append((tokens, data)) }
}

final class FixtureIssueTests: XCTestCase {
    func testReportDecodesMobileAndLegacyTeamKeys() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let id = UUID(), teamID = UUID()
        for key in ["team_id", "teamID"] {
            let body = """
            {"id":"\(id)","\(key)":"\(teamID)","topic":"kitClash","note":"Beide in Weiß"}
            """
            let report = try decoder.decode(FixtureIssue.Report.self, from: Data(body.utf8))
            XCTAssertEqual(report.teamID, teamID)
            XCTAssertEqual(report.id, id)
        }
    }

    func testSharedInboxAndAdminClosure() async throws {
        guard let port = Environment.get("FIXTURE_TEST_MONGO_PORT").flatMap(UInt16.init) else {
            throw XCTSkip("Use an isolated local MongoDB.")
        }
        let app = Application(.testing)
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/fixture_issue_\(UUID())"), as: .mongo)
        let raw = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? raw.drop().wait(); app.shutdown() }
        app.middleware.use(ErrorMiddleware.default(environment: .testing))
        app.storage[FixtureIssue.NotificationTransport.self] = { _ in }
        let routes = app.grouped("app").grouped(Token.authenticator(), User.guardMiddleware())
        let controller = AppController(path: "app")
        try controller.setupChatRoutes(on: routes)
        controller.setupMatchRoutes(on: routes)
        controller.setupPushRoutes(on: routes)
        let notices = CapturedNotices()
        app.storage[AccountNotice.PushTransport.self] = { tokens, data in
            await notices.save(tokens, data: data)
        }

        func account(_ type: UserType, permissions: [UserPermission] = []) async throws -> (User, HTTPHeaders) {
            let user = User(id: UUID(), userID: UUID().uuidString, type: type, firstName: "Fixture", lastName: "Test",
                email: "fixture@example.com", passwordHash: "fixture")
            user.permissions = permissions
            try await user.create(on: app.db)
            let session = try user.createToken(source: .login)
            try await session.create(on: app.db)
            return (user, ["Authorization": "Bearer " + session.value])
        }

        func club(_ name: String, _ owner: User) async throws -> Team {
            let team = Team(sid: name, userId: owner.id, leagueId: nil, leagueCode: nil, points: 0,
                coverimg: "", logo: "", teamName: name, foundationYear: nil, membershipSince: nil,
                averageAge: nil, coach: nil, trikot: Trikot(home: "", away: ""), usremail: nil, usrpass: nil, usrtel: nil)
            try await team.create(on: app.db)
            return team
        }

        let (homeOwner, homeHeaders) = try await account(.team)
        let (awayOwner, awayHeaders) = try await account(.team)
        let (_, otherHeaders) = try await account(.team)
        let (_, adminHeaders) = try await account(.admin, permissions: [.communicationsManage])
        let (_, limitedHeaders) = try await account(.admin)
        let home = try await club("Home", homeOwner)
        let away = try await club("Away", awayOwner)
        let homeID = try home.requireID(), awayID = try away.requireID()
        for (name, headers) in [("home", homeHeaders), ("away", awayHeaders), ("other", otherHeaders), ("admin", adminHeaders), ("limited", limitedHeaders)] {
            try await app.test(.POST, "app/device/register", headers: headers, beforeRequest: { request in
                try request.content.encode(["guestId": name, "platform": "ios", "expoPushToken": "ExpoPushToken[\(name)]"])
            }) { XCTAssertEqual($0.status, .ok, $0.body.string) }
        }
        let match = Match(details: MatchDetails(gameday: 1, date: Date()), homeTeamId: homeID, awayTeamId: awayID,
            homeBlanket: nil, awayBlanket: nil, score: Score(home: 0, away: 0), status: .pending, seasonId: nil)
        try await match.create(on: app.db)
        let id = UUID()
        let report = FixtureIssue.Report(id: id, teamID: homeID, topic: .kitClash, note: "Beide Trikots sind weiß.")
        let reportPath = "app/match/\(try match.requireID())/problem"
        for _ in 0..<2 {
            try await app.test(.POST, reportPath, headers: homeHeaders, beforeRequest: { try $0.content.encode(report) }) {
                XCTAssertEqual($0.status, .ok, $0.body.string)
            }
        }

        for (teamID, headers) in [(homeID, homeHeaders), (awayID, awayHeaders)] {
            try await app.test(.GET, "app/conversation/team/\(teamID)", headers: headers) {
                XCTAssertEqual($0.status, .ok, $0.body.string)
                XCTAssertEqual(try $0.content.decode([ConversationWrapper].self).map(\.id), [id])
            }
        }
        let detail = "app/conversation/\(id)"
        try await app.test(.GET, detail, headers: otherHeaders) { XCTAssertEqual($0.status, .forbidden) }
        try await app.test(.GET, detail, headers: awayHeaders) {
            XCTAssertEqual($0.status, .ok)
            XCTAssertEqual(try $0.content.decode(ConversationWrapper.self).messages.first?.senderTeam, false)
        }
        let close = "app/conversation/status/\(id)"
        try await app.test(.GET, close, headers: awayHeaders) { XCTAssertEqual($0.status, .forbidden) }
        func reply(_ headers: HTTPHeaders, expected: HTTPStatus) async throws {
            try await app.test(.POST, detail + "/message", headers: headers,
                beforeRequest: { try $0.content.encode(SendMessagePayload(senderTeam: true, text: "Wir nehmen die Auswärtsgarnitur.")) }) {
                XCTAssertEqual($0.status, expected, $0.body.string)
            }
        }
        try await reply(awayHeaders, expected: .ok)
        let delivered = await notices.deliveries
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first?.0, ["ExpoPushToken[home]", "ExpoPushToken[admin]"])
        XCTAssertEqual(delivered.first?.1["path"], "/management/office/conversation/\(id)")
        XCTAssertEqual(delivered.first?.1["conversationId"], id.uuidString)
        try await app.test(.GET, close, headers: adminHeaders) {
            XCTAssertEqual($0.status, .ok)
            let thread = try $0.content.decode(ConversationWrapper.self)
            XCTAssertFalse(thread.open)
            XCTAssertEqual(thread.messages.map(\.senderTeamID), [homeID, awayID])
        }
        try await reply(homeHeaders, expected: .conflict)
        let count = await notices.deliveries.count
        XCTAssertEqual(count, 1)

        let req = Request(application: app, on: app.eventLoopGroup.next())
        let requestID = UUID()
        func short(_ team: Team) -> PublicTeamShort {
            PublicTeamShort(id: team.id, sid: team.sid, logo: team.logo, points: team.points,
                            teamName: team.teamName, shortName: team.shortName)
        }
        let postponement = PostponeRequest(id: requestID, match: try match.requireID(),
            requester: short(home), requestee: short(away), response: nil, status: true, responseDate: nil)
        await PostponePushNotifier.notify(postponement, req: req)
        postponement.response = true
        await PostponePushNotifier.notify(postponement, req: req)
        postponement.response = false
        await PostponePushNotifier.notify(postponement, req: req)
        let decisions = await notices.deliveries.dropFirst()
        XCTAssertEqual(decisions.map { $0.0 }, [["ExpoPushToken[away]"], ["ExpoPushToken[home]"], ["ExpoPushToken[home]"]])
        XCTAssertEqual(decisions.map { $0.1["type"] }, [
            "postpone.request.created", "postpone.request.approved", "postpone.request.denied"
        ])
        XCTAssertEqual(decisions.first?.1["path"], "/management/team/postpone-requests?teamId=\(awayID)&requestId=\(requestID)")
        for decision in decisions.dropFirst() {
            XCTAssertEqual(decision.1["path"], "/management/team/postpone-requests?teamId=\(homeID)&requestId=\(requestID)")
        }
    }
}
