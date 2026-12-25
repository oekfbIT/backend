import Fluent
import Vapor

extension PlayerAccounts {
    struct DisciplinaryPayment: Content {
        let balanceMinor: Int
        let checkoutURL: String?
    }

    @Sendable static func disciplinaryPayment(_ req: Request) async throws -> DisciplinaryPayment {
        try await disciplinaryPayment(req, create: false)
    }

    @Sendable static func startDisciplinaryPayment(_ req: Request) async throws -> DisciplinaryPayment {
        try await disciplinaryPayment(req, create: true)
    }

    private static func disciplinaryPayment(_ req: Request, create: Bool) async throws -> DisciplinaryPayment {
        let (user, player) = try await owner(req)
        let playerID = try player.requireID()
        let userID = try user.requireID()
        let wallet = PlayerDebtWallet(db: req.db)
        let state = try await wallet.state(for: playerID)
        let manager = TeamTopUpManager(application: req.application)
        if let checkout = state.disciplinaryWalletCheckout {
            guard checkout.userID == userID else { throw Abort(.forbidden) }
            do {
                let topUp = try await manager.store.get(checkout.id)
                guard topUp.playerDebtID == playerID, topUp.userID == userID else { throw Abort(.forbidden) }
                try await manager.process(id: checkout.id)
                let updated = try await manager.store.get(checkout.id)
                let balance = try await wallet.state(for: playerID).balance
                return DisciplinaryPayment(balanceMinor: balance,
                    checkoutURL: create && balance < 0 && updated.checkoutStatus == "open" && updated.creditedAt == nil && !updated.needsReview ? updated.checkoutURL : nil)
            } catch let error as Abort where error.status == .notFound {
                // A retry can finish creating an existing reservation.
            }
        }
        guard create, state.balance < 0 else {
            return DisciplinaryPayment(balanceMinor: state.balance, checkoutURL: nil)
        }
        try await TeamPaymentController.requirePaymentsEnabled(on: req)
        let config = try TeamStripeConfiguration()
        guard config.livemode, config.maximumMinor >= 50 else {
            throw Abort(.serviceUnavailable, reason: "Die Zahlung ist derzeit nicht verfügbar.")
        }
        guard let departureID = player.lastDepartureID,
              let departure = try await PlayerDeparture.find(departureID, on: req.db),
              departure.playerID == playerID else { throw Abort(.conflict) }
        let checkout = try await wallet.reserve(playerID: playerID, teamID: departure.teamID, userID: userID, config: config)
        var payment = TeamTopUp(teamID: checkout.teamID, userID: userID, teamName: departure.teamName, recipient: user.email,
            input: .init(amountMinor: checkout.amountMinor, idempotencyKey: checkout.key, creditPolicy: .gross,
                expectedLiveMode: checkout.livemode), livemode: checkout.livemode)
        payment.playerDebtID = playerID
        payment.paymentFlow = .checkout
        let urls = try config.checkoutReturnURLs(topUpID: checkout.id, playerDebt: true)
        payment.checkoutSuccessURL = urls.success
        payment.checkoutCancelURL = urls.cancel
        let stored = try await manager.store.insertOrGet(payment)
        guard stored.id == checkout.id, stored.playerDebtID == playerID, stored.userID == userID,
              stored.amountMinor == checkout.amountMinor, stored.flow == .checkout, stored.livemode == checkout.livemode else {
            throw Abort(.conflict)
        }
        try await manager.process(id: stored.id)
        let updated = try await manager.store.get(stored.id)
        return try await DisciplinaryPayment(balanceMinor: wallet.state(for: playerID).balance,
            checkoutURL: updated.checkoutStatus == "open" && updated.creditedAt == nil && !updated.needsReview ? updated.checkoutURL : nil)
    }
}
