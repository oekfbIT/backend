@testable import App
import Fluent
import FluentMongoDriver
import MongoKitten
import XCTVapor

final class DisciplinaryExpiryTests: XCTestCase {
    func testSuspensionStartsOnIssueButFineNeedsFinalVerdict() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let verdict = DisciplinaryVerdict(kind: .suspension, reason: "Test", amountCents: 2_500,
            startsAt: now.addingTimeInterval(3600), endsAt: now.addingTimeInterval(7200))
        let effective = try verdict.effectiveProvisionally(at: now)
        XCTAssertEqual(effective.startsAt, now)
        XCTAssertEqual(effective.endsAt, verdict.endsAt)
        let decision = DisciplinaryDecision(verdict: effective, issuedAt: now, authorId: UUID())
        var subject = DisciplinarySubject(playerId: UUID(), teamId: UUID(), name: "Player", number: 9,
                                         side: .home, provisional: decision)
        XCTAssertNil(subject.fineBookings)
        subject.assessFine(effective, at: now)
        subject.final = decision
        subject.assessFine(effective, at: now)
        XCTAssertEqual(subject.fineBookings?.map(\.deltaCents), [2500])
        subject.assessFine(.init(kind: .dismissed, reason: "Corrected", amountCents: nil,
                                startsAt: nil, endsAt: nil), at: now)
        XCTAssertEqual(subject.fineBookings?.map(\.deltaCents), [2500, -2500])
    }

    func testDepartureDismissesSuspensionWithoutCreatingDebt() {
        let now = Date()
        let author = UUID()
        let ban = DisciplinaryVerdict(kind: .suspension, reason: "Test", amountCents: nil,
            startsAt: now, endsAt: now.addingTimeInterval(3600))
        var subject = DisciplinarySubject(playerId: UUID(), teamId: UUID(), name: "Player", number: 9,
            side: .home, provisional: .init(verdict: ban, issuedAt: now, authorId: author))
        subject.closeOnDeparture(at: now, actor: author)
        XCTAssertEqual(subject.final?.verdict.kind, .dismissed)
        XCTAssertNil(subject.fineBookings)
        let review = DisciplinaryReview(recordingId: nil, incidentType: nil, minute: nil, subjects: [subject])
        XCTAssertTrue(PlayerAccounts.decisions(review, for: subject.playerId).isEmpty)
    }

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

    func testPendingLineupRemovalRespectsFixtureScopeAndHistory() async throws {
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
        app.databases.middleware.use(PlayerLineupMiddleware(), on: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }


        let team = UUID(), id = UUID(), other = UUID()
        let player = Player(id: id, sid: "1", image: nil, team_oeid: nil, email: nil, name: "Test", number: "1",
            birthday: "", teamID: team, nationality: "", position: "", eligibility: .Spielberechtigt,
            registerDate: "", identification: nil, status: true, bank: false)
        try await player.create(on: app.db)
        let sheet = Blankett(name: "Team", dress: nil, logo: nil, players: [id, other].map {
            PlayerOverview(id: $0, sid: "1", name: "Test", number: 1)
        })
        let home = UUID(), away = UUID(), done = UUID()
        for fixture in [home, away, done] {
            let match = Match(id: fixture, details: MatchDetails(gameday: 1),
                homeTeamId: fixture == away ? UUID() : team, awayTeamId: fixture == away ? team : UUID(),
                homeBlanket: fixture == away ? nil : sheet, awayBlanket: fixture == away ? sheet : nil,
                score: Score(home: 0, away: 0), status: fixture == done ? .done : .pending)
            try await match.create(on: app.db)
        }
        func ids(_ fixture: UUID) async throws -> [UUID] {
            let match = try await Match.find(fixture, on: app.db)
            return (match?.homeBlanket ?? match?.awayBlanket)?.players.map(\.id) ?? []
        }
        try await PendingLineups(db: app.db).remove(id, fixtures: [home])
        let first = try await ids(home)
        let untouched = try await ids(away)
        XCTAssertEqual(first, [other])
        XCTAssertEqual(untouched, [id, other])
        player.eligibility = .Gesperrt
        try await player.update(on: app.db)
        let second = try await ids(away)
        let history = try await ids(done)
        XCTAssertEqual(second, [other])
        XCTAssertEqual(history, [id, other])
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
        let bookedTeam = Team(id: team, sid: "TEST", userId: nil, leagueId: nil, leagueCode: nil,
            points: 0, coverimg: "", logo: "", teamName: "Test Team", foundationYear: nil, membershipSince: nil,
            averageAge: "0", coach: nil, captain: nil, trikot: Trikot(home: "", away: ""), balance: 10,
            usremail: nil, usrpass: nil, usrtel: nil)
        try await bookedTeam.create(on: app.db)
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
        XCTAssertTrue(closedReview?.subjects.allSatisfy { $0.fineBookings == nil } == true)
        let balance = try await Team.find(team, on: app.db)?.balance
        XCTAssertEqual(balance, -65)
        let invoices = try await Rechnung.query(on: app.db).filter(\.$team.$id == team).all()
        XCTAssertEqual(invoices.count, 3)
        XCTAssertTrue(invoices.allSatisfy { $0.summ == -25 && $0.status == .bezahlt && $0.topay == 0 })

        let reversed = DisciplinaryVerdict(kind: .dismissed, reason: "Corrected", amountCents: nil,
                                          startsAt: nil, endsAt: nil)
        try await service.change(onlyExpired) { review in
            review.subjects[0].assessFine(reversed, at: now)
            review.subjects[0].final = .init(verdict: reversed, issuedAt: now, authorId: staff)
        }
        try await service.syncFines(onlyExpired)
        try await service.syncFines(onlyExpired)
        let adjustedBalance = try await Team.find(team, on: app.db)?.balance
        let adjustedInvoices = try await Rechnung.query(on: app.db).filter(\.$team.$id == team).all()
        XCTAssertEqual(adjustedBalance, -40)
        XCTAssertEqual(adjustedInvoices.filter { $0.summ == 25 }.count, 1)

        let personalCase = UUID()
        var departing = subject(deadline: now.addingTimeInterval(60))
        let fixture = UUID()
        departing.provisional = .init(verdict: .init(kind: .suspension, reason: "Test", amountCents: 2500,
            startsAt: nil, endsAt: nil, matchCount: 1, matchIds: [fixture]), issuedAt: now, authorId: staff, competitionId: UUID())
        try await service.collection(Player.schema).insert(["_id": departing.playerId.uuidString]).get()
        let personalReview = DisciplinaryReview(recordingId: nil, incidentType: nil, minute: nil, subjects: [departing])
        try await cases.insert(["_id": personalCase.uuidString, "offen": true, "review": BSONEncoder().encode(personalReview)]).get()
        try await service.projectSuspensions(personalCase, review: personalReview)
        let suspensions = DisciplinarySuspensions(db: app.db)
        let blocked = try await suspensions.playersBlocked(for: fixture, at: now)
        XCTAssertEqual(blocked, [departing.playerId])
        let wallet = PlayerDebtWallet(db: app.db)
        try await service.closeDepartureCases(playerID: departing.playerId, teamID: team, actor: staff)
        let beforeFinal = try await wallet.state(for: departing.playerId).balance
        let pending = try await wallet.hasPendingPersonalFine(for: departing.playerId)
        XCTAssertEqual(beforeFinal, -2500)
        XCTAssertFalse(pending)
        let released = try await suspensions.playersBlocked(for: fixture, at: now)
        XCTAssertTrue(released.isEmpty)
        let departureReview = try await service.review(personalCase)
        XCTAssertEqual(departureReview?.subjects.first?.final?.verdict.kind, .fine)
        XCTAssertNil(departureReview?.subjects.first?.replyBy)
        try await service.closeDepartureCases(playerID: departing.playerId, teamID: team, actor: staff)

        let later = now.addingTimeInterval(90)
        try await service.closeExpiredReplies(at: later, logger: app.logger)
        try await service.syncFines(personalCase)
        let afterFinal = try await wallet.state(for: departing.playerId).balance
        // The other future subject's fine is still the team's responsibility.
        let teamAfterFinal = try await Team.find(team, on: app.db)?.balance
        XCTAssertEqual(teamAfterFinal, -65)
        XCTAssertEqual(afterFinal, -2500)

        try await wallet.book(playerID: departing.playerId, key: "stripe-test-first", delta: 1000)
        try await wallet.book(playerID: departing.playerId, key: "stripe-test-first", delta: 1000)
        let afterPartial = try await wallet.state(for: departing.playerId).balance
        XCTAssertEqual(afterPartial, -1500)
        do {
            try await wallet.requireClear(departing.playerId)
            XCTFail("Partial repayment lifted the hold")
        } catch let error as Abort {
            XCTAssertEqual(error.status, .forbidden)
        }
        do {
            try await wallet.book(playerID: departing.playerId, key: "manual-over", delta: 1501, admin: staff,
                                  reference: "ref", expectedBalance: -1500)
            XCTFail("Overpayment allowed")
        } catch let error as Abort { XCTAssertEqual(error.status, .badRequest) }
        for _ in 0..<2 {
            try await wallet.book(playerID: departing.playerId, key: "manual-test", delta: 1500, admin: staff,
                                  reference: "ref", expectedBalance: -1500)
        }
        let ledger = try await wallet.ledger(for: departing.playerId)
        XCTAssertEqual(ledger.entries.map(\.amountMinor), [1500, 1000, -2500])
        XCTAssertEqual(ledger.entries.first?.adminId, staff)
        try await wallet.requireClear(departing.playerId)
        let afterRepayment = try await wallet.state(for: departing.playerId).balance
        XCTAssertEqual(afterRepayment, 0)

        var legacy = departing
        legacy.personalFine = true
        let legacyID = UUID()
        let legacyReview = DisciplinaryReview(recordingId: nil, incidentType: nil, minute: nil, subjects: [legacy])
        try await cases.insert(["_id": legacyID.uuidString, "offen": true, "review": BSONEncoder().encode(legacyReview)]).get()
        for _ in 0..<2 { try await service.closeExpiredReplies(at: now, logger: app.logger) }
        let recovered = try await service.review(legacyID)
        XCTAssertNotNil(recovered?.subjects.first?.closedOnDepartureAt)
        let debt = try await wallet.state(for: legacy.playerId)
        XCTAssertEqual(debt.balance, -2500)
        let remaining = try await suspensions.playersBlocked(for: fixture, at: now)
        XCTAssertTrue(remaining.isEmpty)
    }
}
