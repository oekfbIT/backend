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
