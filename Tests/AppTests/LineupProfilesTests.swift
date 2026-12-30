import XCTest
@testable import App

final class LineupProfilesTests: XCTestCase {
    let entry = PlayerOverview(id: UUID(), sid: "23", name: "Player", number: 9,
                               image: "old.jpg", eligibility: .Warten, yellowCard: 1)

    func testLiveProfilePreservesMatchDataAndSuspensionTakesPriority() throws {
        let profiles = LineupProfiles(byID: [entry.id: .init(image: "new.png", eligibility: .Spielberechtigt)])
        let result = try XCTUnwrap(profiles.resolved([entry]).first)
        XCTAssertEqual(result.image, "new.png")
        XCTAssertEqual(result.eligibility, .Spielberechtigt)
        XCTAssertEqual(result.sid, entry.sid)
        XCTAssertEqual(result.name, entry.name)
        XCTAssertEqual(result.number, entry.number)
        XCTAssertEqual(result.yellowCard, 1)
        XCTAssertEqual(profiles.resolved([entry], suspended: [entry.id]).first?.eligibility, .Gesperrt)
    }

    func testMissingProfileAndDeletedPhotoNeverRestoreSnapshot() throws {
        let profiles = LineupProfiles(byID: [entry.id: .init(image: nil, eligibility: .Abgelehnt)])
        XCTAssertNil(try XCTUnwrap(profiles.resolved([entry]).first).image)
        let missing = try XCTUnwrap(LineupProfiles(byID: [:]).resolved([entry]).first)
        XCTAssertNil(missing.image)
        XCTAssertNil(missing.eligibility)
        XCTAssertEqual(missing.id, entry.id)
    }

    func testStorageStripsDynamicFields() throws {
        let sheet = Blankett(name: nil, dress: nil, logo: nil, players: [entry])
        let stored = try XCTUnwrap(sheet.forStorage().players.first)
        XCTAssertNil(stored.image)
        XCTAssertNil(stored.eligibility)
        XCTAssertEqual(stored.number, entry.number)
        XCTAssertEqual(sheet.players.first?.image, "old.jpg")
    }
}
