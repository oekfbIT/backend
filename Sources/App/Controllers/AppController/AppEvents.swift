import Vapor
import Fluent
import FluentMongoDriver
import MongoKitten

enum AppEvents {
    static func register(_ root: RoutesBuilder) {
        let routes = root.grouped("events").grouped(Token.authenticator(), ProtectedResponseMiddleware())
        routes.get(use: list)
        routes.put(":id", "attendance", use: respond)
    }

    struct Attendance: Content { let going: Bool }
    struct Item: Content {
        let id: UUID
        let title: String
        let subtitle, text, image, location: String?
        let startDate, endDate: Date?
        let past, canRespond: Bool
        let going: Bool?
        let prizes: [EventPrize]?
        let count: Int
    }

    static func visible(_ event: PeopleEvent) -> Bool {
        guard event.isPublicRegistrationVisible || event.id == MeistercupDemoMigration().id else { return false }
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

    private static func identity(_ req: Request) throws -> String {
        if let user = req.auth.get(User.self) { return try user.requireID().uuidString }
        guard req.headers.bearerAuthorization == nil else { throw Abort(.unauthorized) }
        guard let guest = req.headers.first(name: "X-Event-Guest"),
              (16...80).contains(guest.utf8.count),
              guest.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { throw Abort(.badRequest) }
        return "guest:" + guest
    }

    private static func item(_ event: PeopleEvent, _ req: Request, _ actor: String) async throws -> Item {
        let id = try event.requireID()
        let store = try DisciplineService(db: req.db).collection("app_event_attendance")
        let mine = try await store.findOne(["_id": id.uuidString + ":" + actor]).get()
        let count = try await store.count(["event": id.uuidString, "going": true]).get()
        let now = Date()
        return Item(id: id, title: event.title ?? "Event", subtitle: event.subtitle,
                    text: event.text, image: event.image, location: event.location,
                    startDate: event.startDate, endDate: event.endDate,
                    past: closed(event, now: now), canRespond: accepts(event, now: now),
                    going: mine?["going"] as? Bool, prizes: event.prizes, count: count)
    }

    @Sendable static func list(_ req: Request) async throws -> [Item] {
        let actor = try identity(req)
        let events = try await PeopleEvent.query(on: req.db).sort(\.$startDate).all()
        return try await events.filter(visible)
            .asyncMap { try await item($0, req, actor) }
    }

    @Sendable static func respond(_ req: Request) async throws -> Item {
        let actor = try identity(req)
        let id = try req.parameters.require("id", as: UUID.self)
        guard let event = try await PeopleEvent.find(id, on: req.db), visible(event) else { throw Abort(.notFound) }
        guard accepts(event, now: Date()) else { throw Abort(.conflict) }
        let input = try req.content.decode(Attendance.self)
        let store = try DisciplineService(db: req.db).collection("app_event_attendance")
        let fields: Document = ["event": id.uuidString, "going": input.going]
        let result = try await store.upsert(["$set": fields], where: ["_id": id.uuidString + ":" + actor]).get()
        try MongoCommentaryStore.check(result)
        return try await item(event, req, actor)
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
