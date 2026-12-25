import Fluent
import MongoKitten
import Vapor

struct PlayerDebtWallet {
    let db: Database
    static let balance = "disciplinaryWalletMinor"
    private static let payments = "disciplinaryWalletCheckout"

    struct State: Decodable {
        var disciplinaryWalletMinor: Int?
        var disciplinaryWalletCheckout: Checkout?
        var balance: Int { disciplinaryWalletMinor ?? 0 }
    }

    struct Checkout: Codable {
        let id: String
        let key: String
        let amountMinor: Int
        let teamID: UUID
        let userID: UUID
        let livemode: Bool
    }

    func state(for playerID: UUID) async throws -> State {
        let players = try DisciplineService(db: db).collection(Player.schema)
        guard let value = try await players.findOne(["_id": playerID.uuidString], as: State.self).get() else {
            throw Abort(.notFound)
        }
        return value
    }

    func book(playerID: UUID, key: String, delta: Int) async throws {
        let players = try DisciplineService(db: db).collection(Player.schema)
        let receipt = "disciplinaryWalletReceipts.\(key)"
        let changed = try await DisciplineService(db: db).set(Player.schema,
            where: ["_id": playerID.uuidString, receipt: Null()], changes: [
                "$inc": [Self.balance: delta] as Document,
                "$set": [receipt: delta] as Document
            ])
        if !changed {
            guard try await players.findOne(["_id": playerID.uuidString, receipt: delta]).get() != nil else {
                throw Abort(.conflict, reason: "Die Buchung konnte nicht bestätigt werden.")
            }
        }
    }

    private func hasPendingPersonalFine(for playerIDs: [UUID]) async throws -> Bool {
        let records = try DisciplineService(db: db).collection(Strafsenat.schema)
        return try await records.findOne(["review.subjects": ["$elemMatch": [
            "playerId": ["$in": playerIDs.map(\.uuidString)] as Document, "personalFine": true,
            "$or": [["final": Null()] as Document, ["fineBookings.deltaCents": ["$gt": 0] as Document] as Document]
        ] as Document] as Document]).get() != nil
    }

    func hasPendingPersonalFine(for playerID: UUID) async throws -> Bool {
        try await hasPendingPersonalFine(for: [playerID])
    }

    func requireClear(_ playerID: UUID) async throws {
        try await requireClear([playerID])
    }

    func requireClear(_ playerIDs: [UUID]) async throws {
        let players = try DisciplineService(db: db).collection(Player.schema)
        // Read pending bookings first. Settling them debits the wallet before clearing the pending marker.
        guard try await !hasPendingPersonalFine(for: playerIDs),
              try await players.findOne([
                "_id": ["$in": playerIDs.map(\.uuidString)] as Document, Self.balance: ["$lt": 0] as Document
              ]).get() == nil else {
            throw Abort(.forbidden, reason: "Das Spielerprofil ist wegen einer offenen persönlichen Geldstrafe gesperrt.")
        }
    }

    func reserve(playerID: UUID, teamID: UUID, userID: UUID, config: TeamStripeConfiguration) async throws -> Checkout {
        let service = DisciplineService(db: db)
        for _ in 0..<8 {
            let current = try await state(for: playerID)
            if let existing = current.disciplinaryWalletCheckout {
                guard existing.userID == userID, existing.livemode == config.livemode else {
                    throw Abort(.conflict, reason: "Die laufende Zahlung muss zuerst im ursprünglichen Konto oder Zahlungsmodus abgeschlossen werden.")
                }
                return existing
            }
            guard current.balance < 0 else { throw Abort(.conflict, reason: "Es ist keine Geldstrafe offen.") }
            let key = UUID().uuidString
            let id = TeamTopUp.identifier(teamID: teamID, userID: userID, key: key, livemode: config.livemode)
            let owed = current.balance.magnitude
            let amount = max(50, Int(min(owed, UInt(config.maximumMinor))))
            let checkout = Checkout(id: id, key: key, amountMinor: amount, teamID: teamID, userID: userID, livemode: config.livemode)
            let filter: Document = ["_id": playerID.uuidString, Self.payments: Null(), Self.balance: current.balance]
            if try await service.set(Player.schema, where: filter,
                changes: ["$set": [Self.payments: try BSONEncoder().encode(checkout)] as Document]) { return checkout }
        }
        throw Abort(.conflict, reason: "Die Geldstrafe wurde gleichzeitig geändert. Bitte versuche es erneut.")
    }

    func release(playerID: UUID, checkoutID: String) async throws {
        _ = try await DisciplineService(db: db).set(Player.schema,
            where: ["_id": playerID.uuidString, "\(Self.payments).id": checkoutID],
            changes: ["$unset": [Self.payments: 1] as Document])
    }
}
