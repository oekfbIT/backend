import XCTest
@testable import App

final class HelpTopicTests: XCTestCase {
    func testPublicCatalog() throws {
        let topics = HelpTopic.catalog
        XCTAssertEqual(Set(topics.map(\.id)).count, 6)
        XCTAssertEqual(topics.first?.id, "spielerkonto-wiederherstellen")
        for topic in topics {
            XCTAssertFalse(topic.terms.isEmpty)
            let data = try JSONEncoder().encode(topic)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(object.keys), ["id", "terms"])
        }
    }
}
