@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class PeopleEventPublicRegistrationTests: XCTestCase {
    func testVisibilityAndRegistrationState() {
        let hidden = PeopleEvent(title: "Private event", isRegistrationOpen: true)
        XCTAssertFalse(hidden.isPublicRegistrationVisible)
        hidden.publicRegistrationEnabled = true
        XCTAssertTrue(hidden.isPublicRegistrationVisible)
        XCTAssertEqual(hidden.registrationState(reserved: 0), "open")
        hidden.maxCapacity = 2
        XCTAssertEqual(hidden.registrationState(reserved: 2), "full")
        hidden.registrationDeadline = Date().addingTimeInterval(300)
        XCTAssertEqual(hidden.registrationState(reserved: 0), "open")
        hidden.registrationDeadline = .distantPast
        XCTAssertEqual(hidden.registrationState(reserved: 0), "deadline")
        hidden.isRegistrationOpen = false
        XCTAssertEqual(hidden.registrationState(reserved: 0), "closed")
        let gala = PeopleEvent(id: PeopleEvent.legacyGalaID)
        XCTAssertTrue(gala.isPublicRegistrationVisible)
        gala.publicRegistrationEnabled = false
        XCTAssertFalse(gala.isPublicRegistrationVisible)
    }

    func testPublicRegistrationUsesSharedGuestListAndIsSafeToRetry() async throws {
        guard let port = Environment.get("REGISTRATION_TEST_MONGO_PORT"), Int(port) != nil else {
            throw XCTSkip("Set REGISTRATION_TEST_MONGO_PORT to an isolated local MongoDB port.")
        }
        let app = Application(.testing)
        let database = "oekfb_people_event_test_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(database)"), as: .mongo)
        let mongo = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? mongo.drop().wait(); app.shutdown() }
        PeopleEventController(path: "people-events").setupPublicRoutes(on: app)
        let event = PeopleEvent(title: "Public event", maxCapacity: 2, isRegistrationOpen: true, publicRegistrationEnabled: true)
        let hidden = PeopleEvent(title: "Private event", isRegistrationOpen: true)
        try await event.create(on: app.db)
        try await hidden.create(on: app.db)
        let path = "/webClient/people-events/\(try event.requireID())"
        try app.test(.GET, "/webClient/people-events/\(try hidden.requireID())") {
            XCTAssertEqual($0.status, .notFound)
        }
        try app.test(.GET, "/webClient/people-events") {
            let events = try $0.content.decode([PeopleEventController.PublicEvent].self)
            XCTAssertEqual(events.map(\.title), ["Public event"])
        }
        let input = PeopleEventController.PublicRegistration(requestId: UUID(), name: "Test Guest",
            team: "Test Team", email: "guest@example.test", phone: "0123456", numberOfPeople: 2, notes: nil)
        for _ in 0..<2 {
            try app.test(.POST, path + "/register", beforeRequest: { try $0.content.encode(input) }) { response in
                XCTAssertEqual(response.status, .ok)
                let receipt = try response.content.decode(PeopleEventController.PublicRegistrationReceipt.self)
                XCTAssertEqual(receipt.id, input.requestId)
                XCTAssertEqual(receipt.numberOfPeople, 2)
                XCTAssertFalse(response.body.string.contains("guest@example.test"))
            }
        }
        let count = try await PeopleEventGuest.query(on: app.db).count()
        XCTAssertEqual(count, 1)
        let other = PeopleEventController.PublicRegistration(requestId: UUID(), name: "Other Guest",
            team: nil, email: "other@example.test", phone: "0123456", numberOfPeople: 1, notes: nil)
        try app.test(.POST, path + "/register", beforeRequest: { try $0.content.encode(other) }) {
            XCTAssertEqual($0.status, .conflict)
        }
        try app.test(.GET, path + "/guests") { XCTAssertEqual($0.status, .notFound) }
        try app.test(.GET, path) {
            let detail = try $0.content.decode(PeopleEventController.PublicEvent.self)
            XCTAssertEqual(detail.registrationState, "full")
            XCTAssertEqual(detail.remainingPlaces, 0)
        }
    }
}
