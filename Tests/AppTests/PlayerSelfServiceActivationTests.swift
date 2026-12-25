@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class PlayerSelfServiceActivationTests: XCTestCase {
    func testMatchRequiresSavedAddressNameAndNationality() {
        let player = Player(id: UUID(), sid: "004127", image: nil, team_oeid: nil,
                            email: "Ada@example.org", name: "Ada Test", number: "9", birthday: "25.02.1999",
                            teamID: nil, nationality: "Österreich", position: "", eligibility: .Spielberechtigt,
                            registerDate: "", identification: nil, status: true, bank: false)
        func accepts(sid: String = "004127", email: String = "ada@example.org",
                     name: String = "Ada Test", country: String = "Österreich") -> Bool {
            PlayerAccounts.ActivationRequest(sid: sid, email: email, fullName: name, nationality: country).matches(player)
        }

        XCTAssertTrue(accepts())
        XCTAssertFalse(accepts(country: "Deutschland"))
        XCTAssertFalse(accepts(sid: "4127"))
        XCTAssertFalse(accepts(name: "Ada Tester"))
        XCTAssertFalse(accepts(email: "different@example.org"))
        XCTAssertFalse(accepts(country: ""))
        player.nationality = ""
        XCTAssertFalse(accepts())
        player.nationality = "Österreich"
        player.email = nil
        XCTAssertFalse(accepts())
    }

    func testIncompleteRequestReturnsGenericAcceptance() async throws {
        let app = Application(.testing)
        defer { app.shutdown() }
        PlayerAccounts.register(app, protected: app.routes)
        try app.test(.POST, "player-account/request-activation", beforeRequest: {
            try $0.content.encode(["sid": "004127"])
        }) {
            XCTAssertEqual($0.status, .accepted)
            XCTAssertTrue($0.body.string.isEmpty)
            XCTAssertEqual($0.headers.first(name: "X-OEKFB-Activation"), "nationality-v1")
        }
    }

    func testInvitationUsesStoredAddressAndReusesOriginalProfile() async throws {
        guard let port = Environment.get("PLAYER_TEST_PORT").flatMap(Int.init) else { throw XCTSkip("Requires local MongoDB") }
        let app = Application(.testing)
        defer { app.shutdown() }
        let databaseName = "player_activation_test_" + UUID().uuidString
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(databaseName)"), as: .mongo)
        let db = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? db.drop().wait() }
        try await PlayerAccountIndexes().prepare(on: app.db)

        let originalID = UUID()
        let player = Player(id: originalID, sid: "004127", image: nil, team_oeid: nil,
                            email: "saved@example.org", name: "Ada Test", number: "9", birthday: "1999",
                            teamID: nil, nationality: "Österreich", position: "", eligibility: .Spielberechtigt,
                            registerDate: "", identification: nil, status: true, bank: false)
        try await player.create(on: app.db)
        let req = Request(application: app, on: app.eventLoopGroup.next())
        var mail: [(recipient: String, token: String)] = []
        app.storage[EmailController.PlayerMailTransport.self] = { mail.append(($0, $1)) }

        await PlayerAccounts.sendRequestedActivation(.init(sid: player.sid, email: "other@example.org",
                                                            fullName: player.name, nationality: "Österreich"), sid: player.sid, req: req)
        XCTAssertTrue(mail.isEmpty)
        let input = PlayerAccounts.ActivationRequest(sid: player.sid, email: "SAVED@example.org",
                                                     fullName: player.name, nationality: "Österreich")
        await PlayerAccounts.sendRequestedActivation(input, sid: player.sid, req: req)
        await PlayerAccounts.sendRequestedActivation(input, sid: player.sid, req: req)
        XCTAssertEqual(mail.count, 1)
        let sent = try XCTUnwrap(mail.first)
        XCTAssertEqual(sent.recipient, "saved@example.org")
        let link = try await PlayerAccounts.pending(req, token: sent.token).0
        XCTAssertEqual(link._id, originalID)
        XCTAssertEqual(link.selfService, true)
        let count = try await Player.query(on: app.db).count()
        XCTAssertEqual(count, 1)

        let links = db[PlayerAccounts.links]
        _ = try await links.updateOne(where: ["_id": originalID.uuidString], to: ["$set": [
            "address": "staff-verified@example.org", "sent": Date().addingTimeInterval(-601),
        ] as Document]).get()
        await PlayerAccounts.sendRequestedActivation(input, sid: player.sid, req: req)
        XCTAssertEqual(mail.count, 1)
        _ = try await links.updateOne(where: ["_id": originalID.uuidString], to: ["$set": [
            "address": "saved@example.org"
        ] as Document]).get()

        player.email = "changed@example.org"
        try await player.update(on: app.db)
        do {
            _ = try await PlayerAccounts.pending(req, token: sent.token)
            XCTFail("Changing the saved email must invalidate a self-service link")
        } catch let error as AbortError {
            XCTAssertEqual(error.status, .gone)
        }
    }
}
