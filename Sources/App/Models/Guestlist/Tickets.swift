import Vapor
import Fluent
import MongoKitten
import FluentMongoDriver

struct TicketType: Content, Equatable {
    let name: String
    let cents: Int
    let group: Bool
    let limit: Int
    static let standard = TicketType(name: "Standard · Erwachsene", cents: 0, group: false, limit: 10)

    static func validate(_ types: [Self]?) throws {
        guard let types else { return }
        guard types.count <= 30, Set(types.map { $0.name.lowercased() }).count == types.count,
              types.allSatisfy({ (1...80).contains($0.name.trimmingCharacters(in: .whitespacesAndNewlines).count)
                && ($0.cents == 0 || (50...500000).contains($0.cents)) && (1...100).contains($0.limit) })
        else { throw Abort(.badRequest, reason: "Ticketdaten prüfen.") }
    }

    func total(_ quantity: Int) throws -> Int {
        try Self.validate([self])
        guard quantity > 0, quantity <= limit else { throw Abort(.badRequest) }
        return group ? cents : cents * quantity
    }
}

enum Tickets {
    // Bound anonymous reservations and outbound email per instance.
    private actor Quota {
        var usage: [String: Int] = [:]
        var until = Date()
        func take(_ key: String, units: Int, limit: Int) throws {
            if Date() >= until {
                usage.removeAll()
                until = Date().addingTimeInterval(3600)
            }
            guard usage[key, default: 0] + units <= limit else { throw Abort(.tooManyRequests) }
            usage[key, default: 0] += units
        }
    }
    private static let quota = Quota()
    struct MailTransport: StorageKey {
        typealias Value = (String, String) throws -> Void
    }
    static let kind = "oekfb_event_ticket"
    static let table = "event_ticket_orders"
    static let controller = PeopleEventController(path: "people-events")
    static var base: String { (Environment.get("TICKET_ORIGIN") ?? "https://api.oekfb.eu") + "/app/events/pass/" }

    struct Entry: Content { let name, email, type, order: String }
    struct Guest: Content { let name, email: String }
    struct Person: Content {
        let name, email, code, link: String
        var revoked: Bool
        var delivered: Bool
    }
    struct Order: Codable {
        let _id, event, owner: String
        let offer: TicketType
        let quantity, amount: Int
        let created: Date
        var state: String
        var session, checkout: String?
        var people: [Person]
        var active: [Person] { people.filter { !$0.revoked } }
        var seats: Int {
            switch state {
            case "issued": return active.count
            case "draft": return created > Date().addingTimeInterval(-900) ? quantity : 0
            case "pending", "paid": return quantity
            default: return 0
            }
        }
    }
    struct View: Content {
        let id, state: String
        let offer: TicketType
        let quantity, amount: Int
        let checkout: String?
        let people: [Person]
        init(_ row: Order) {
            id = row._id
            state = row.state
            offer = row.offer
            quantity = row.quantity
            amount = row.amount
            checkout = row.state == "pending" ? row.checkout : nil
            people = row.active
        }
    }
    struct Input: Content {
        let action: String
        let id: UUID?
        let offer: TicketType?
        let quantity: Int?
        let guests: [Guest]?
        let code: UUID?
    }
    static func register(_ routes: RoutesBuilder) {
        routes.get(":id", "tickets", use: list)
        routes.post(":id", "tickets", use: change)
        routes.get("pass", ":link", ":format", use: render)
    }

    static func orders(_ event: UUID, _ db: Database) async throws -> [Order] {
        try await DisciplineService(db: db).collection(table).find(["event": event.uuidString], as: Order.self).allResults().get()
    }
    static func reserved(_ event: UUID, _ db: Database) async throws -> Int {
        try await orders(event, db).reduce(0) { $0 + $1.seats }
    }
    static func save(_ row: Order, on db: Database) async throws {
        var fields = try BSONEncoder().encode(row)
        fields["_id"] = nil
        let result = try await DisciplineService(db: db).collection(table).upsert(["$set": fields], where: ["_id": row._id]).get()
        try MongoCommentaryStore.check(result)
    }
    static func owner(_ req: Request) throws -> String {
        let key = try AppEvents.identity(req)
        if key.hasPrefix("guest:"), UUID(uuidString: String(key.dropFirst(6))) == nil { throw Abort(.unauthorized) }
        return key
    }
    @Sendable static func list(_ req: Request) async throws -> [View] {
        let id = try req.parameters.require("id", as: UUID.self)
        let key = try owner(req)
        let rows = try await orders(id, req.db).filter { $0.owner == key && $0.seats > 0 }
        for row in rows where row.state == "pending" {
            if let session = row.session { try await reconcile(row._id, session: session, app: req.application) }
        }
        let current = rows.contains { $0.state == "pending" } ? try await orders(id, req.db) : rows
        return current.filter { $0.owner == key && $0.seats > 0 }.map(View.init)
    }

    static func personalize(_ guests: [Guest], quantity: Int) throws -> [Person] {
        guard guests.count == quantity else { throw Abort(.badRequest) }
        return try guests.map {
            let name = $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...100).contains(name.count), !name.contains(where: { $0.isNewline }) else { throw Abort(.badRequest) }
            return Person(name: name, email: try PlayerAccounts.address($0.email), code: UUID().uuidString,
                          link: base + UUID().uuidString, revoked: false, delivered: false)
        }
    }

    @Sendable static func change(_ req: Request) async throws -> View {
        let id = try req.parameters.require("id", as: UUID.self)
        let key = try owner(req)
        let input = try req.content.decode(Input.self)
        let row: Order = try await controller.withRegistrationLock(eventID: id, req: req) {
            guard let event = try await PeopleEvent.find(id, on: req.db), !AppEvents.closed(event, now: Date()) else { throw Abort(.conflict) }
            let mine = try await orders(id, req.db).filter { $0.owner == key && $0.seats > 0 }
            if input.action == "reserve" {
                guard AppEvents.visible(event), AppEvents.accepts(event, now: Date()), let offer = input.offer,
                      event.offers.contains(offer), let quantity = input.quantity else { throw Abort(.conflict) }
                let amount = try offer.total(quantity)
                try await quota.take("reserve:" + (req.remoteAddress?.ipAddress ?? key), units: 1, limit: 120)
                guard !mine.contains(where: { $0.state != "issued" }) else { throw Abort(.conflict) }
                let held = try await controller.currentReservedPeople(for: id, req: req).get()
                if let max = event.maxCapacity, held + quantity > max { throw Abort(.conflict, reason: "Nicht genügend freie Plätze.") }
                var new = Order(_id: UUID().uuidString, event: id.uuidString, owner: key, offer: offer,
                    quantity: quantity, amount: amount, created: Date(), state: "draft", people: [])
                if amount > 0 {
                    try await TeamPaymentController.requirePaymentsEnabled(on: req)
                    let config = try TeamStripeConfiguration()
                    guard amount <= config.maximumMinor, config.livemode || req.application.environment != .production else { throw Abort(.serviceUnavailable) }
                    let stripe = TeamStripeClient(client: req.client, configuration: config)
                    let session = try await stripe.ticketCheckout(new)
                    guard let url = session.url else { throw Abort(.badGateway) }
                    new.session = session.id
                    new.checkout = url
                    new.state = "pending"
                }
                try await save(new, on: req.db)
                return new
            }
            guard var order = mine.first(where: { $0._id == input.id?.uuidString }) else { throw Abort(.notFound) }
            switch input.action {
            case "issue":
                guard ["paid", "draft"].contains(order.state), let guests = input.guests else { throw Abort(.conflict) }
                order.people = try personalize(guests, quantity: order.quantity)
                try await quota.take("issue:" + (req.remoteAddress?.ipAddress ?? key), units: order.quantity, limit: 300)
                order.state = "issued"
            case "cancel":
                if order.state == "issued" {
                    guard let index = order.people.firstIndex(where: { $0.code == input.code?.uuidString && !$0.revoked }) else { throw Abort(.notFound) }
                    order.people[index].revoked = true
                    if order.active.isEmpty { order.state = "cancelled" }
                } else {
                    if order.state == "pending", let session = order.session {
                        try await TeamStripeClient(client: req.client, configuration: TeamStripeConfiguration()).expireCheckout(session)
                    }
                    guard order.state != "paid" else { throw Abort(.conflict) }
                    order.state = "cancelled"
                }
            default: throw Abort(.badRequest)
            }
            try await save(order, on: req.db)
            return order
        }
        if input.action == "issue" {
            // delivery is performed outside the registration lease
            var result = row
            for (i,p) in row.people.enumerated() {
                do {
                    try await quota.take("mail:" + p.email, units: 1, limit: 12)
                    if let deliver = req.application.storage[MailTransport.self] {
                        try deliver(p.email, p.link)
                    } else {
                        try await EmailController().sendNotice(req, to: p.email, subject: "Dein ÖKFB-Ticket",
                        body: "Hier findest du dein persönliches Ticket und den PDF-Download.\n" + p.link + "/view", action: p.link + "/view")
                    }
                    _ = try await DisciplineService(db: req.db).set(table, where: ["_id": row._id],
                        changes: ["$set": ["people.\(i).delivered": true] as Document])
                    result.people[i].delivered = true
                } catch { req.logger.warning("Ticket mail delivery failed") }
            }
            return View(result)
        }
        return View(row)
    }

    static func reconcile(_ id: String, session: String, app: Application) async throws {
        let store = DisciplineService(db: app.db)
        let filter: Document = ["_id": id, "session": session, "state": "pending"]
        guard let row = try await store.collection(table).findOne(filter, as: Order.self).get() else { return }
        let config = try TeamStripeConfiguration()
        let s = try await TeamStripeClient(client: app.client, configuration: config).retrieveCheckout(session)
        guard s.id == session, s.mode == "payment", s.metadata["kind"] == kind, s.metadata["order"] == id,
              s.client_reference_id == id, s.currency == "eur", s.livemode == config.livemode, s.amount_total == row.amount else { throw Abort(.conflict) }
        if s.status == "expired" {
            _ = try await store.set(table, where: filter, changes: ["$set": ["state": "expired"] as Document])
        } else if s.status == "complete", s.payment_status == "paid", let intent = s.payment_intent?.id {
            _ = try await store.set(table, where: filter, changes: ["$set": ["state": "paid", "intent": intent, "paidAt": Date()] as Document])
        }
    }
}

extension TeamStripeClient {
    func ticketCheckout(_ row: Tickets.Order) async throws -> TeamStripeCheckoutSession {
        let urls = try configuration.checkoutReturnURLs(topUpID: row._id, playerDebt: true)
        func ticketReturn(_ raw: String) throws -> String {
            guard var url = URLComponents(string: raw) else { throw Abort(.serviceUnavailable) }
            url.queryItems = (url.queryItems ?? []).filter { $0.name != "player_payment" }
                + [URLQueryItem(name: "ticket_event", value: row.event)]
            guard let result = url.string else { throw Abort(.serviceUnavailable) }
            return result
        }
        let fields = [("mode","payment"), ("payment_method_types[]","card"), ("success_url",try ticketReturn(urls.success)),
            ("cancel_url",try ticketReturn(urls.cancel)), ("client_reference_id",row._id), ("metadata[kind]",Tickets.kind),
            ("metadata[order]",row._id), ("line_items[0][price_data][currency]","eur"),
            ("line_items[0][price_data][unit_amount]",String(row.offer.cents)),
            ("line_items[0][price_data][product_data][name]","ÖKFB · Teilnahmevorbereitung und Ticket · " + row.offer.name),
            ("line_items[0][quantity]",String(row.offer.group ? 1 : row.quantity)),
            ("expires_at",String(Int(Date().timeIntervalSince1970) + 1900))]
        let response = try await client.post("https://api.stripe.com/v1/checkout/sessions") { req in
            headers(&req.headers)
            req.headers.replaceOrAdd(name: "Idempotency-Key", value: "ticket-" + row._id)
            req.headers.contentType = .urlEncodedForm
            req.body = ByteBuffer(string: Self.form(fields))
        }.get()
        return try decode(response)
    }
}
