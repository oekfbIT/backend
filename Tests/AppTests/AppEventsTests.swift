import XCTest
@testable import App

final class AppEventsTests: XCTestCase {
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
