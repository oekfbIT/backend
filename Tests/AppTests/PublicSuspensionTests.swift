@testable import App
import XCTVapor

final class PublicSuspensionTests: XCTestCase {
    private let team = UUID()
    private let opponent = UUID()
    private let player = UUID()
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func match(_ offset: TimeInterval, _ status: GameStatus) -> Match {
        Match(id: UUID(), details: .init(gameday: 1, date: base.addingTimeInterval(offset), stadium: nil, location: nil),
              homeTeamId: team, awayTeamId: opponent, homeBlanket: nil, awayBlanket: nil,
              score: .init(home: 0, away: 0), status: status)
    }

    func testPublicRoutesValidateScopeIDs() throws {
        let app = Application(.testing)
        defer { app.shutdown() }
        try app.register(collection: ClientController(path: "webClient"))
        for scope in ["team", "league"] {
            try app.test(.GET, "webClient/suspensions/\(scope)/not-a-uuid") { response in
                XCTAssertEqual(response.status, .badRequest)
            }
        }
    }

    func testExactSelectedFixturesIncludePastAndUpcomingButNotCancelled() {
        let past = match(10, .done)
        let future = match(100, .pending)
        let other = match(70, .pending)
        let cancelled = match(50, .cancelled)
        let record = SuspensionRecord(id: "case", playerId: player, caseId: nil, source: "strafsenat",
                                      startsAt: base, endsAt: nil, matchCount: 3,
                                      matchIds: [future.id!, past.id!, cancelled.id!])
        let result = ClientController.publicBlockedFixtures(record, matches: [other, future, cancelled, past], now: base.addingTimeInterval(60))
        XCTAssertEqual(result.compactMap(\.id), [past.id!, future.id!])
    }

    func testCountSentenceUsesServedMatchesThenScheduledMatches() {
        let before = match(-10, .done)
        let served = match(10, .done)
        let cancelled = match(20, .cancelled)
        let next = match(100, .pending)
        let later = match(200, .pending)
        let record = SuspensionRecord(id: "count", playerId: player, caseId: nil, source: "strafsenat",
                                      startsAt: base, endsAt: nil, matchCount: 2)
        let result = ClientController.publicBlockedFixtures(record, matches: [next, before, cancelled, later, served], now: base.addingTimeInterval(60))
        XCTAssertEqual(result.compactMap(\.id), [served.id!, next.id!])
    }

    func testDateSentenceDoesNotGuessMatchesWhenStartIsUnknown() {
        let before = match(-10, .done)
        let inside = match(10, .done)
        let after = match(80, .pending)
        let end = base.addingTimeInterval(60)
        let dated = SuspensionRecord(id: "date", playerId: player, caseId: nil, source: "strafsenat", startsAt: base, endsAt: end)
        let legacy = SuspensionRecord(id: "old", playerId: player, caseId: nil, source: "legacy", startsAt: nil, endsAt: end)
        XCTAssertEqual(ClientController.publicBlockedFixtures(dated, matches: [before, inside, after], now: end).compactMap(\.id), [inside.id!])
        XCTAssertTrue(ClientController.publicBlockedFixtures(legacy, matches: [before, inside, after], now: end).isEmpty)
    }

    func testPublicSuspensionEndNormalizesLegacyViennaWallTime() throws {
        let formatter = ISO8601DateFormatter()
        let summer = try XCTUnwrap(formatter.date(from: "2027-06-30T23:00:00Z"))
        let winter = try XCTUnwrap(formatter.date(from: "2027-01-31T23:00:00Z"))
        let legacy = SuspensionRecord(id: "old", playerId: player, caseId: nil, source: "legacy", startsAt: nil, endsAt: summer)
        let automatic = SuspensionRecord(id: "card", playerId: player, caseId: nil, source: "yellowCard", startsAt: base, endsAt: winter)
        let decision = SuspensionRecord(id: "case", playerId: player, caseId: nil, source: "strafsenat", startsAt: base, endsAt: summer)
        XCTAssertEqual(ClientController.publicSuspensionEnd(legacy), summer.addingTimeInterval(-7200))
        XCTAssertEqual(ClientController.publicSuspensionEnd(automatic), winter.addingTimeInterval(-3600))
        XCTAssertEqual(ClientController.publicSuspensionEnd(decision), summer)
    }

    func testTeamHistoryClassifiesAutomaticAndUpcomingSuspensions() {
        let legacy = SuspensionRecord(id: "card", playerId: player, caseId: nil, source: "yellowCard",
                                     startsAt: base.addingTimeInterval(-3600), endsAt: base)
        XCTAssertEqual(DisciplineRoutes.suspensionHistoryStatus(legacy, remaining: nil, eligibility: .Spielberechtigt,
                                                               now: base, legacyNow: base), .past)
        let planned = SuspensionRecord(id: "future", playerId: player, caseId: nil, source: "strafsenat",
                                      startsAt: base.addingTimeInterval(3600), endsAt: nil, matchCount: 2)
        XCTAssertEqual(DisciplineRoutes.suspensionHistoryStatus(planned, remaining: 2, eligibility: .Spielberechtigt,
                                                               now: base, legacyNow: base), .upcoming)
        XCTAssertEqual(DisciplineRoutes.suspensionHistoryStatus(planned, remaining: 0, eligibility: .Spielberechtigt,
                                                               now: base, legacyNow: base), .past)
    }
}
