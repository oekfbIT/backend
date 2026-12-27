import XCTest
@testable import App

final class AppEventsTests: XCTestCase {
    func testPrizes() throws {
        let decoder = JSONDecoder()
        let input = try decoder.decode(PeopleEventCreateDTO.self, from: Data(#"{"prizes":[{"placement":"1. Platz","text":"500 €"},{"placement":"2. Platz","image":"https://example.com/phone.jpg"}]}"#.utf8))
        let event = input.toModel()
        XCTAssertEqual(event.prizes?.count, 2)
        try event.prizes?.forEach { try $0.validate() }
        XCTAssertEqual(PeopleEventResponseDTO(from: event).prizes?.first?.text, "500 €")
        XCTAssertThrowsError(try EventPrize(placement: "1", text: " ", image: nil).validate())
        XCTAssertThrowsError(try EventPrize(placement: "", text: "Cup", image: nil).validate())
        XCTAssertThrowsError(try EventPrize(placement: "1", text: nil, image: "file:///test").validate())
        XCTAssertNil(try decoder.decode(PeopleEventUpdateDTO.self, from: Data("{}".utf8)).prizes)
        XCTAssertEqual(try decoder.decode(PeopleEventUpdateDTO.self, from: Data(#"{"prizes":[]}"#.utf8)).prizes?.count, 0)
    }

    func testPublicationAndLegacyGala() {
        let gala = PeopleEvent(id: PeopleEvent.legacyGalaID)
        XCTAssertTrue(AppEvents.visible(gala))
        XCTAssertTrue(AppEvents.closed(gala, now: Date()))
        XCTAssertFalse(AppEvents.accepts(gala, now: Date()))
        let draft = PeopleEvent(startDate: Date(), publicRegistrationEnabled: false)
        XCTAssertFalse(AppEvents.visible(draft))
        draft.publicRegistrationEnabled = true
        XCTAssertTrue(AppEvents.visible(draft))
    }

    func testAttendanceWindow() {
        let now = Date()
        let event = PeopleEvent(startDate: now, endDate: now.addingTimeInterval(60))
        XCTAssertTrue(AppEvents.accepts(event, now: now))
        XCTAssertFalse(AppEvents.accepts(event, now: now.addingTimeInterval(60)))
        event.registrationDeadline = now
        XCTAssertFalse(AppEvents.accepts(event, now: now))
        XCTAssertFalse(AppEvents.closed(event, now: now))
        event.registrationDeadline = nil
        event.isRegistrationOpen = false
        XCTAssertFalse(AppEvents.accepts(event, now: now))
        event.endDate = nil
        XCTAssertTrue(AppEvents.closed(event, now: now))
    }
}

extension AppEventsTests {
    func testGroupOrderIssuesIndependentPasses() throws {
        let type = TicketType(name: "VIP", cents: 1000, group: true, limit: 5)
        XCTAssertEqual(try type.total(5), 1000)
        XCTAssertEqual(try TicketType(name: "Adult", cents: 1000, group: false, limit: 5).total(5), 5000)
        XCTAssertThrowsError(try type.total(6))
        let guests = (1...5).map { Tickets.Guest(name: "Guest \($0)", email: "guest\($0)@example.org") }
        let people = try Tickets.personalize(guests, quantity: 5)
        XCTAssertEqual(Set(people.map(\.code)).count, 5)
        XCTAssertEqual(Set(people.map(\.link)).count, 5)
        var order = Tickets.Order(_id:"order", event:"event", owner:"owner", offer:type, quantity:5, amount:1000, created:Date(), state:"issued", people:people)
        order.people[1].revoked = true
        XCTAssertEqual(order.seats, 4)
        XCTAssertFalse(order.active.contains { $0.code == people[1].code })
        XCTAssertEqual(order.active.last?.code, people.last?.code)
        XCTAssertNotEqual(try Tickets.personalize(guests, quantity: 5)[1].code, people[1].code)
    }
}

import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

extension AppEventsTests {
    func testGroupBookingIntegration() async throws {
        guard let port = Environment.get("REGISTRATION_TEST_MONGO_PORT"), Int(port) != nil else {
            throw XCTSkip("Set REGISTRATION_TEST_MONGO_PORT for isolated ticket tests")
        }
        let app = Application(.testing)
        let database = "tickets_" + UUID().uuidString
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(database)"), as: .mongo)
        let mongo = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? mongo.drop().wait(); app.shutdown() }
        var deliveries = Set<String>()
        app.storage[Tickets.MailTransport.self] = { _, link in deliveries.insert(link) }
        AppEvents.register(app.grouped("app"))
        let offer = TicketType(name: "Team", cents: 0, group: true, limit: 5)
        let event = PeopleEvent(ticketTypes: [offer], title: "Test", startDate: Date().addingTimeInterval(3600), maxCapacity: 5, publicRegistrationEnabled: true)
        try await event.create(on: app.db)
        let path = "/app/events/\(try event.requireID())/tickets"
        let key = UUID().uuidString
        func post(_ input: Tickets.Input, expected: HTTPStatus = .ok) throws -> Tickets.View? {
            var result: Tickets.View?
            try app.test(.POST, path, headers: ["X-Event-Guest":key], beforeRequest: { try $0.content.encode(input) }) { res in
                XCTAssertEqual(res.status, expected, res.body.string)
                if res.status == .ok { result = try res.content.decode(Tickets.View.self) }
            }
            return result
        }
        let reserve = Tickets.Input(action:"reserve", id:nil, offer:offer, quantity:5, guests:nil, code:nil)
        let draft = try XCTUnwrap(post(reserve))
        let guests = (1...5).map { Tickets.Guest(name: "Guest \($0)", email:"g\($0)@example.org") }
        let id = UUID(uuidString:draft.id)
        let order = try XCTUnwrap(post(.init(action:"issue", id:id, offer:nil, quantity:nil, guests:guests, code:nil)))
        XCTAssertEqual(deliveries.count, 5)
        _ = try post(reserve, expected:.conflict)
        try app.test(.GET, path, headers:["X-Event-Guest":UUID().uuidString]) {
            XCTAssertTrue(try $0.content.decode([Tickets.View].self).isEmpty)
        }
        try app.test(.GET, path, headers:["X-Event-Guest":key]) {
            XCTAssertEqual(try $0.content.decode([Tickets.View].self).first?.people.filter(\.delivered).count, 5)
        }
        let first = try XCTUnwrap(order.people.first)
        let remaining = try XCTUnwrap(post(.init(action:"cancel",id:id,offer:nil,quantity:nil,guests:nil,code:UUID(uuidString:first.code))))
        XCTAssertEqual(remaining.people.count,4)
        try app.test(.GET, try XCTUnwrap(URL(string:first.link)?.path) + "/view") { XCTAssertEqual($0.status,.notFound) }
        if Environment.get("TICKET_PYTHON") != nil {
            let other = try XCTUnwrap(remaining.people.first)
            let pass = try XCTUnwrap(URL(string:other.link)?.path)
            try app.test(.GET,pass + "/view") { XCTAssertEqual($0.status,.ok); XCTAssertTrue($0.body.string.contains(other.name)) }
            try app.test(.GET,pass + "/pdf") { XCTAssertTrue($0.body.string.hasPrefix("%PDF")) }
        }
    }
}

extension AppEventsTests {
    func testAppVisibilityWindowAndDefaultPricing() throws {
        let start = Date(), end = start.addingTimeInterval(3600)
        let event = PeopleEvent(eventType: "Turnier", appVisible: true, visibleFrom: start, visibleUntil: end,
            ticketTypes: [], startDate: start, endDate: end, publicRegistrationEnabled: false)
        XCTAssertFalse(AppEvents.visible(event, now: start.addingTimeInterval(-1)))
        XCTAssertTrue(AppEvents.visible(event, now: start))
        XCTAssertFalse(AppEvents.visible(event, now: end))
        XCTAssertEqual(event.offers, [.standard])
        event.appVisible = false
        event.publicRegistrationEnabled = true
        XCTAssertFalse(AppEvents.visible(event, now: start))
        XCTAssertNoThrow(try event.validateSettings())
        event.visibleUntil = start
        XCTAssertThrowsError(try event.validateSettings())
        event.visibleUntil = nil
        event.endDate = start
        XCTAssertThrowsError(try event.validateSettings())
    }
}

extension AppEventsTests {
    func testAdminSchedulingAndTicketSettings() async throws {
        guard let port = Environment.get("REGISTRATION_TEST_MONGO_PORT"), Int(port) != nil else {
            throw XCTSkip("Set REGISTRATION_TEST_MONGO_PORT for isolated settings tests")
        }
        let app = Application(.testing)
        let database = "settings_" + UUID().uuidString
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(database)"), as: .mongo)
        let mongo = try XCTUnwrap(app.db as? MongoDatabaseRepresentable).raw
        defer { try? mongo.drop().wait(); app.shutdown() }
        AppEvents.register(app.grouped("app"))
        try PeopleEventController(path: "people-events").setupRoutes(on: app)
        let event = PeopleEvent(title: "Test", startDate: Date().addingTimeInterval(7200), publicRegistrationEnabled: false)
        try await event.create(on: app.db)
        let path = "/people-events/\(try event.requireID())"
        var settings = PeopleEventUpdateDTO()
        settings.appVisible = true
        settings.eventType = "Turnier"
        settings.visibleFrom = Date().addingTimeInterval(600)
        settings.visibleUntil = Date().addingTimeInterval(6000)
        settings.ticketTypes = [.standard, TicketType(name:"VIP",cents:1250,group:true,limit:5)]
        try app.test(.PATCH,path,beforeRequest:{try $0.content.encode(settings)}) { XCTAssertEqual($0.status,.ok) }
        try app.test(.GET,"/app/events") { XCTAssertTrue(try $0.content.decode([AppEvents.Item].self).isEmpty) }
        var patch = PeopleEventUpdateDTO()
        patch.clearFields = ["visibleFrom","visibleUntil"]
        try app.test(.PATCH,path,beforeRequest:{try $0.content.encode(patch)}) { XCTAssertEqual($0.status,.ok) }
        try app.test(.GET,"/app/events") {
            let item = try XCTUnwrap($0.content.decode([AppEvents.Item].self).first)
            XCTAssertEqual(item.eventType,"Turnier")
            XCTAssertEqual(item.ticketTypes,settings.ticketTypes)
        }
        try app.test(.GET,path+"/summary") {
            XCTAssertEqual($0.status,.ok)
            let summary = try $0.content.decode(PeopleEventSummaryDTO.self)
            XCTAssertTrue(["test","live","unconfigured","disabled"].contains(summary.cardMode))
            XCTAssertNil(summary.event.visibleFrom)
            XCTAssertNil(summary.event.visibleUntil)
        }
    }
}
