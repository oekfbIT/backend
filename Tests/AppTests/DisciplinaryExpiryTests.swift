@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class DisciplinaryExpiryTests: XCTestCase {
    func testSubjectNoticeIncludesRecordedDates() {
        let issued = Date(timeIntervalSince1970: 1_800_000_000)
        let deadline = issued.addingTimeInterval(3600)
        let received = issued.addingTimeInterval(1800)
        let closed = deadline.addingTimeInterval(15)
        let author = UUID(), team = UUID()
        let verdict = DisciplinaryVerdict(kind: .warning, reason: "Test", amountCents: nil, startsAt: nil, endsAt: nil)
        let subject = DisciplinarySubject(playerId: UUID(), teamId: team, name: "Player", number: 9, side: .home,
                                          provisional: .init(verdict: verdict, issuedAt: issued, authorId: author),
                                          replyBy: deadline,
                                          reply: .init(text: "Response", receivedAt: received, authorId: team),
                                          final: .init(verdict: verdict, issuedAt: closed, authorId: author),
                                          closedOnReplyExpiryAt: closed)
        let notice = DisciplineRoutes.SubjectNotice(subject)
        XCTAssertEqual(notice.provisionalIssuedAt, issued)
        XCTAssertEqual(notice.replyBy, deadline)
        XCTAssertEqual(notice.replyReceivedAt, received)
        XCTAssertEqual(notice.finalIssuedAt, closed)
        XCTAssertEqual(notice.closedOnReplyExpiryAt, closed)
    }

    func testClosesExpiredDecisionsAndKeepsOriginalTermsAndReplies() async throws {
        guard let uri = Environment.get("DISCIPLINE_TEST_MONGO_URI"),
              var connection = URLComponents(string: uri),
              connection.scheme == "mongodb", connection.host == "127.0.0.1" || connection.host == "localhost" else {
            throw XCTSkip("Use an isolated local MongoDB.")
        }
        let app = Application(.testing)
        let database = "oekfb_expiry_test_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        connection.path = "/" + database
        let testURI = try XCTUnwrap(connection.string)
        try app.databases.use(.mongo(connectionString: testURI), as: .mongo)
        let service = DisciplineService(db: app.db)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let staff = UUID(), team = UUID()
        let verdict = DisciplinaryVerdict(kind: .fine, reason: "Test", amountCents: 2_500, startsAt: nil, endsAt: nil)
        let proposed = DisciplinaryDecision(verdict: verdict, issuedAt: now.addingTimeInterval(-3600), authorId: staff)
        func subject(deadline: Date, replied: Bool = false) -> DisciplinarySubject {
            .init(playerId: UUID(), teamId: team, name: "Test", number: 2, side: .home,
                  provisional: proposed, replyBy: deadline,
                  reply: replied ? .init(text: "Response", receivedAt: deadline.addingTimeInterval(-10), authorId: team) : nil)
        }

        let mixed = UUID(), onlyExpired = UUID()
        let expired = subject(deadline: now)
        let responded = subject(deadline: now, replied: true)
        let future = subject(deadline: now.addingTimeInterval(60))
        let cases = try service.collection(Strafsenat.schema)
        for (caseId, subjects) in [(mixed, [expired, responded, future]), (onlyExpired, [expired])] {
            let review = DisciplinaryReview(recordingId: nil, incidentType: nil, minute: nil, subjects: subjects)
            try await cases.insert(["_id": caseId.uuidString, "offen": true, "review": BSONEncoder().encode(review)]).get()
        }
        try await service.closeExpiredReplies(at: now, logger: app.logger)
        try await service.closeExpiredReplies(at: now.addingTimeInterval(15), logger: app.logger)

        let mixedRecord = try await service.review(mixed)
        let closed = try XCTUnwrap(mixedRecord?.subjects.first)
        XCTAssertEqual(closed.closedOnReplyExpiryAt, now)
        XCTAssertEqual(closed.final?.verdict, verdict)
        XCTAssertEqual(closed.final?.authorId, staff)
        XCTAssertEqual(mixedRecord?.subjects[1].final?.verdict, verdict)
        XCTAssertEqual(mixedRecord?.subjects[1].closedOnReplyExpiryAt, now)
        XCTAssertEqual(mixedRecord?.subjects[1].reply?.text, "Response")
        XCTAssertNil(mixedRecord?.subjects[2].final)
        let record = try await cases.findOne(["_id": onlyExpired.uuidString]).get()
        XCTAssertEqual(record?["offen"] as? Bool, false)
        let closedReview = try await service.review(onlyExpired)
        XCTAssertEqual(closedReview?.version, 1)
    }
}
