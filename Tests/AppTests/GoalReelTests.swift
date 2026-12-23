@testable import App
import XCTest

final class GoalReelTests: XCTestCase {
    func testUsesRecordedPreviousScoreForGoalAndOwnGoal() {
        let before = Score(home: 1, away: 1)
        let after = Score(home: 1, away: 2)
        XCTAssertEqual(GoalReelMetadata.scoreBefore(after: after, previous: before, side: .away, ownGoal: false), before)
        XCTAssertEqual(GoalReelMetadata.scoreBefore(after: after, previous: before, side: .home, ownGoal: true), before)
    }

    func testFallsBackOnlyWhenScoringSideOrFirstGoalIsKnown() {
        XCTAssertEqual(GoalReelMetadata.scoreBefore(after: .init(home: 2, away: 1), previous: nil, side: .home, ownGoal: false), .init(home: 1, away: 1))
        XCTAssertEqual(GoalReelMetadata.scoreBefore(after: .init(home: 0, away: 1), previous: nil, side: nil, ownGoal: true), .init(home: 0, away: 0))
        XCTAssertNil(GoalReelMetadata.scoreBefore(after: .init(home: 2, away: 1), previous: nil, side: .home, ownGoal: true))
        XCTAssertNil(GoalReelMetadata.scoreBefore(after: .init(home: 2, away: 1), previous: nil, side: nil, ownGoal: false))
    }
}
