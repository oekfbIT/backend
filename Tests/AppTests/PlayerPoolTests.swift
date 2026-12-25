@testable import App
import XCTVapor

final class PlayerPoolTests: XCTestCase {
    func testDuplicateIdentityNormalizesNamesAndBirthdates() {
        XCTAssertEqual(PlayerPool.nameTokens("  José Groß "), PlayerPool.nameTokens("GROSS, Jose"))
        XCTAssertEqual(PlayerPool.birthParts("1995-02-13"), PlayerPool.birthParts("13.02.1995"))
        XCTAssertEqual(PlayerPool.birthParts("1995-02-13T00:00:00Z"), [1995, 2, 13])
        XCTAssertEqual(PlayerPool.birthParts("1995"), [1995])
        XCTAssertNotEqual(PlayerPool.birthParts("1995"), PlayerPool.birthParts("1995-02-13"))
    }

    func testRegistrationFeeDefaultsToTenEuros() throws {
        XCTAssertEqual(FeeSettings.defaults[FeeKey.playerPoolRegistration.rawValue], 1000)
        XCTAssertNoThrow(try FeeSettings.validate(FeeSettings.defaults))
        XCTAssertEqual(FeeSettings.defaults[FeeKey.playerRegistration.rawValue], 500)
    }

    func testCheckoutMustMatchTheAccountAmountAndAttempt() throws {
        let config = try TeamStripeConfiguration { key in
            ["STRIPE_MODE": "sandbox", "STRIPE_SANDBOX_SECRET_KEY": "sk_test_example",
             "STRIPE_SANDBOX_PUBLISHABLE_KEY": "pk_test_example", "STRIPE_SANDBOX_WEBHOOK_SECRET": "whsec_example"][key]
        }
        let row = PlayerPool.Registration(_id: UUID().uuidString, first: "A", last: "B",
            nationality: "Österreich", birthday: "1998-07-14", email: "sample@example.org",
            phone: "0123456789", created: Date(), status: "draft")
        let checkout = PlayerPool.Checkout(attempt: UUID().uuidString, amountMinor: 1000, livemode: false,
            created: Date(), sessionId: "cs_test_registration")
        func session(_ id: String, reference: String, amount: Int, attempt: String) -> TeamStripeCheckoutSession {
            TeamStripeCheckoutSession(id: id, mode: "payment", amount_total: amount, currency: "eur", livemode: false,
                client_reference_id: reference, customer: nil, metadata: ["kind": PlayerPool.stripeKind,
                    "attempt": attempt, "registration_id": row._id], status: "complete", payment_status: "paid",
                payment_intent: nil, url: nil, expires_at: 0)
        }
        XCTAssertNoThrow(try PlayerPool.validate(session("cs_test_registration", reference: row._id, amount: 1000, attempt: checkout.attempt),
            row: row, checkout: checkout, config: config))
        for invalid in [
            session("cs_test_different", reference: row._id, amount: 1000, attempt: checkout.attempt),
            session("cs_test_registration", reference: UUID().uuidString, amount: 1000, attempt: checkout.attempt),
            session("cs_test_registration", reference: row._id, amount: 999, attempt: checkout.attempt),
            session("cs_test_registration", reference: row._id, amount: 1000, attempt: UUID().uuidString),
        ] {
            XCTAssertThrowsError(try PlayerPool.validate(invalid, row: row, checkout: checkout, config: config))
        }
    }
}
