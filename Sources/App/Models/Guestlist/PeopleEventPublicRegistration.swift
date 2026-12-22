import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor

extension PeopleEvent {
    // The existing homepage used a direct link to this particular Gala Night.
    // Other events require an explicit publication choice in administration.
    static let legacyGalaID = UUID(uuidString: "3809BD4F-D26A-4C12-9C81-3E674531AF79")!

    var isPublicRegistrationVisible: Bool {
        publicRegistrationEnabled ?? (id == Self.legacyGalaID)
    }

    func registrationState(reserved: Int, now: Date = .viennaNow) -> String {
        if isRegistrationOpen != true { return "closed" }
        if let end = endDate ?? startDate, end <= now { return "ended" }
        if let deadline = registrationDeadline, deadline < now { return "deadline" }
        if let capacity = maxCapacity, reserved >= capacity { return "full" }
        return "open"
    }
}

extension PeopleEventController {
    struct PublicEvent: Content {
        let id: UUID
        let title: String?
        let subtitle: String?
        let text: String?
        let image: String?
        let location: String?
        let startDate: Date?
        let endDate: Date?
        let registrationDeadline: Date?
        let tag: String?
        let registrationState: String
        let remainingPlaces: Int?

        init(event: PeopleEvent, reserved: Int) throws {
            id = try event.requireID()
            title = event.title
            subtitle = event.subtitle
            text = event.text
            image = event.image
            location = event.location
            startDate = event.startDate
            endDate = event.endDate
            registrationDeadline = event.registrationDeadline
            tag = event.tag
            registrationState = event.registrationState(reserved: reserved)
            remainingPlaces = event.maxCapacity.map { max(0, $0 - reserved) }
        }
    }

    struct PublicRegistration: Content {
        let requestId: UUID
        let name: String
        let team: String?
        let email: String
        let phone: String
        let numberOfPeople: Int
        let notes: String?

        func validatedGuest() throws -> PeopleEventGuestCreateDTO {
            func trimmed(_ value: String?) -> String? {
                let result = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return result.isEmpty ? nil : result
            }
            guard let name = trimmed(name), name.count <= 150,
                  let email = trimmed(email), email.count <= 254,
                  email.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil,
                  let phone = trimmed(phone), phone.count <= 40,
                  (1...1000).contains(numberOfPeople),
                  (team?.count ?? 0) <= 150, (notes?.count ?? 0) <= 2000 else {
                throw Abort(.badRequest, reason: "Bitte Namen, E-Mail, Telefonnummer und Personenzahl prüfen.")
            }
            return .init(name: name, team: trimmed(team), email: email.lowercased(), phone: phone,
                         numberOfPeople: numberOfPeople, additionalGuestNames: nil, status: "open", notes: trimmed(notes))
        }
    }

    struct PublicRegistrationReceipt: Content {
        let id: UUID
        let numberOfPeople: Int
        let status: String
    }

    func setupPublicRoutes(on app: RoutesBuilder) {
        let events = app.grouped("webClient", "people-events")
        events.get(use: publicEvents)
        events.get(":id", use: publicEvent)
        events.on(.POST, ":id", "register", body: .collect(maxSize: "16kb"), use: publicRegister)
    }

    func publicEvents(req: Request) async throws -> [PublicEvent] {
        let events = try await PeopleEvent.query(on: req.db).sort(\.$startDate, .ascending).all()
        var result: [PublicEvent] = []
        for event in events where event.isPublicRegistrationVisible {
            let reserved = try await currentReservedPeople(for: event.requireID(), req: req).get()
            result.append(try .init(event: event, reserved: reserved))
        }
        return result
    }

    func publicEvent(req: Request) async throws -> PublicEvent {
        let id = try req.parameters.require("id", as: UUID.self)
        guard let event = try await PeopleEvent.find(id, on: req.db),
              event.isPublicRegistrationVisible else { throw Abort(.notFound) }
        return try await .init(event: event, reserved: currentReservedPeople(for: id, req: req).get())
    }

    func publicRegister(req: Request) async throws -> PublicRegistrationReceipt {
        let id = try req.parameters.require("id", as: UUID.self)
        let input = try req.content.decode(PublicRegistration.self)
        let guest = try input.validatedGuest()
        let result = try await withRegistrationLock(eventID: id, req: req) {
            try await self.addGuest(eventID: id, dto: guest, requestID: input.requestId, req: req)
        }
        guard let guestID = result.id else { throw Abort(.internalServerError) }
        return .init(id: guestID, numberOfPeople: result.numberOfPeople ?? 1, status: result.status ?? "open")
    }

    // Serialize capacity checks with every registration and administrative guest mutation.
    // The lease lives on the event itself so another backend instance sees it too.
    func withRegistrationLock<T>(eventID: UUID, req: Request, _ operation: () async throws -> T) async throws -> T {
        guard let db = req.db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }
        let collection = db.raw[PeopleEvent.schema]
        let key = try BSONEncoder().encodePrimitive(eventID)!
        let owner = UUID().uuidString
        let now = Date()
        let reply = try await collection.findOneAndUpdate(where: [
            "_id": key,
            "$or": [["registrationLeaseUntil": Null()] as Document,
                    ["registrationLeaseUntil": ["$lte": now] as Document]]
        ], to: ["$set": ["registrationLeaseUntil": now.addingTimeInterval(120), "registrationLeaseOwner": owner] as Document])
            .execute().get()
        guard reply.ok == 1 else { throw reply }
        guard reply.value != nil else {
            guard try await PeopleEvent.find(eventID, on: req.db) != nil else { throw Abort(.notFound) }
            throw Abort(.conflict, reason: "Die Gästeliste wird gerade aktualisiert. Bitte erneut versuchen.")
        }
        func release() async {
            do {
                let result = try await collection.updateOne(where: ["_id": key, "registrationLeaseOwner": owner],
                    to: ["$unset": ["registrationLeaseUntil": 1, "registrationLeaseOwner": 1]]).get()
                try MongoCommentaryStore.check(result)
            } catch {
                req.logger.warning("Could not release event registration lease; it will expire.")
            }
        }
        do {
            let result = try await operation()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    func addGuest(eventID: UUID, dto: PeopleEventGuestCreateDTO, requestID: UUID? = nil, req: Request) async throws -> PeopleEventGuestResponseDTO {
        let count = dto.numberOfPeople ?? 1
        guard !dto.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              count > 0 else { throw Abort(.badRequest, reason: "Name und Personenzahl sind erforderlich.") }
        guard let event = try await PeopleEvent.find(eventID, on: req.db) else { throw Abort(.notFound) }
        if let requestID {
            guard event.isPublicRegistrationVisible else { throw Abort(.notFound) }
            // A retry after a lost response must return the original reservation.
            if let existing = try await PeopleEventGuest.find(requestID, on: req.db) {
                guard existing.$event.id == eventID, existing.name == dto.name, existing.email == dto.email,
                      existing.phone == dto.phone, existing.team == dto.team,
                      existing.numberOfPeople == count, existing.notes == dto.notes else {
                    throw Abort(.conflict, reason: "Diese Anfragereferenz wurde bereits verwendet.")
                }
                return .init(from: existing)
            }
        }
        let reserved = try await currentReservedPeople(for: eventID, req: req).get()
        if requestID != nil {
            guard event.registrationState(reserved: reserved) == "open" else {
                throw Abort(.conflict, reason: "Eine Anmeldung ist derzeit nicht möglich.")
            }
        } else {
            try validateRegistrationIsPossible(event: event)
        }
        if let capacity = event.maxCapacity, count > max(0, capacity - reserved) {
            throw Abort(.conflict, reason: "Nicht genügend freie Plätze.")
        }
        let guest = dto.toModel(eventID: eventID)
        if let requestID { guest.id = requestID }
        try await guest.create(on: req.db)
        return .init(from: guest)
    }
}
