@testable import App
import XCTest

final class RefereeResetTests: XCTestCase {
    func testReplayRequiresFreshSubmissionEvenWhenAlreadyPaid() {
        let match = Match()
        match.status = .first
        match.paid = true
        match.bericht = "Previous report"
        match.reportSubmission = "incident"
        match.reportSubmittedAt = Date()
        match.clearSubmittedReport()
        XCTAssertNil(match.bericht)
        XCTAssertNil(match.reportSubmission)
        XCTAssertNil(match.reportSubmittedAt)
        XCTAssertEqual(match.paid, true)
        for phase in [GameStatus.pending, .first, .halftime, .second, .completed, .abbgebrochen] {
            match.status = phase
            XCTAssertFalse(match.hasSubmittedReport)
        }
        match.reportSubmittedAt = Date()
        XCTAssertTrue(match.hasSubmittedReport)
    }

    func testResetScopesAndScore() {
        let match = Match()
        let id = UUID()
        let first = MatchEvent(id: UUID(), matchId: id, type: .goal, playerId: nil, minute: 26, name: nil, image: nil, number: nil, assign: .home)
        first.recordedHalf = 1
        let assist = MatchEvent(id: UUID(), matchId: id, type: .assist, playerId: nil, minute: 26, name: nil, image: nil, number: nil, goalEventId: first.id)
        let second = MatchEvent(id: UUID(), matchId: id, type: .goal, playerId: nil, minute: 25, name: nil, image: nil, number: nil, assign: .away)
        let events = [first, assist, second]
        XCTAssertEqual(AppController.eventsToReset(events, half: 1).map(\.id), [first.id, assist.id])
        XCTAssertEqual(AppController.eventsToReset(events, half: 2).map(\.id), [second.id])
        XCTAssertEqual(AppController.eventsToReset(events, half: nil).count, 3)
        AppController.rebuildResult(match, keeping: [first, assist])
        XCTAssertEqual(match.score.home, 1)
        XCTAssertEqual(match.score.away, 0)
        AppController.rebuildResult(match, keeping: [])
        XCTAssertEqual(match.score.home, 0)
    }
}
