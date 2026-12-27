import Vapor
import Fluent
import FluentMongoDriver
import MongoKitten

enum AppEvents {
    static func register(_ root: RoutesBuilder) {
        let routes = root.grouped("events").grouped(Token.authenticator(), ProtectedResponseMiddleware())
        routes.get(use: list)
        Tickets.register(routes)
    }

    struct Item: Content {
        let id: UUID
        let title: String
        let subtitle, text, image, location: String?
        let startDate, endDate: Date?
        let past, canRespond: Bool
        let eventType: String?
        let ticketTypes: [TicketType]
        let prizes: [EventPrize]?
        let count: Int
    }

    static func visible(_ event: PeopleEvent, now: Date = Date()) -> Bool {
        guard event.appVisible ?? (event.isPublicRegistrationVisible || event.id == MeistercupDemoMigration().id),
              event.visibleFrom.map({ $0 <= now }) ?? true,
              event.visibleUntil.map({ now < $0 }) ?? true else { return false }
        // The published legacy Gala Night has no dates.
        return event.startDate != nil || event.endDate != nil || event.id == PeopleEvent.legacyGalaID
    }

    static func closed(_ event: PeopleEvent, now: Date) -> Bool {
        guard let end = event.endDate ?? event.startDate else { return true }
        return end <= now
    }

    static func accepts(_ event: PeopleEvent, now: Date) -> Bool {
        !closed(event, now: now) && event.isRegistrationOpen != false &&
            (event.registrationDeadline.map { $0 > now } ?? true)
    }

    static func identity(_ req: Request) throws -> String {
        if let user = req.auth.get(User.self) { return try user.requireID().uuidString }
        guard req.headers.bearerAuthorization == nil else { throw Abort(.unauthorized) }
        guard let guest = req.headers.first(name: "X-Event-Guest"),
              (16...80).contains(guest.utf8.count),
              guest.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { throw Abort(.badRequest) }
        return "guest:" + guest
    }

    private static func item(_ event: PeopleEvent, _ req: Request, _ actor: String?) async throws -> Item? {
        let id = try event.requireID()
        let orders = try await Tickets.orders(id, req.db)
        let listed = visible(event)
        guard listed || orders.contains(where: { $0.owner == actor && $0.seats > 0 }) else { return nil }
        let count = orders.filter { $0.state == "issued" }.reduce(0) { $0 + $1.seats }
        let now = Date()
        return Item(id: id, title: event.title ?? "Event", subtitle: event.subtitle,
                    text: event.text, image: event.image, location: event.location,
                    startDate: event.startDate, endDate: event.endDate,
                    past: closed(event, now: now), canRespond: listed && accepts(event, now: now),
                    eventType: event.eventType, ticketTypes: event.offers, prizes: event.prizes, count: count)
    }

    @Sendable static func list(_ req: Request) async throws -> [Item] {
        let events = try await PeopleEvent.query(on: req.db).sort(\.$startDate).all()
        let actor = try? identity(req)
        return try await events.asyncMap { try await item($0, req, actor) }.compactMap { $0 }
    }

}

// Seed once so deleting the test event in administration is permanent.
struct MeistercupDemoMigration: AsyncMigration {
    let id = UUID(uuidString: "8ED58C2E-3FE9-409E-8D5A-932A2C0E4793")!
    func prepare(on database: Database) async throws {
        guard try await PeopleEvent.find(id, on: database) == nil else { return }
        let date = ISO8601DateFormatter()
        let event = PeopleEvent(id: id, title: "ÖKFB Meistercup 2027",
            subtitle: "16 Teams · Ein Titel · Testevent",
            text: "Die besten Teams aller Ligen kämpfen in Golling um den Meistercup. Auf den Sieger wartet ein Startplatz in der EMF Champions League. LAOLA1 überträgt die gesamte K.-o.-Phase live.\n\nTestveranstaltung – Termin und Programm sind beispielhaft.",
            image: "https://firebasestorage.googleapis.com/v0/b/oekfbbucket.appspot.com/o/news%2F1778872460967%2Fnews-image.jpeg?alt=media&token=c9091403-706b-417d-9661-43583fa903ba",
            location: "SC Golling, Salzburg",
            startDate: date.date(from: "2027-03-20T10:00:00+01:00"),
            endDate: date.date(from: "2027-03-20T18:00:00+01:00"),
            tag: "meistercup-demo", publicRegistrationEnabled: false)
        try await event.create(on: database)
    }
    func revert(on database: Database) async throws {
        try await PeopleEvent.find(id, on: database)?.delete(on: database)
    }
}
