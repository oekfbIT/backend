import XCTest
@testable import App

final class NewsEngagementTests: XCTestCase {
    func testTextOnly() throws {
        XCTAssertEqual(try NewsEngagement.validatedText(["text": "  Tor! ⚽\n"]), "Tor! ⚽")
        for fields in [[:], ["text": " \n "], ["text": "ok", "image": "url"], ["text": "ok", "author": "fake"],
                       ["text": String(repeating: "a", count: 1001)]] {
            XCTAssertThrowsError(try NewsEngagement.validatedText(fields))
        }
    }

    func testPublicCommentOmitsInternalIdentity() throws {
        let entry = NewsEngagement.Entry(_id: "1", article: "news", user: "private",
            author: .init(name: "FC · Administration", image: "logo"), text: "Hello", created: Date())
        let json = try JSONEncoder().encode(NewsEngagement.Comment(entry))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(NewsEngagement.Comment(entry, viewer: "private").mine, true)
        XCTAssertEqual(NewsEngagement.Comment(entry, viewer: "another").mine, false)
        XCTAssertEqual(Set(fields.keys), ["id", "author", "text", "created"])
    }
}

import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

extension NewsEngagementTests {
    func testAnonymousCommentRejected() throws {
        let app = Application(.testing)
        defer { app.shutdown() }
        AppController(path: "app").setupNewsRoutes(on: app.grouped("app"))
        try app.test(.DELETE, "app/news/\(UUID())/comments/example") { response in
            XCTAssertEqual(response.status, .unauthorized)
        }
        try app.test(.POST, "app/news/\(UUID())/comments") { response in
            XCTAssertEqual(response.status, .unauthorized)
        }
    }

    func testNewsPersistenceAndRoles() async throws {
        guard let port = Environment.get("NEWS_TEST_MONGO_PORT"), Int(port) != nil else {
            throw XCTSkip("Set NEWS_TEST_MONGO_PORT for isolated MongoDB")
        }
        let app = Application(.testing)
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/news_test_\(UUID())"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        try await NewsEngagementIndexes().prepare(on: app.db)
        let article = NewsItem(title: "Test")
        try await article.create(on: app.db)
        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.parameters.set("id", to: try article.requireID().uuidString)
        req.headers.add(name: "X-News-Guest", value: UUID().uuidString)
        try req.content.encode(NewsEngagement.Like(liked: true))
        _ = try await NewsEngagement.like(req)
        _ = try await NewsEngagement.like(req)
        let guest = try await NewsEngagement.summary(req)
        XCTAssertEqual(guest.likes, 1)
        let counts = try await NewsEngagement.likeCounts(req)
        XCTAssertEqual(counts, [try article.requireID().uuidString.lowercased(): 1])
        XCTAssertTrue(guest.liked)
        XCTAssertNil(guest.author)
        try req.content.encode(NewsEngagement.Like(liked: false))
        _ = try await NewsEngagement.like(req)
        let after = try await NewsEngagement.summary(req)
        XCTAssertEqual(after.likes, 0)
        let removed = try await NewsEngagement.likeCounts(req)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertFalse(after.liked)

        func user(_ type: UserType) -> User {
            User(id: UUID(), userID: "test", type: type, firstName: "Hidden", lastName: "Owner",
                 email: "test@example.com", passwordHash: "unused")
        }
        let lead = user(.team)
        let team = Team(sid: "club", userId: lead.id, leagueId: UUID(), leagueCode: nil, points: 0,
                        coverimg: "", logo: "logo", teamName: "FC", foundationYear: nil, membershipSince: nil,
                        averageAge: nil, coach: nil, trikot: Trikot(home: "", away: ""), usremail: nil, usrpass: nil, usrtel: nil)
        try await team.create(on: app.db)
        let teamID = try team.requireID()
        req.headers.add(name: "X-News-Team", value: teamID.uuidString)
        try req.content.encode(["text": " Hello "])
        for invalid in [user(.admin), user(.team), user(.referee)] {
            req.auth.login(invalid)
            do { _ = try await NewsEngagement.post(req); XCTFail("Unexpected access") }
            catch let error as Abort { XCTAssertEqual(error.status, .forbidden) }
        }
        req.auth.login(lead)
        let first = try await NewsEngagement.post(req)
        XCTAssertEqual(first.author.name, "FC · Administration")
        XCTAssertEqual(first.author.image, "logo")
        XCTAssertEqual(first.text, "Hello")

        let account = user(.player)
        let player = Player(sid: "P1", image: "photo", team_oeid: nil, email: nil, name: "Player", number: "1",
                            birthday: "", teamID: teamID, nationality: "", position: "", eligibility: .Spielberechtigt,
                            registerDate: "", identification: nil, status: true)
        try await player.create(on: app.db)
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: player.requireID(),
                                                           fields: ["userId": try account.requireID().uuidString])
        req.auth.login(account)
        for _ in 0..<30 { _ = try await NewsEngagement.post(req) }
        let page = try await NewsEngagement.list(req)
        XCTAssertEqual(page.items.count, 30)
        XCTAssertEqual(page.items.first?.author.name, "Player")
        XCTAssertEqual(page.items.first?.author.image, "photo")
        req.url = URI(string: "/?before=" + (try XCTUnwrap(page.next)))
        let older = try await NewsEngagement.list(req)
        XCTAssertEqual(older.items.map(\.id), [first.id])
        XCTAssertNil(older.next)
        req.parameters.set("commentID", to: first.id)
        do { _ = try await NewsEngagement.remove(req); XCTFail("Deleted another user's comment") }
        catch let error as Abort { XCTAssertEqual(error.status, .notFound) }
        req.auth.login(lead)
        let status = try await NewsEngagement.remove(req)
        XCTAssertEqual(status, .noContent)
        let remaining = try await NewsEngagement.list(req)
        XCTAssertTrue(remaining.items.isEmpty)
    }
}
