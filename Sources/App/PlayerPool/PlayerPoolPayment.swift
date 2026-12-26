import Fluent
import MongoKitten
import Vapor

extension PlayerPool {
    static let stripeKind = "oekfb_player_pool"

    struct Checkout: Codable {
        let attempt: String
        let amountMinor: Int
        let livemode: Bool
        let created: Date
        var sessionId: String?
    }

    private static func view(_ row: Registration, req: Request, url: String? = nil) async throws -> Status {
        let amountMinor: Int
        if let checkout = row.checkout { amountMinor = checkout.amountMinor }
        else { amountMinor = try await FeeService(database: req.db).read().fee(.playerPoolRegistration).amountMinor }
        var poolOnly = false
        if row.status == "approved", let id = UUID(uuidString: row._id),
           let player = try await Player.find(id, on: req.db) {
            poolOnly = player.$team.id == nil
        }
        return Status(status: row.status == "approving" ? "pending" : row.status, verified: row.verifiedAt != nil,
            verificationSentAt: row.verificationSentAt, first: row.first,
            email: row.email, amountMinor: amountMinor,
            paidAt: row.paidAt, checkoutUrl: url, decisionReason: row.decisionReason, poolOnly: poolOnly)
    }

    @Sendable static func status(_ req: Request) async throws -> Status {
        var row = try await owner(req)
        if row.paidAt == nil, let session = row.checkout?.sessionId {
            do {
                try await reconcile(id: row._id, sessionID: session, application: req.application, db: req.db)
                row = try await lookup(row._id, on: req.db)
            } catch {
                req.logger.warning("Player pool Checkout reconciliation will be retried.")
            }
        }
        return try await view(row, req: req)
    }

    @Sendable static func startCheckout(_ req: Request) async throws -> Status {
        var row = try await owner(req)
        guard row.verifiedAt != nil, row.status == "draft" else { throw Abort(.forbidden) }
        guard row.paidAt == nil else { return try await view(row, req: req) }
        let config = try TeamStripeConfiguration()
        guard config.livemode || req.application.environment != .production else {
            throw Abort(.serviceUnavailable, reason: "Die Registrierungszahlung ist derzeit nicht verfügbar.")
        }
        let stripe = TeamStripeClient(client: req.client, configuration: config)
        var expiredAttempt: String?
        if let checkout = row.checkout, let id = checkout.sessionId {
            let session = try await stripe.retrieveCheckout(id)
            try validate(session, row: row, checkout: checkout, config: config)
            if session.payment_status == "paid" {
                try await recordPayment(session, row: row, checkout: checkout, db: req.db)
                return try await view(lookup(row._id, on: req.db), req: req)
            }
            if session.status == "open" { return try await view(row, req: req, url: session.url) }
            guard session.status == "expired" else {
                throw Abort(.conflict, reason: "Deine Zahlung wird noch geprüft.")
            }
            expiredAttempt = checkout.attempt
        }
        if row.checkout == nil || expiredAttempt != nil {
            try await TeamPaymentController.requirePaymentsEnabled(on: req)
            let fee = try await FeeService.forRequest(req).fee(.playerPoolRegistration)
            guard (50...config.maximumMinor).contains(fee.amountMinor) else {
                throw Abort(.serviceUnavailable, reason: "Die Registrierungsgebühr ist derzeit nicht zahlbar.")
            }
            let checkout = Checkout(attempt: UUID().uuidString, amountMinor: fee.amountMinor,
                livemode: config.livemode, created: Date())
            var filter: Document = ["_id": row._id, "paidAt": Null(), "status": "draft"]
            if let expiredAttempt { filter["checkout.attempt"] = expiredAttempt }
            else { filter["checkout"] = Null() }
            _ = try await DisciplineService(db: req.db).set(registrations, where: filter,
                changes: ["$set": ["checkout": try BSONEncoder().encode(checkout)] as Document])
            row = try await lookup(row._id, on: req.db)
        }
        guard row.paidAt == nil, let checkout = row.checkout, checkout.livemode == config.livemode else {
            return try await view(row, req: req)
        }
        guard checkout.created > Date().addingTimeInterval(-23 * 3600) else {
            throw Abort(.conflict, reason: "Die Zahlung konnte nicht eindeutig geprüft werden. Bitte kontaktiere den ÖKFB.")
        }
        let session = try await stripe.createPlayerPoolCheckout(row: row, checkout: checkout)
        try validate(session, row: row, checkout: checkout, config: config)
        _ = try await DisciplineService(db: req.db).set(registrations,
            where: ["_id": row._id, "checkout.attempt": checkout.attempt, "checkout.sessionId": Null(), "paidAt": Null()],
            changes: ["$set": ["checkout.sessionId": session.id] as Document])
        row = try await lookup(row._id, on: req.db)
        guard row.checkout?.attempt == checkout.attempt else { throw Abort(.conflict) }
        if session.payment_status == "paid" {
            try await recordPayment(session, row: row, checkout: checkout, db: req.db)
            row = try await lookup(row._id, on: req.db)
        }
        return try await view(row, req: req, url: row.paidAt == nil && session.status == "open" ? session.url : nil)
    }

    static func reconcile(id: String, sessionID: String, application: Application, db: Database? = nil) async throws {
        guard UUID(uuidString: id) != nil else { throw Abort(.badRequest) }
        let db = db ?? application.db
        let row = try await lookup(id, on: db)
        guard row.paidAt == nil, let checkout = row.checkout else { return }
        let config = try TeamStripeConfiguration()
        let stripe = TeamStripeClient(client: application.client, configuration: config)
        let session = try await stripe.retrieveCheckout(sessionID)
        try validate(session, row: row, checkout: checkout, config: config)
        if session.payment_status == "paid" { try await recordPayment(session, row: row, checkout: checkout, db: db) }
    }

    static func validate(_ session: TeamStripeCheckoutSession, row: Registration, checkout: Checkout, config: TeamStripeConfiguration) throws {
        guard session.mode == "payment", session.amount_total == checkout.amountMinor, session.currency == "eur",
              session.livemode == checkout.livemode, config.livemode == checkout.livemode,
              session.client_reference_id == row._id, session.metadata["kind"] == stripeKind,
              session.metadata["registration_id"] == row._id,
              session.metadata["attempt"] == checkout.attempt,
              checkout.sessionId == nil || checkout.sessionId == session.id else {
            throw Abort(.conflict, reason: "Stripe-Zahlung stimmt nicht mit der Registrierung überein.")
        }
    }

    private static func recordPayment(_ session: TeamStripeCheckoutSession, row: Registration, checkout: Checkout, db: Database) async throws {
        guard session.status == "complete", session.payment_status == "paid", let intent = session.payment_intent?.id else {
            throw Abort(.conflict)
        }
        _ = try await DisciplineService(db: db).set(registrations,
            where: ["_id": row._id, "paidAt": Null(), "checkout.attempt": checkout.attempt],
            changes: ["$set": ["paidAt": Date(), "paymentIntent": intent, "checkout.sessionId": session.id] as Document])
    }
}

extension TeamStripeClient {
    func createPlayerPoolCheckout(row: PlayerPool.Registration, checkout: PlayerPool.Checkout) async throws -> TeamStripeCheckoutSession {
        let returns = try configuration.checkoutReturnURLs(topUpID: checkout.attempt, playerDebt: true)
        func registrationReturn(_ value: String) throws -> String {
            guard var url = URLComponents(string: value) else { throw Abort(.serviceUnavailable) }
            url.queryItems = (url.queryItems ?? []).filter { $0.name != "player_payment" }
                + [URLQueryItem(name: "player_pool", value: "return")]
            guard let result = url.string else { throw Abort(.serviceUnavailable) }
            return result
        }
        let fields = [
            ("mode", "payment"), ("payment_method_types[]", "card"),
            ("success_url", try registrationReturn(returns.success)), ("cancel_url", try registrationReturn(returns.cancel)),
            ("client_reference_id", row._id), ("customer_email", row.email),
            ("line_items[0][price_data][currency]", "eur"),
            ("line_items[0][price_data][unit_amount]", String(checkout.amountMinor)),
            ("line_items[0][price_data][product_data][name]", "ÖKFB Spielerpool-Registrierung"),
            ("line_items[0][quantity]", "1"), ("metadata[kind]", PlayerPool.stripeKind),
            ("metadata[registration_id]", row._id), ("metadata[attempt]", checkout.attempt),
            ("payment_intent_data[receipt_email]", row.email),
        ]
        let response = try await client.post("https://api.stripe.com/v1/checkout/sessions") { req in
            headers(&req.headers)
            req.headers.replaceOrAdd(name: "Idempotency-Key", value: "oekfb-player-pool-" + checkout.attempt)
            req.headers.contentType = .urlEncodedForm
            req.body = ByteBuffer(string: Self.form(fields))
        }.get()
        return try decode(response)
    }
}

extension PlayerPool {
    struct PaidRegistration: Decodable {
        let _id: String
        let first: String
        let last: String
        let checkout: Checkout
        let paidAt: Date
        let paymentIntent: String?
        let feeMinor: Int?
        let netAmountMinor: Int?

        func verifiedBalance(_ intent: TeamStripeIntent) throws -> TeamStripeIntent.BalanceTransaction? {
            guard intent.id == paymentIntent, intent.status == "succeeded",
                  intent.amount == checkout.amountMinor, intent.amount_received == checkout.amountMinor,
                  intent.currency == "eur", intent.livemode == checkout.livemode else {
                throw Abort(.conflict)
            }
            let balance = intent.latest_charge?.balance_transaction
            try balance?.validate(amountMinor: checkout.amountMinor)
            return balance
        }
    }

    // The existing recovery job also picks up payments made before fee tracking began.
    static func reconcileFees(db: Database, stripe: TeamStripeClient, logger: Logger) async throws {
        let now = Date()
        let due: Document = ["$or": [["feeRetryAt": Null()] as Document,
            ["feeRetryAt": ["$lte": now] as Document] as Document]]
        var filter = due
        filter["checkout.livemode"] = stripe.configuration.livemode
        filter["paidAt"] = ["$ne": Null()] as Document
        filter["paymentIntent"] = ["$ne": Null()] as Document
        filter["feeMinor"] = Null()
        let rows = try await store(db).find(filter).sort(["feeRetryAt": 1]).limit(10)
            .decode(PaidRegistration.self).allResults().get()
        let service = DisciplineService(db: db)
        for row in rows {
            guard let id = row.paymentIntent else { continue }
            var claim = filter
            claim["_id"] = row._id
            claim["paymentIntent"] = id
            guard try await service.set(registrations, where: claim,
                changes: ["$set": ["feeRetryAt": now.addingTimeInterval(600)] as Document]) else { continue }
            do {
                let intent = try await stripe.retrieve(id)
                guard let balance = try row.verifiedBalance(intent) else { continue }
                _ = try await service.set(registrations,
                    where: ["_id": row._id, "paymentIntent": id, "feeMinor": Null()],
                    changes: ["$set": ["feeMinor": balance.fee, "netAmountMinor": balance.net,
                        "balanceTransactionID": balance.id] as Document, "$unset": ["feeRetryAt": 1] as Document])
            } catch {
                logger.warning("Player pool Stripe fee verification will retry.")
            }
        }
    }
}
