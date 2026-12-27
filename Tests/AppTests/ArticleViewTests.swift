@testable import App
import XCTVapor

final class ArticleViewTests: XCTestCase {
    func testTotalsRequireAuthentication() throws {
        let app = Application(.testing)
        defer { app.shutdown() }
        try app.register(collection: AdminController(path: "admin"))
        try app.test(.GET, "admin/news/views", afterResponse: { response in
            XCTAssertEqual(response.status, .unauthorized)
        })
    }

    func testClientFetchesAndProxyOptOut() {
        let app = Application(.testing)
        defer { app.shutdown() }
        XCTAssertTrue(ArticleViews.shouldCount(Request(application: app, on: app.eventLoopGroup.next())))
        XCTAssertFalse(ArticleViews.shouldCount(Request(application: app, method: .HEAD, on: app.eventLoopGroup.next())))
        XCTAssertFalse(ArticleViews.shouldCount(Request(application: app, url: "/news/detail/id?track=false", on: app.eventLoopGroup.next())))
    }

    func testPublicContentCannotExposeOrSetViews() throws {
        let input = Data(#"{"title":"Test","viewCount":123}"#.utf8)
        let item = try JSONDecoder().decode(NewsItem.self, from: input)
        let result = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any]
        XCTAssertEqual(result?["title"] as? String, "Test")
        XCTAssertNil(result?["viewCount"])
    }
}
