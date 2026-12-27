import Fluent
import MongoKitten
import Vapor

struct TeamPaymentController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let payments = routes.grouped("payments")
        payments.on(.POST, "stripe", "webhook", body: .collect(maxSize: "256kb"), use: webhook)
        payments.get("checkout", "return", use: checkoutReturn)
        let authed = payments.grouped(
            Token.authenticator(),
            User.guardMiddleware(),
            ProtectedResponseMiddleware()
        )
        authed.get("config", use: config)
        authed.get("pulse", "config", use: pulseConfig)
        authed.get("admin", "finance", use: financeSummary)
        let ledger = authed.grouped("admin", "players", ":playerID", "wallet")
        ledger.get(use: playerLedger)
        ledger.post(use: recordPlayerPayment)
        authed.post("teams", ":teamID", "top-ups", use: create)
        authed.post("teams", ":teamID", "top-ups", "checkout", use: createCheckout)
        authed.post("pulse", "teams", ":teamID", "top-ups", "checkout", use: createPulseCheckout)
        authed.get("top-ups", ":topUpID", use: status)
        authed.get("top-ups", ":topUpID", "confirmation", use: confirmation)
        authed.get("teams", ":teamID", "invoices", use: invoices)
        authed.get("teams", ":teamID", "payment-methods", use: savedCards)
        authed.post("teams", ":teamID", "payment-methods", "setup", use: setupCard)
        authed.post("teams", ":teamID", "payment-methods", "setup", "app", use: setupAppCard)
        authed.delete("teams", ":teamID", "payment-methods", ":methodID", use: removeCard)
    }

    static func authorize(team: Team, user: User) throws {
        guard user.type == .admin || (user.type == .team && team.$user.id == user.id) else {
            throw Abort(.forbidden, reason: "This team does not belong to your account.")
        }
    }

    static func team(_ id: UUID, on req: Request) async throws -> Team {
        let user = try req.auth.require(User.self)
        guard let team = try await Team.find(id, on: req.db) else { throw Abort(.notFound) }
        try authorize(team: team, user: user)
        return team
    }

    struct ConfigurationResponse: Content {
        let publishableKey: String
        let currency: String
        let minimumAmountMinor: Int
        let maximumAmountMinor: Int
        let livemode: Bool
        let stripeMode: String
        let checkoutEnabled: Bool
        let paymentsEnabled: Bool
        let creditPolicy: TeamTopUpCreditPolicy
        let estimatedFeeBasisPoints: Int
        let estimatedFeeFixedMinor: Int
    }
    static func paymentsEnabled(on req: Request, pulse: Bool = false) async throws -> Bool {
        let settings = try await TransferSettings.query(on: req.db).first()
        return pulse ? (settings?.pulsePaymentsEnabled ?? false) : (settings?.paymentsEnabled ?? true)
    }
    static func requirePaymentsEnabled(on req: Request, pulse: Bool = false) async throws {
        guard try await paymentsEnabled(on: req, pulse: pulse) else {
            throw Abort(.forbidden, reason: "Stripe payments are currently disabled.")
        }
    }
    func config(req: Request) async throws -> ConfigurationResponse {
        try await configuration(req: req, pulse: false)
    }
    func pulseConfig(req: Request) async throws -> ConfigurationResponse {
        try await configuration(req: req, pulse: true)
    }
    private func configuration(req: Request, pulse: Bool) async throws -> ConfigurationResponse {
        let globalEnabled = try await Self.paymentsEnabled(on: req, pulse: pulse)
        let selectedTeamID = req.query[UUID.self, at: "team_id"]
        if let selectedTeamID { _ = try await Self.team(selectedTeamID, on: req) }
        guard globalEnabled else {
            return ConfigurationResponse(publishableKey: "", currency: "eur",
                minimumAmountMinor: 1000, maximumAmountMinor: 0, livemode: false, stripeMode: "disabled",
                checkoutEnabled: false, paymentsEnabled: false,
                creditPolicy: .gross, estimatedFeeBasisPoints: 150, estimatedFeeFixedMinor: 25)
        }
        let config = try TeamStripeConfiguration()
        let allowed: Bool
        if let selectedTeamID {
            allowed = config.permitsTopUp(teamID: selectedTeamID)
        } else if let ids = config.sandboxTeamIDs {
            let user = try req.auth.require(User.self)
            if ids.isEmpty { allowed = false }
            else if user.type == .admin { allowed = true }
            else if user.type == .team {
                allowed = try await Team.query(on: req.db)
                    .filter(\.$user.$id == user.requireID())
                    .filter(\.$id ~~ Array(ids)).count() > 0
            } else { allowed = false }
        } else { allowed = true }
        return ConfigurationResponse(publishableKey: allowed ? config.publishableKey : "", currency: "eur",
            minimumAmountMinor: 1000, maximumAmountMinor: config.maximumMinor, livemode: config.livemode, stripeMode: config.mode,
            checkoutEnabled: allowed && (try? config.checkoutReturnURLs(topUpID: "configuration", pulse: pulse)) != nil,
            paymentsEnabled: allowed,
            creditPolicy: .gross, estimatedFeeBasisPoints: 150, estimatedFeeFixedMinor: 25)
    }
    // The redirect is informational only. No payment or personal data is exposed here.
    func checkoutReturn(req: Request) -> Response {
        let response = Response(status: .ok)
        response.headers.contentType = .html
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        response.headers.replaceOrAdd(name: "Referrer-Policy", value: "no-referrer")
        let playerPayment = req.query[String.self, at: "player_payment"] == "return"
        let pool = req.query[String.self, at: "player_pool"] == "return"
        let ticket = req.query[String.self, at: "ticket_event"].flatMap(UUID.init(uuidString:))
        let label = ticket != nil ? "Eventtickets" : pool ? "Spielerpool-Registrierung" : playerPayment ? "Persönliche Geldstrafe" : "Guthaben aufladen"
        let pulseLink: String
        if let ticket {
            pulseLink = "<p><a href=\"oekfbapp:///events?id=\(ticket.uuidString)\">Tickets in der App öffnen</a></p>"
        } else if pool {
            pulseLink = """
            <p><a href="oekfbapp://player-pool">In der App fortsetzen</a></p>
            <p><a href="https://pitch-pulse-pro-little.base44.app/spielerkonto?pool=login">In Pulse fortsetzen</a></p>
            """
        } else if let id = req.query[String.self, at: "top_up_id"], id.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil {
            pulseLink = "<p><a href=\"https://pitch-pulse-pro-little.base44.app/mannschaft/finanzen/zahlung-rueckkehr?top_up_id=\(id)\">Zurück zu Pulse</a></p>"
        } else { pulseLink = "" }
        response.body = .init(string: """
        <!doctype html>
        <html lang="de">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width,initial-scale=1">
          <title>ÖKFB · Zahlungsbestätigung wird erwartet</title>
          <style>
            :root { color-scheme: light dark; }
            * { box-sizing: border-box; }
            body { margin: 0; padding: 40px 24px; background: #f7f8fa; color: #111; font: 16px/1.55 system-ui, sans-serif; }
            main { max-width: 420px; margin: 0 auto; }
            .label { color: #6b7280; font-size: 13px; font-weight: 600; margin-bottom: 24px; }
            h1 { font-size: 28px; line-height: 1.2; margin: 0 0 20px; }
            .hint { padding: 16px; border: 1px solid #e5e7eb; border-radius: 16px; background: #fff; }
            .waiting { display: flex; align-items: center; gap: 14px; }
            .spinner { width: 28px; height: 28px; flex-shrink: 0; border: 3px solid #e5e7eb; border-top-color: #ff8410; border-radius: 50%; animation: spin 1s linear infinite; }
            @keyframes spin { to { transform: rotate(360deg); } }
            @media (prefers-reduced-motion: reduce) { .spinner { animation: none; } }
            .note { color: #6b7280; font-size: 14px; margin-top: 20px; }
            @media (prefers-color-scheme: dark) {
              body { background: #15181c; color: #f9fafb; }
              .hint { background: #20252b; border-color: #374151; }
              .label, .note { color: #c3c8d0; }
            }
          </style>
        </head>
        <body><main>
          <div class="label">ÖKFB · \(label)</div>
          <h1>Zahlungsbestätigung wird erwartet</h1>
          <div class="hint waiting" role="status" aria-live="polite">
            <span class="spinner" aria-hidden="true"></span>
            <strong>Warten auf die Bestätigung in der App …</strong>
          </div>
          <p>\(ticket != nil ? "Öffne das Event und gib nach bestätigter Zahlung die Namen und E-Mail-Adressen der Gäste ein." : pool ? "Öffne deinen Antrag, um den Zahlungsstatus zu prüfen und die Registrierung fortzusetzen." : "Die ÖKFB App prüft deine Zahlung und aktualisiert dein Guthaben, sobald die Zahlung bestätigt ist.")</p>
          <p class="note">Bitte nicht erneut bezahlen. Die Rückkehr von Stripe allein ist noch keine Zahlungsbestätigung.</p>
          \(pulseLink)
          <details class="note">
            <summary>Dieses Fenster bleibt geöffnet?</summary>
            <p>Schließe es über das Häkchen oder „Fertig“ oben links. Auf Android verwende die Zurück-Taste.
            In der Finanzübersicht wird die Bestätigung automatisch weiter geprüft.
            Das Schließen bestätigt oder storniert keine Zahlung.</p>
            <p>In einem separaten Browser: Wechsle zurück zur ÖKFB App.</p>
          </details>
        </main></body></html>
        """)
        return response
    }

    func create(req: Request) async throws -> TeamTopUpResponse {
        try await Self.requirePaymentsEnabled(on: req)
        let team = try await Self.team(req.parameters.require("teamID", as: UUID.self), on: req)
        var input = try req.content.decode(TeamTopUpInput.self)
        let minimum = input.creditPolicy == .stripeNet ? 1000 : 50
        guard input.amountMinor >= minimum else { throw Abort(.badRequest, reason: "Deposit amount is below the minimum.") }
        input.creditPolicy = .gross
        return try await TeamTopUpManager(application: req.application).create(team: team,
            user: req.auth.require(User.self), input: input)
    }
    func status(req: Request) async throws -> TeamTopUpResponse {
        let topUp = try await TeamTopUpStore(database: req.db).get(req.parameters.require("topUpID"))
        _ = try await Self.team(topUp.teamID, on: req)
        guard topUp.sponsorCheckout == nil, topUp.playerDebtID == nil else { throw Abort(.notFound) }
        return TeamTopUpResponse(topUp, publishableKey: try TeamStripeConfiguration().publishableKey)
    }
    func createCheckout(req: Request) async throws -> TeamTopUpResponse {
        try await checkout(req: req, pulse: false)
    }
    func createPulseCheckout(req: Request) async throws -> TeamTopUpResponse {
        try await checkout(req: req, pulse: true)
    }
    private func checkout(req: Request, pulse: Bool) async throws -> TeamTopUpResponse {
        try await Self.requirePaymentsEnabled(on: req, pulse: pulse)
        let team = try await Self.team(req.parameters.require("teamID", as: UUID.self), on: req)
        var input = try req.content.decode(TeamTopUpInput.self)
        guard input.amountMinor >= 1000 else { throw Abort(.badRequest, reason: "Minimum deposit is €10.") }
        input.creditPolicy = .gross
        return try await TeamTopUpManager(application: req.application).create(team: team,
            user: req.auth.require(User.self), input: input, flow: .checkout, pulse: pulse)
    }

    struct FinanceTransaction: Content {
        let id: String
        let paidAtSeconds: Int
        let customer: String
        let kind: String
        let grossMinor: Int
        let creditedMinor: Int
        let feeMinor: Int?
        let netMinor: Int?
    }

    struct FinanceSummary: Content {
        var transactions: [FinanceTransaction] = []
        var grossMinor = 0
        var creditedMinor = 0
        var feeMinor = 0
        var netMinor = 0
        var reconciledCreditedMinor = 0
        var reconciledGrossMinor = 0
        var count = 0
        var missingFeeCount = 0
        var bankPayouts30DaysMinor: Int? = nil
        var sponsorGrossMinor = 0
        var sponsorFeeMinor = 0
        var sponsorNetMinor = 0
        var sponsorMissingFeeCount = 0
        var sponsorReconciledGrossMinor = 0
    }

    func financeSummary(req: Request) async throws -> FinanceSummary {
        guard try req.auth.require(User.self).type == .admin else { throw Abort(.forbidden) }
        let livemode = req.query[Bool.self, at: "livemode"] ?? true
        let store = TeamTopUpStore(database: req.db)
        let records = try await store.collection(TeamTopUp.schema)
            .find(["livemode": livemode, "creditedAt": ["$ne": Null()] as Document])
            .decode(TeamTopUp.self).allResults().get()
        var summary = FinanceSummary()
        for record in records where record.creditedAt != nil && record.playerDebtID == nil {
            guard let date = record.paidAt ?? record.creditedAt else { continue }
            let sponsor = record.sponsorCheckout != nil
            let credit = sponsor ? 0 : try record.creditAmountMinor
            summary.transactions.append(.init(id: record.paymentIntentID ?? record.id,
                paidAtSeconds: Int(date.timeIntervalSince1970), customer: record.teamName,
                kind: sponsor ? "sponsor" : "deposit", grossMinor: record.amountMinor,
                creditedMinor: credit, feeMinor: record.feeMinor, netMinor: record.netAmountMinor))
            if sponsor {
                summary.sponsorGrossMinor += record.amountMinor
                if let fee = record.feeMinor, let net = record.netAmountMinor {
                    summary.sponsorFeeMinor += fee
                    summary.sponsorNetMinor += net
                    summary.sponsorReconciledGrossMinor += record.amountMinor
                } else { summary.sponsorMissingFeeCount += 1 }
                continue
            }
            let credited = credit
            summary.count += 1
            summary.grossMinor += record.amountMinor
            summary.creditedMinor += credited
            if let fee = record.feeMinor, let net = record.netAmountMinor {
                summary.feeMinor += fee
                summary.netMinor += net
                summary.reconciledGrossMinor += record.amountMinor
                summary.reconciledCreditedMinor += credited
            } else {
                summary.missingFeeCount += 1
            }
        }
        let registrations = try await PlayerPool.store(req.db)
            .find(["checkout.livemode": livemode, "paidAt": ["$ne": Null()] as Document])
            .decode(PlayerPool.PaidRegistration.self).allResults().get()
        for row in registrations {
            summary.transactions.append(.init(id: row.paymentIntent ?? row._id,
                paidAtSeconds: Int(row.paidAt.timeIntervalSince1970), customer: row.first + " " + row.last,
                kind: "pool", grossMinor: row.checkout.amountMinor, creditedMinor: 0,
                feeMinor: row.feeMinor, netMinor: row.netAmountMinor))
        }
        summary.transactions.sort { $0.paidAtSeconds > $1.paidAtSeconds }
        if let configuration = try? TeamStripeConfiguration(), configuration.livemode == livemode {
            summary.bankPayouts30DaysMinor = try? await TeamStripeClient(client: req.client, configuration: configuration).recentBankPayouts()
        }
        return summary
    }

    private func cardContext(_ req: Request) async throws -> (TeamStripeCardScope, TeamStripeClient, TeamStripeCardStore) {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        let team = try await Self.team(teamID, on: req)
        let user = try req.auth.require(User.self)
        guard user.type == .team, team.$user.id == user.id else { throw Abort(.forbidden) }
        let configuration = try TeamStripeConfiguration()
        guard configuration.permitsTopUp(teamID: teamID) else { throw Abort(.forbidden) }
        let scope = TeamStripeCardScope(teamID: teamID, ownerID: try user.requireID(), livemode: configuration.livemode)
        return (scope, TeamStripeClient(client: req.client, configuration: configuration),
                TeamStripeCardStore(store: TeamTopUpStore(database: req.db)))
    }

    struct SavedCardResponse: Content {
        let cards: [TeamSavedCard]
        let livemode: Bool
    }
    struct CardSetupInput: Content {
        let idempotencyKey: UUID
        let livemode: Bool
    }
    struct CardSetupResponse: Content {
        let checkoutUrl: String
    }

    func savedCards(req: Request) async throws -> SavedCardResponse {
        let (scope, stripe, store) = try await cardContext(req)
        guard let id = try await store.customerID(scope) else { return .init(cards: [], livemode: scope.livemode) }
        return .init(cards: try await stripe.savedCards(customerID: id), livemode: scope.livemode)
    }

    func setupCard(req: Request) async throws -> CardSetupResponse {
        try await Self.requirePaymentsEnabled(on: req, pulse: true)
        return try await createCardSetup(req)
    }

    func setupAppCard(req: Request) async throws -> CardSetupResponse {
        try await Self.requirePaymentsEnabled(on: req)
        return try await createCardSetup(req)
    }

    private func createCardSetup(_ req: Request) async throws -> CardSetupResponse {
        let (scope, stripe, store) = try await cardContext(req)
        let input = try req.content.decode(CardSetupInput.self)
        guard input.livemode == scope.livemode else { throw Abort(.conflict, reason: "Stripe payment mode has changed.") }
        let id = try await store.ensureCustomer(scope, stripe: stripe)
        return .init(checkoutUrl: try await stripe.setupCard(customerID: id, key: input.idempotencyKey))
    }

    func removeCard(req: Request) async throws -> HTTPStatus {
        let (scope, stripe, store) = try await cardContext(req)
        guard let id = try await store.customerID(scope) else { throw Abort(.notFound) }
        try await stripe.removeSavedCard(req.parameters.require("methodID"), customerID: id)
        return .noContent
    }
    func confirmation(req: Request) async throws -> Response {
        let store = TeamTopUpStore(database: req.db)
        var topUp = try await store.get(req.parameters.require("topUpID"))
        _ = try await Self.team(topUp.teamID, on: req)
        guard topUp.sponsorCheckout == nil, topUp.playerDebtID == nil else { throw Abort(.notFound) }
        if topUp.creditedAt == nil {
            // Reconcile under the existing worker lease instead of waiting for webhook delivery.
            do {
                try await TeamTopUpManager(application: req.application).process(id: topUp.id)
            } catch {
                req.logger.warning("Top-up confirmation reconciliation deferred")
            }
            topUp = try await store.get(topUp.id)
        }
        let response = Response(status: topUp.confirmationHTTPStatus)
        try response.content.encode(TeamTopUpResponse(topUp,
            publishableKey: try TeamStripeConfiguration().publishableKey, includeSecret: false))
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        if response.status == .accepted { response.headers.replaceOrAdd(name: "Retry-After", value: "3") }
        return response
    }
    func invoices(req: Request) async throws -> Page<Rechnung.Public> {
        let team = try await Self.team(req.parameters.require("teamID", as: UUID.self), on: req)
        let query = Rechnung.query(on: req.db).filter(\.$team.$id == team.id)
        if let source = req.query[String.self, at: "source"] {
            guard ["manual", "stripe"].contains(source) else { throw Abort(.badRequest, reason: "source must be manual or stripe.") }
            if source == "stripe" {
                query.group(.or) {
                    $0.filter(\.$paymentSource == "stripe").group(.and) {
                        $0.filter(\.$paymentSource == "teamSponsor").filter(\.$kennzeichen == "Sponsoring – Stripe")
                    }
                }
            } else { query.group(.or) { $0.filter(\.$paymentSource == "manual").filter(\.$paymentSource == nil) } }
        }
        let page = max(1, min(100_000, req.query[Int.self, at: "page"] ?? 1))
        let per = max(1, min(100, req.query[Int.self, at: "per"] ?? 20))
        let result = try await query.sort(\.$created, .descending)
            .paginate(PageRequest(page: page, per: per))
        return Page(items: result.items.map { $0.asPublic() }, metadata: result.metadata)
    }
    func webhook(req: Request) async throws -> HTTPStatus {
        guard let bytes = req.body.data, let signature = req.headers.first(name: "Stripe-Signature") else {
            throw Abort(.badRequest, reason: "Stripe webhook body and signature are required.")
        }
        try await TeamTopUpManager(application: req.application).receiveWebhook(
            body: Data(bytes.readableBytesView), signature: signature)
        return .ok
    }
}
