@testable import App
import XCTVapor

final class LeaguePlacesTests: XCTestCase {
    func testLeagueSettingsAndWireFormat() throws {
        let league = League()
        league.name = "Testliga"
        try league.configurePlaces(up: nil, down: nil, size: 12)
        XCTAssertEqual(league.promotionPlaces, 3)
        XCTAssertEqual(league.relegationPlaces, 2)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let patch = try decoder.decode(AdminController.PatchLeagueRequest.self,
                                       from: Data(#"{"promotion_places":0}"#.utf8))
        try league.configurePlaces(up: patch.promotionPlaces, down: patch.relegationPlaces, size: 12)
        XCTAssertEqual(league.promotionPlaces, 0)
        XCTAssertEqual(league.relegationPlaces, 2)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(league)
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(response["promotion_places"] as? Int, 0)
        XCTAssertEqual(response["relegation_places"] as? Int, 2)
        XCTAssertThrowsError(try league.configurePlaces(up: -1, down: 0, size: 12))
        XCTAssertThrowsError(try league.configurePlaces(up: 8, down: 5, size: 12))
    }
}
