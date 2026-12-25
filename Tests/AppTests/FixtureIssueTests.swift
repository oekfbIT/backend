@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class FixtureIssueTests: XCTestCase {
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

        func account(_ type: UserType) async throws -> (User, HTTPHeaders) {
            let user = User(id: UUID(), userID: UUID().uuidString, type: type, firstName: "Fixture", lastName: "Test",
                email: "fixture@example.com", passwordHash: "fixture")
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
        let (_, adminHeaders) = try await account(.admin)
        let home = try await club("Home", homeOwner)
        let away = try await club("Away", awayOwner)
        let homeID = try home.requireID(), awayID = try away.requireID()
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
        try await app.test(.GET, close, headers: adminHeaders) {
            XCTAssertEqual($0.status, .ok)
            let thread = try $0.content.decode(ConversationWrapper.self)
            XCTAssertFalse(thread.open)
            XCTAssertEqual(thread.messages.map(\.senderTeamID), [homeID, awayID])
        }
        try await reply(homeHeaders, expected: .conflict)
    }
}
