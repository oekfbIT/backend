import Fluent
import MongoKitten
import Vapor

/// One Stripe customer per team, current owner and payment environment.
struct TeamStripeCardScope {
    let teamID: UUID
    let ownerID: UUID
    let livemode: Bool

    var key: String { "\(livemode ? "live" : "test"):\(teamID.uuidString):\(ownerID.uuidString)" }
}

struct TeamStripeCardStore {
    let store: TeamTopUpStore
    private var collection: MongoCollection { get throws { try store.collection("team_stripe_customers") } }

    func customerID(_ scope: TeamStripeCardScope) async throws -> String? {
        guard let record = try await collection.findOne(["_id": scope.key]).get() else { return nil }
        guard let id = record["customerID"] as? String, TeamStripeClient.validCardID(id, prefix: "cus") else {
            throw Abort(.conflict, reason: "Invalid saved-card customer mapping.")
        }
        return id
    }

    func ensureCustomer(_ scope: TeamStripeCardScope, stripe: TeamStripeClient) async throws -> String {
        if let id = try await customerID(scope) { return id }
        let id = try await stripe.createCardCustomer(scope)
        do {
            _ = try await collection.stripeUpsert(["$setOnInsert": ["customerID": id]], where: ["_id": scope.key]).get()
        } catch {
            guard let existing = try await customerID(scope) else { throw error }
            return existing
        }
        guard let result = try await customerID(scope) else { throw Abort(.serviceUnavailable) }
        return result
    }
}

struct TeamSavedCard: Content {
    let id: String
    let brand: String
    let last4: String
    let expMonth: Int
    let expYear: Int
}

private struct StripeCardMethod: Decodable {
    let id: String
    let customer: String?
    let livemode: Bool
    let type: String
    let card: Card?

    struct Card: Decodable {
        let brand: String
        let last4: String
        let exp_month: Int
        let exp_year: Int
    }

    func masked(customerID: String, livemode: Bool) throws -> TeamSavedCard {
        guard customer == customerID, self.livemode == livemode, type == "card",
              TeamStripeClient.validCardID(id, prefix: "pm"), let card,
              card.last4.range(of: "^[0-9]{4}$", options: .regularExpression) != nil else {
            throw Abort(.conflict, reason: "Stripe card does not belong to this team.")
        }
        return .init(id: id, brand: card.brand, last4: card.last4, expMonth: card.exp_month, expYear: card.exp_year)
    }
}

extension TeamStripeClient {
    static func validCardID(_ id: String, prefix: String) -> Bool {
        id.range(of: "^\(prefix)_[A-Za-z0-9]+$", options: .regularExpression) != nil
    }

    func createCardCustomer(_ scope: TeamStripeCardScope) async throws -> String {
        struct Customer: Decodable { let id: String; let livemode: Bool }
        let fields = [("metadata[kind]", "oekfb_team_saved_cards"), ("metadata[team_id]", scope.teamID.uuidString),
                      ("metadata[owner_id]", scope.ownerID.uuidString)]
        let response = try await client.post("https://api.stripe.com/v1/customers") { req in
            headers(&req.headers)
            req.headers.replaceOrAdd(name: "Idempotency-Key", value: "oekfb-cards-\(scope.key)")
            req.headers.contentType = .urlEncodedForm
            req.body = ByteBuffer(string: Self.form(fields))
        }.get()
        let result: Customer = try decode(response)
        guard result.livemode == scope.livemode, Self.validCardID(result.id, prefix: "cus") else { throw Abort(.conflict) }
        return result.id
    }

    func setupCard(customerID: String, key: UUID) async throws -> String {
        struct Session: Decodable {
            let mode: String
            let customer: String?
            let livemode: Bool
            let url: String?
        }
        guard let returnURL = URL(string: configuration.cardReturnURL), returnURL.scheme == "https",
              returnURL.user == nil, returnURL.password == nil, returnURL.host != nil else {
            throw Abort(.serviceUnavailable, reason: "Invalid Stripe card return URL.")
        }
        let fields = [("mode", "setup"), ("customer", customerID), ("payment_method_types[]", "card"),
                      ("success_url", returnURL.absoluteString), ("cancel_url", returnURL.absoluteString),
                      ("metadata[kind]", "oekfb_team_saved_cards")]
        let response = try await client.post("https://api.stripe.com/v1/checkout/sessions") { req in
            headers(&req.headers)
            req.headers.replaceOrAdd(name: "Idempotency-Key", value: "oekfb-card-setup-\(customerID)-\(key.uuidString)")
            req.headers.contentType = .urlEncodedForm
            req.body = ByteBuffer(string: Self.form(fields))
        }.get()
        let session: Session = try decode(response)
        guard session.mode == "setup", session.customer == customerID, session.livemode == configuration.livemode,
              let value = session.url, let url = URL(string: value), url.scheme == "https",
              url.host == "checkout.stripe.com", url.user == nil, url.password == nil else {
            throw Abort(.conflict, reason: "Invalid Stripe card setup session.")
        }
        return value
    }

    func savedCards(customerID: String) async throws -> [TeamSavedCard] {
        struct List: Decodable { let data: [StripeCardMethod]; let has_more: Bool }
        var result: [TeamSavedCard] = []
        var cursor = ""
        repeat {
            let response = try await client.get(URI(string: "https://api.stripe.com/v1/customers/\(customerID)/payment_methods?type=card&limit=100\(cursor)")) { req in
                headers(&req.headers)
            }.get()
            let page: List = try decode(response)
            let cards = try page.data.map { try $0.masked(customerID: customerID, livemode: configuration.livemode) }
            result += cards
            guard page.has_more else { return result }
            guard let last = cards.last, cursor != "&starting_after=\(last.id)" else { throw Abort(.badGateway) }
            cursor = "&starting_after=\(last.id)"
        } while true
    }

    func removeSavedCard(_ methodID: String, customerID: String) async throws {
        guard Self.validCardID(methodID, prefix: "pm") else { throw Abort(.badRequest) }
        let response = try await client.get(URI(string: "https://api.stripe.com/v1/payment_methods/\(methodID)")) { req in
            headers(&req.headers)
        }.get()
        let method: StripeCardMethod = try decode(response)
        _ = try method.masked(customerID: customerID, livemode: configuration.livemode)
        let detached = try await client.post(URI(string: "https://api.stripe.com/v1/payment_methods/\(methodID)/detach")) { req in
            headers(&req.headers)
            req.headers.contentType = .urlEncodedForm
        }.get()
        let result: StripeCardMethod = try decode(detached)
        guard result.id == methodID, result.customer == nil, result.livemode == configuration.livemode else {
            throw Abort(.conflict)
        }
    }
}
