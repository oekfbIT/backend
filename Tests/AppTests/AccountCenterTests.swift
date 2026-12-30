@testable import App
import Fluent
import FluentMongoDriver
import XCTVapor

final class AccountCenterTests: XCTestCase {
    private struct SignedIn: Middleware {
        let user: User
        func respond(to request: Request, chainingTo next: Responder) -> EventLoopFuture<Response> {
            request.auth.login(user)
            return next.respond(to: request)
        }
    }

    func testSupportIsolation() throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT") else { throw XCTSkip("Isolated MongoDB required") }
        let app = Application(.testing)
        defer { app.shutdown() }
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/support_test_\(UUID().uuidString)"), as: .mongo)
        for name in ["one", "two"] {
            let user = User(id: UUID(), userID: name, type: .team, firstName: "Team", lastName: "Owner",
                            email: name + "@test.example", passwordHash: "test")
            AccountCenter.register(app.grouped(PathComponent(stringLiteral: name)).grouped(SignedIn(user: user)), player: false)
        }
        try app.test(.POST, "one/center/support", beforeRequest: { req in
            try req.content.encode(AccountCenter.Input(text: "  Test  "))
        }, afterResponse: { XCTAssertEqual($0.status, .created) })
        try app.test(.POST, "one/center/support", beforeRequest: { req in
            try req.content.encode(AccountCenter.Input(text: "   "))
        }, afterResponse: { XCTAssertEqual($0.status, .badRequest) })
        for name in ["one", "two"] {
            try app.test(.GET, name + "/center/support", afterResponse: { res in
                let rows = try res.content.decode([AccountCenter.Message].self)
                XCTAssertEqual(rows.map(\.text), name == "one" ? ["Test"] : [])
                XCTAssertFalse(rows.contains(where: \.admin))
            })
        }
    }

    func testCodeRequiredForEachChange() throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT") else { throw XCTSkip("Isolated MongoDB required") }
        let app = Application(.testing)
        defer { app.shutdown() }
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/code_test_\(UUID().uuidString)"), as: .mongo)
        let pin = app.eventLoopGroup.next().makePromise(of: String.self)
        app.storage[AccountOTP.Mailer.self] = { _, code in pin.succeed(code) }
        let password = "OldPassword123"
        let user = User(id: UUID(), userID: "test", type: .team, firstName: "Team", lastName: "Owner",
                        email: "before@example.org", passwordHash: try app.password.hash(password))
        try user.create(on: app.db).wait()
        AccountCenter.register(app.grouped(SignedIn(user: user)), player: false)
        func send(_ path: String, _ email: String, _ code: String?, _ status: HTTPStatus) throws {
            try app.test(.POST, "center/" + path, beforeRequest: { req in
                try req.content.encode(AccountOTP.Change(currentPassword: password, email: email, newPassword: nil, code: code))
            }, afterResponse: { XCTAssertEqual($0.status, status) })
        }
        let email = "after@example.org"
        try send("code", email, nil, .noContent)
        let code = try pin.futureResult.wait()
        try send("confirm", "other@example.org", code, .badRequest)
        XCTAssertEqual(try User.find(user.id, on: app.db).wait()?.email, "before@example.org")
        try send("confirm", email, code, .noContent)
        XCTAssertEqual(try User.find(user.id, on: app.db).wait()?.email, email)
    }
}
