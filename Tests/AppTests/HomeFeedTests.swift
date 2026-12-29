@testable import App
import Fluent
import FluentMongoDriver
import XCTVapor

final class HomeFeedTests: XCTestCase {
    func testMatchCardLeaders() {
        let a = UUID(), b = UUID(), c = UUID(), match = UUID()
        let names = [a: "A", b: "B", c: "C"]
        func goal(_ player: UUID, own: Bool = false) -> MatchEvent {
            MatchEvent(id: UUID(), matchId: match, type: .goal, playerId: player,
                       minute: 5, name: names[player], image: nil, number: nil, ownGoal: own)
        }
        XCTAssertTrue(HomeFeed.topScorers([goal(a, own: true)], names: names).isEmpty)
        let rows = HomeFeed.topScorers([goal(c), goal(b), goal(a), goal(c), goal(b, own: true)], names: names)
        XCTAssertEqual(rows.map(\.id), [c, a])
        XCTAssertEqual(rows.compactMap(\.total), [2, 1])
    }

    func testPublishedPreviewExcerpt() {
        XCTAssertEqual(HomeFeed.previewExcerpt("Titel\n\nDer  erste\nSatz.", title: "Titel"), "Der erste Satz.")
        XCTAssertNil(HomeFeed.previewExcerpt("Titel", title: "Titel"))
        let long = HomeFeed.previewExcerpt(String(repeating: "Wien ", count: 100), title: "Titel")
        XCTAssertTrue(long?.hasSuffix("Wien…") == true)
        XCTAssertLessThanOrEqual(long?.count ?? 0, 361)
    }

    func testBackfillIsIdempotentAndPublicFeedHonorsVisibility() async throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT") else { throw XCTSkip("Isolated MongoDB required") }
        let app = Application(.testing)
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/home_feed_\(UUID().uuidString)"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        HomeFeed.register(publicRoutes: app.grouped("app"), adminRoutes: app.grouped("test-admin"))
        try await app.test(.PUT, "test-admin/home-feed/schedule", beforeRequest: { request in
            try request.content.encode(HomeFeed.Schedule(rules: [.init(kind: .newsletter, weekday: 4, hour: 12),
                                                                .init(kind: .spotlight, weekday: 4, hour: 18)]))
        }, afterResponse: { XCTAssertEqual($0.status, .ok) })
        let scheduled = try await HomeFeed.schedule(app.db)
        XCTAssertEqual(scheduled.rules.map(\.kind), [.newsletter, .spotlight])
        let league = League(state: .wien, teamcount: 2, code: "WPL", name: "Test Liga", visibility: true)
        let other = League(state: .wien, teamcount: 2, code: "WCL", name: "Andere Liga", visibility: true)
        try await league.create(on: app.db)
        try await other.create(on: app.db)
        let leagueID = try league.requireID()
        let season = Season(leagueId: leagueID, name: "2026/27", details: 0, primary: true)
        try await season.create(on: app.db)
        let seasonID = try season.requireID()
        func team(_ name: String) -> Team {
            Team(sid: name, userId: nil, leagueId: leagueID, leagueCode: "WPL", points: 0,
                 coverimg: "", logo: "", teamName: name, foundationYear: nil, membershipSince: nil,
                 averageAge: nil, coach: nil, trikot: .init(home: "", away: ""), usremail: nil, usrpass: nil, usrtel: nil)
        }
        let home = team("Heim"), away = team("Gast")
        try await home.create(on: app.db)
        try await away.create(on: app.db)
        let homeID = try home.requireID(), awayID = try away.requireID()
        let scorer = Player(sid: "test", image: nil, team_oeid: nil, email: nil, name: "Torjäger", number: "9", birthday: "",
                            teamID: homeID, nationality: "", position: "", eligibility: .Spielberechtigt, registerDate: "", identification: nil, status: true)
        try await scorer.create(on: app.db)
        let now = Date()
        let calendar = HomeFeed.calendar
        let thisWeek = try XCTUnwrap(calendar.dateInterval(of: .weekOfYear, for: now)?.start)
        let previousWeek = try XCTUnwrap(calendar.date(byAdding: .day, value: -7, to: thisWeek))
        let earlier = try XCTUnwrap(calendar.date(byAdding: .day, value: -8, to: thisWeek))
        let lastDay = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: thisWeek))
        for (index, date) in [earlier, lastDay].enumerated() {
            let game = Match(details: .init(gameday: index + 1, date: date),
                             homeTeamId: homeID, awayTeamId: awayID, homeBlanket: nil, awayBlanket: nil,
                             score: .init(home: index + 1, away: 0), status: .completed, seasonId: seasonID)
            if index == 1 { game.highlightSummaryVideoURL = "https://example.com/highlights.mp4" }
            try await game.create(on: app.db)
            for _ in 0...index {
                let goal = try MatchEvent(matchId: game.requireID(), type: .goal, playerId: scorer.requireID(), minute: 5,
                                          name: scorer.name, image: nil, number: nil)
                try await goal.create(on: app.db)
            }
        }
        let formerLeader = team("Tabellenführer")
        try await formerLeader.create(on: app.db)
        let previousResult = try Match(details: .init(gameday: 1, date: earlier),
            homeTeamId: formerLeader.requireID(), awayTeamId: awayID, homeBlanket: nil, awayBlanket: nil,
            score: .init(home: 4, away: 0), status: .completed, seasonId: seasonID)
        try await previousResult.create(on: app.db)
        let delayed = Match(details: .init(gameday: 2, date: lastDay),
            homeTeamId: awayID, awayTeamId: homeID, homeBlanket: nil, awayBlanket: nil,
            score: .init(home: 10, away: 0), status: .completed, seasonId: seasonID,
            secondHalfEndDate: thisWeek.addingTimeInterval(3600))
        try await delayed.create(on: app.db)
        let formatter = HomeFeed.formatter()
        let input = HomeFeed.Backfill(from: formatter.string(from: previousWeek),
                                      to: formatter.string(from: lastDay), leagueId: leagueID)
        for _ in 0..<2 {
            let result = try await HomeFeed.generate(input, db: app.db, now: now)
            XCTAssertEqual(result.posts, 4)
        }
        let first = try await HomeFeed.store(app.db).collection(HomeFeed.entries).find([:], as: HomeFeed.Post.self).allResults().get()
        XCTAssertEqual(first.count, 4)
        XCTAssertEqual(first.first { $0.kind == .players }?.items.first?.total, 3)
        XCTAssertEqual(first.first { $0.kind == .players }?.items.first?.gain, 2)
        XCTAssertEqual(first.first { $0.kind == .highlights }?.items.count, 1)
        let thursday = try XCTUnwrap(calendar.date(byAdding: .hour, value: 90, to: thisWeek))
        var spotlight = input
        spotlight.kinds = [.spotlight]
        _ = try await HomeFeed.generate(spotlight, db: app.db, now: now, scheduledFor: thursday)
        let picks = try await HomeFeed.store(app.db).collection(HomeFeed.entries)
            .findOne(["kind": "spotlight"], as: HomeFeed.Post.self).get()
        XCTAssertEqual(picks?.items.map(\.total), [2, 3])
        XCTAssertEqual(picks?.date, thursday)
        let groups = try await HomeFeed.weekendLeagues(week: previousWeek, leagueID: leagueID, analysis: true, db: app.db)
        XCTAssertEqual(groups.first?.games.count, 2)
        XCTAssertEqual(groups.first?.history.count, 2)
        let saturday = try XCTUnwrap(calendar.date(byAdding: .day, value: 5, to: thisWeek))
        let upcoming = Match(details: .init(gameday: 3, date: saturday), homeTeamId: homeID, awayTeamId: awayID,
                             homeBlanket: nil, awayBlanket: nil, score: .init(home: 0, away: 0), status: .pending, seasonId: seasonID)
        try await upcoming.create(on: app.db)
        let config = CommentaryConfiguration(enabled: true, model: "test", apiKey: "test")
        let mock = ColumnClient(eventLoop: app.db.eventLoop)
        do {
            try await WeeklyColumn.publish(week: thisWeek, now: thursday, db: app.db, client: mock, config: config)
            XCTFail("Unapproved copy must not be published")
        } catch let error as Abort { XCTAssertEqual(error.status, .unprocessableEntity) }
        let rejected = try await NewsItem.query(on: app.db).count()
        XCTAssertEqual(rejected, 0)
        let brand = Sponsor(name: "Coca-Cola", link: nil, logo: "https://example.com/logo.png", type: .sponsor)
        try await brand.create(on: app.db)
        let approved = ColumnClient(eventLoop: app.db.eventLoop, approve: true)
        for _ in 0..<2 {
            try await WeeklyColumn.publish(week: thisWeek, now: thursday, db: app.db, client: approved, config: config)
        }
        let articles = try await NewsItem.query(on: app.db).all()
        XCTAssertEqual(articles.count, 1)
        XCTAssertTrue(articles.first?.text?.contains("KI-generiert") == true)
        let article = try XCTUnwrap(articles.first)
        XCTAssertEqual(article.sponsoredBy, try brand.requireID())
        let articleID = try article.requireID()
        try await app.test(.GET, "app/home-feed") {
            let posts = try $0.content.decode(HomeFeed.Page.self).posts
            XCTAssertEqual(posts.first { $0.kind == .news }?.sponsoredBy, brand.id)
        }
        try NewsController(path: "news").boot(routes: app)
        try await app.test(.PATCH, "news/\(articleID)", beforeRequest: { request in
            try request.content.encode(["clearSponsor": true])
        }, afterResponse: {
            XCTAssertEqual($0.status, .ok)
            XCTAssertNil(try $0.content.decode(NewsItem.self).sponsoredBy)
        })
        try await article.delete(on: app.db)
        let recapPost = try XCTUnwrap(first.first { $0.kind == .recap })
        let recap = try XCTUnwrap(recapPost.recap)
        XCTAssertEqual(recapPost.date, thisWeek)
        XCTAssertEqual(recap.results.count, 1)
        XCTAssertEqual(recap.goals, 2)
        XCTAssertEqual(recap.matchdays, [2])
        XCTAssertEqual(recap.standings.first?.id, homeID)
        XCTAssertEqual(recap.standings.first?.total, 6)
        XCTAssertEqual(recap.standings.first?.gain, 3)
        XCTAssertEqual(recap.standings.first?.rankChange, 1)
        XCTAssertEqual(recap.matchdayScorers.first?.total, 2)
        XCTAssertEqual(recap.seasonScorers.first?.total, 3)
        try await app.test(.GET, "app/home-feed/recap/" + recapPost.id) {
            XCTAssertEqual($0.status, .ok, $0.body.string)
            XCTAssertEqual(try $0.content.decode(HomeFeed.Post.self).recap?.goals, 2)
        }
        let scoped = "app/home-feed?league_id=" + leagueID.uuidString
        try await app.test(.GET, scoped) {
            XCTAssertEqual($0.status, .ok, $0.body.string)
            let page = try $0.content.decode(HomeFeed.Page.self)
            XCTAssertEqual(Set(page.posts.map(\.kind)), [.players, .teams])
        }
        try await app.test(.GET, scoped + "&include_recaps=true") {
            XCTAssertEqual($0.status, .ok, $0.body.string)
            let page = try $0.content.decode(HomeFeed.Page.self)
            XCTAssertEqual(Set(page.posts.map(\.kind)), [.players, .teams, .recap])
        }
        _ = try await VeoVisibilityStore(database: app.db).update(.init(showVeoOnOldHomepage: nil, showVeoOnNewDashboard: nil, showVeoOnApp: true))
        try await app.test(.GET, scoped) {
            XCTAssertEqual($0.status, .ok, $0.body.string)
            XCTAssertEqual(try $0.content.decode(HomeFeed.Page.self).posts.count, 3)
        }
        let otherID = try other.requireID().uuidString
        try await app.test(.GET, "app/home-feed?league_id=" + otherID) {
            XCTAssertEqual(try $0.content.decode(HomeFeed.Page.self).posts.count, 0)
        }
        let sponsor = HomeFeed.Sponsor(key: "test-sponsor", title: "Test Sponsor", date: formatter.string(from: previousWeek),
            image: "https://example.com/image.jpg", logo: "https://example.com/logo.png", url: "https://example.com", enabled: true)
        try await app.test(.PUT, "test-admin/home-feed/sponsors", beforeRequest: { try $0.content.encode(sponsor) }) {
            XCTAssertEqual($0.status, .ok, $0.body.string)
        }
        try await app.test(.GET, "app/home-feed?league_id=" + otherID) {
            let page = try $0.content.decode(HomeFeed.Page.self)
            XCTAssertEqual(page.posts.map(\.kind), [.sponsor])
        }
        do {
            _ = try await HomeFeed.generate(.init(from: "2026-09-31"), db: app.db, now: now)
            XCTFail("An invalid date must be rejected")
        } catch let error as Abort { XCTAssertEqual(error.status, .badRequest) }
    }
}

final class WeeklyColumnTests: XCTestCase {
    func testConditionalClimbsCountOnlyStrictOvertakes() {
        let teams = [13, 12, 11, 10, 8, 7].enumerated().map {
            WeeklyColumn.Side(name: "T\($0.offset)", points: $0.element, rank: $0.offset + 1, played: 6)
        }
        let games = [WeeklyColumn.Duel(home: teams[3], away: teams[1], day: "So"),
                     WeeklyColumn.Duel(home: teams[2], away: teams[4], day: "Sa")]
        let jump = WeeklyColumn.climbs(table: teams, matches: games).first { $0.team == "T3" }
        XCTAssertEqual(jump?.places, 2)
        XCTAssertEqual(jump?.overtaken, ["T1", "T2"])
        XCTAssertTrue(WeeklyColumn.climbs(table: teams, matches: games + games).isEmpty)
    }
}

private final class ColumnClient: Client, @unchecked Sendable {
    let eventLoop: EventLoop
    let approve: Bool
    init(eventLoop: EventLoop, approve: Bool = false) {
        self.eventLoop = eventLoop
        self.approve = approve
    }
    func delegating(to eventLoop: EventLoop) -> Client { self }
    func send(_ request: ClientRequest) -> EventLoopFuture<ClientResponse> {
        let audit = request.body.map { String(decoding: $0.readableBytesView, as: UTF8.self).contains("schlussredaktion") } ?? false
        let text = audit ? "{\"approved\":\(approve)}" : #"{"title":"Heim trifft auf Gast","paragraphs":["Am Samstag spielt Heim.","Gast kommt zum Duell."]}"#
        let response: [String: Any] = ["status": "completed", "output": [["content": [["type": "output_text", "text": text]]]]]
        let data = try! JSONSerialization.data(withJSONObject: response)
        return eventLoop.makeSucceededFuture(.init(status: .ok, body: ByteBuffer(data: data)))
    }
}
