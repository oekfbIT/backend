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
        func paymentStatus(_ order: TeamTopUp) async throws -> DisciplinaryPayment {
            let current = try await wallet.state(for: playerID)
            let payable = current.balance < 0 && current.balance.magnitude == order.amountMinor &&
                current.disciplinaryWalletCheckout?.id == order.id
            guard order.checkoutStatus == "open", !order.needsReview, order.creditedAt == nil else {
                return .init(balanceMinor: current.balance, checkoutURL: nil)
            }
            if !payable, let session = order.checkoutSessionID {
                let config = try TeamStripeConfiguration()
                guard config.livemode == order.livemode else { throw Abort(.conflict) }
                try await TeamStripeClient(client: req.client, configuration: config).expireCheckout(session)
                try await manager.process(id: order.id)
            }
            return .init(balanceMinor: current.balance, checkoutURL: create && payable ? order.checkoutURL : nil)
        }
        if let checkout = state.disciplinaryWalletCheckout {
            guard checkout.userID == userID else { throw Abort(.forbidden) }
            do {
                let topUp = try await manager.store.get(checkout.id)
                guard topUp.playerDebtID == playerID, topUp.userID == userID else { throw Abort(.forbidden) }
                try await manager.process(id: checkout.id)
                let updated = try await manager.store.get(checkout.id)
                return try await paymentStatus(updated)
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
        return try await paymentStatus(updated)
    }
}

extension TeamPaymentController {
    struct ManualPlayerPayment: Content {
        let id: UUID
        let amountMinor: Int
        let expectedBalance: Int
        let reference: String
        let cancelCheckout: Bool
    }

    func playerLedger(req: Request) async throws -> PlayerDebtWallet.Ledger {
        guard try req.auth.require(User.self).type == .admin else { throw Abort(.forbidden) }
        return try await PlayerDebtWallet(db: req.db).ledger(for: req.parameters.require("playerID", as: UUID.self))
    }

    func recordPlayerPayment(req: Request) async throws -> PlayerDebtWallet.Ledger {
        let admin = try req.auth.require(User.self)
        guard admin.type == .admin else { throw Abort(.forbidden) }
        let id = try req.parameters.require("playerID", as: UUID.self)
        let input = try req.content.decode(ManualPlayerPayment.self)
        let wallet = PlayerDebtWallet(db: req.db)
        let key = "manual-" + input.id.uuidString
        let reference = input.reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = try await wallet.ledger(for: id)
        if current.checkoutPending && !current.entries.contains(where: { $0.key == key }) {
            guard input.cancelCheckout, input.expectedBalance == current.balanceMinor,
                  input.amountMinor > 0, input.amountMinor <= current.balanceMinor.magnitude,
                  !reference.isEmpty, reference.count <= 120, !current.entries.contains(where: { $0.reference == reference }),
                  let checkout = try await wallet.state(for: id).disciplinaryWalletCheckout else {
                throw Abort(.conflict, reason: "Offene Stripe-Zahlung prüfen.")
            }
            let manager = TeamTopUpManager(application: req.application)
            let order = try await manager.store.get(checkout.id)
            let config = try TeamStripeConfiguration()
            guard order.playerDebtID == id, order.livemode == config.livemode, !order.needsReview else {
                throw Abort(.conflict)
            }
            if order.checkoutStatus == "open", let session = order.checkoutSessionID {
                try await TeamStripeClient(client: req.client, configuration: config).expireCheckout(session)
            }
            try await manager.process(id: checkout.id)
        }
        let adminID = try admin.requireID()
        try await req.db.transaction { db in
            let account = PlayerDebtWallet(db: db)
            try await account.book(playerID: id, key: key, delta: input.amountMinor, admin: adminID,
                                   reference: reference, expectedBalance: input.expectedBalance)
            let number = "SP-" + input.id.uuidString
            let label = "Spielerkonto " + id.uuidString + " · Bankzahlung · " + reference
            if let existing = try await Rechnung.find(input.id, on: db) {
                guard existing.paymentSource == "playerBank", existing.kennzeichen == label,
                      existing.number == number, existing.summ == Double(input.amountMinor) / 100 else {
                    throw Abort(.conflict)
                }
                return
            }
            struct Customer: Decodable { let name: String? }
            let players = try DisciplineService(db: db).collection(Player.schema)
            let customer = try await players.findOne(["_id": id.uuidString], as: Customer.self).get()
            let invoice = Rechnung(id: input.id, team: nil, teamName: customer?.name ?? id.uuidString,
                status: .bezahlt, number: number, summ: Double(input.amountMinor) / 100, topay: 0,
                previousBalance: Double(input.expectedBalance) / 100, kennzeichen: label, created: Date())
            invoice.paymentSource = "playerBank"
            invoice.allowsStripeCreation = true
            invoice.dueDate = nil
            try await invoice.create(on: db)
        }
        return try await wallet.ledger(for: id)
    }
}
