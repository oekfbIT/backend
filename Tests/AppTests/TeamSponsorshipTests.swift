import XCTest
import XCTVapor
import Vapor
import MongoKitten
import FluentMongoDriver
import Fluent
@testable import App

final class TeamSponsorshipTests: XCTestCase {
    func testCompleteRouterRegistersSponsorRoutes() throws {
        let app = Application(.testing)
        defer { app.shutdown() }
        try routes(app)
        try app.test(.GET, "status") { response in
            XCTAssertEqual(response.status, .ok)
        }
    }

    func testSponsorshipWindowOutlastsLastScheduledFixture() throws {
        let calendar = TransferCalendar.calendar
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 8, day: 1)))
        let lastFixture = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 12)))
        let season = Season(name: "2026/27", details: 0, primary: true, startDate: start, endDate: lastFixture)
        let window = try XCTUnwrap(TeamSponsorship.sponsorshipWindow(for: season))
        XCTAssertEqual(window.start, start)
        XCTAssertEqual(window.end, calendar.date(from: DateComponents(year: 2027, month: 6, day: 1)))
        XCTAssertGreaterThan(window.end, lastFixture)
    }

    func testDefaultTariffAndValidation() throws {
        let tariff = TeamSponsorTariff()
        XCTAssertEqual(tariff.priceMinor, 10000)
        XCTAssertEqual(tariff.maximumSlots, 6)
        XCTAssertNoThrow(try tariff.validate())
        XCTAssertThrowsError(try TeamSponsorTariff(priceMinor: -1).validate())
        XCTAssertThrowsError(try TeamSponsorTariff(maximumSlots: 31).validate())
    }

    func testCreativeURLsMustBeHTTPS() throws {
        XCTAssertNoThrow(try TeamSponsorCreative(name: "Example", link: "https://example.com", logo: "https://example.com/logo.png", type: .partner).validate())
        XCTAssertThrowsError(try TeamSponsorCreative(name: "Example", link: "javascript:alert(1)", logo: "https://example.com/logo.png", type: .sponsor).validate())
        XCTAssertThrowsError(try TeamSponsorCreative(name: "Example", link: "https://example.com", logo: "data:image/png;base64,abc", type: .sponsor).validate())
    }

    func testSeasonStorageRoundTripAndLegacyTeam() throws {
        let empty = try BSONDecoder().decode(TeamSponsorship.StoredSeasons.self, from: [:])
        XCTAssertNil(empty.teamSponsorSeasons)
        let id = UUID(), invoice = UUID()
        let season = TeamSponsorSeason(seasonID: id, slots: [.init(id: UUID(), complimentary: false, invoiceID: invoice, grantedBy: nil, creative: nil)])
        let document = try BSONEncoder().encode(TeamSponsorship.StoredSeasons(teamSponsorSeasons: [season]))
        let decoded = try BSONDecoder().decode(TeamSponsorship.StoredSeasons.self, from: document)
        XCTAssertEqual(decoded.teamSponsorSeasons?.first?.seasonID, id)
        XCTAssertEqual(decoded.teamSponsorSeasons?.first?.slots.first?.invoiceID, invoice)
    }
    func testMongoPurchaseRetryAndComplimentarySlots() async throws {
        guard let port = Environment.get("SPONSOR_TEST_MONGO_PORT"), Int(port) != nil else {
            throw XCTSkip("Set SPONSOR_TEST_MONGO_PORT for an isolated local MongoDB.")
        }
        let app = Application(.testing)
        let databaseName = "sponsor_test_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/\(databaseName)"), as: .mongo)
        app.databases.middleware.use(TeamBalanceWriteMiddleware(), on: .mongo)
        app.databases.middleware.use(StripeInvoiceProtectionMiddleware(), on: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        let leagueID = UUID(), seasonID = UUID()
        let season = Season(id: seasonID, leagueId: leagueID, name: "Test season", details: 0, primary: true,
            startDate: Date().addingTimeInterval(-86400), endDate: Date().addingTimeInterval(86400))
        try await season.create(on: app.db)
        let team = Team(id: UUID(), sid: "TEST", userId: UUID(), leagueId: leagueID, leagueCode: "TEST", points: 0,
            coverimg: "", logo: "", teamName: "Test Team", foundationYear: nil, membershipSince: nil,
            averageAge: "0", coach: nil, captain: nil, trikot: Trikot(home: "", away: ""), balance: 250,
            usremail: nil, usrpass: nil, usrtel: nil)
        try await team.create(on: app.db)
        let service = TeamSponsorship(db: app.db)
        let buy = TeamSponsorPurchase(idempotencyKey: UUID(), seasonID: seasonID, count: 2, tariffVersion: 1)
        let purchaser = UUID()
        let terms = try await service.checkoutTerms(team, input: buy)
        var order = TeamTopUp(teamID: try team.requireID(), userID: purchaser, teamName: team.teamName,
            recipient: "test@example.com", input: .init(amountMinor: 20000, idempotencyKey: "sponsor-test", creditPolicy: .gross), livemode: false)
        order.sponsorCheckout = terms
        order.paymentFlow = .checkout
        let pendingOrder = order
        async let first = service.reserve(pendingOrder)
        async let second = service.reserve(pendingOrder)
        _ = try await (first, second)
        let reserved = try await service.view(team)
        XCTAssertEqual(reserved.balance, 250)
        XCTAssertEqual(reserved.slots.count, 0)
        XCTAssertEqual(reserved.reservedSlots, 2)
        do { try await service.finishCheckout(order, paid: true); XCTFail("Unpaid order must not open a slot") }
        catch let error as Abort { XCTAssertEqual(error.status, .conflict) }
        order.stripeStatus = "succeeded"
        order.paidAt = Date()
        let paidOrder = order
        async let firstFinish = service.finishCheckout(paidOrder, paid: true)
        async let secondFinish = service.finishCheckout(paidOrder, paid: true)
        _ = try await (firstFinish, secondFinish)
        let b = try await service.view(team)
        XCTAssertEqual(b.balance, 250)
        XCTAssertEqual(b.slots.count, 2)
        XCTAssertEqual(b.reservedSlots, 0)
        XCTAssertEqual(b.receipts.count, 1)
        XCTAssertEqual(b.receipts.first?.purchaserUserID, purchaser)
        XCTAssertEqual(b.receipts.first?.stripeOrderID, order.id)
        XCTAssertEqual(Set(b.receipts.first?.slotIDs ?? []), Set(b.slots.map(\.id)))
        let invoices = try await Rechnung.query(on: app.db).all()
        XCTAssertEqual(invoices.count, 1)
        XCTAssertEqual(invoices.first?.summ, -200)
        XCTAssertEqual(invoices.first?.kennzeichen, "Sponsoring – Stripe")
        XCTAssertEqual(invoices.first?.status, .bezahlt)
        let otherPurchase = TeamSponsorPurchase(idempotencyKey: UUID(), seasonID: seasonID, count: 2, tariffVersion: 1)
        var canceled = TeamTopUp(teamID: try team.requireID(), userID: purchaser, teamName: team.teamName,
            recipient: "test@example.com", input: .init(amountMinor: 20000, idempotencyKey: "sponsor-cancel", creditPolicy: .gross), livemode: false)
        canceled.sponsorCheckout = try await service.checkoutTerms(team, input: otherPurchase)
        try await service.reserve(canceled)
        canceled.stripeStatus = "canceled"
        try await service.finishCheckout(canceled, paid: false)
        let released = try await service.view(team)
        XCTAssertEqual(released.reservedSlots, 0)
        XCTAssertEqual(released.slots.count, 2)
        let granted = try await service.grant(team, input: .init(idempotencyKey: UUID(), seasonID: seasonID, count: 1, tariffVersion: 1), complimentaryBy: UUID())
        XCTAssertEqual(granted.balance, 250)
        XCTAssertEqual(granted.slots.count, 3)
        XCTAssertEqual(granted.slots.last?.complimentary, true)
        let creative = TeamSponsorCreative(name: "Example", link: "https://example.com", logo: "https://example.com/logo.png", type: .sponsor)
        _ = try await service.edit(team, slotID: granted.slots[0].id, input: .init(seasonID: seasonID, creative: creative))
        let visible = try await service.publicSlots(team)
        XCTAssertEqual(visible, [creative])
        season.endDate = Date().addingTimeInterval(-86400 * 2)
        try await season.update(on: app.db)
        let afterLastFixture = try await service.publicSlots(team)
        XCTAssertEqual(afterLastFixture, [creative])
        season.primary = false
        try await season.update(on: app.db)
        let expired = try await service.publicSlots(team)
        XCTAssertTrue(expired.isEmpty)
    }
}
