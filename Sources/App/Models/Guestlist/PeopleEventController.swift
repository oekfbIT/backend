//
//
//  Copyright © 2023.
//  Alon Yakobichvili
//  All rights reserved.
//

import Vapor
import Fluent

final class PeopleEventController: RouteCollection {
    let repository: StandardControllerRepository<PeopleEvent>

    init(path: String) {
        self.repository = StandardControllerRepository<PeopleEvent>(path: path)
    }

    func setupRoutes(on app: RoutesBuilder) throws {
        let route = app.grouped(PathComponent(stringLiteral: repository.path))

        // MARK: - Event Routes

        route.post(use: createEvent)
        route.get(use: getAllEvents)
        route.get("with-counts", use: getAllEventsWithCounts)

        route.get(":id", use: getEventByID)
        route.patch(":id", use: updateEventByID)
        route.delete(":id", use: deleteEventByID)

        // MARK: - Guest List Routes

        route.get(":id", "guests", use: getGuestsForEvent)
        route.post(":id", "guests", use: addGuestToEvent)
        route.post(":id", "register", use: addGuestToEvent)

        route.get(":id", "guests", ":guestID", use: getGuestByID)
        route.patch(":id", "guests", ":guestID", use: updateGuestByID)
        route.delete(":id", "guests", ":guestID", use: deleteGuestFromEvent)

        // MARK: - Utility Routes

        route.get(":id", "summary", use: getEventSummary)
        route.patch(":id", "open", use: openRegistration)
        route.patch(":id", "close", use: closeRegistration)
    }

    func boot(routes: RoutesBuilder) throws {
        try setupRoutes(on: routes)
    }

    // MARK: - Events

    func createEvent(req: Request) throws -> EventLoopFuture<PeopleEvent> {
        let dto = try req.content.decode(PeopleEventCreateDTO.self)
        try TicketType.validate(dto.ticketTypes)
        try dto.prizes?.forEach { try $0.validate() }
        let event = dto.toModel()
        try event.validateSettings()

        return event.save(on: req.db).map { event }
    }

    func getAllEvents(req: Request) throws -> EventLoopFuture<[PeopleEvent]> {
        PeopleEvent.query(on: req.db)
            .sort(\.$created, .descending)
            .all()
    }

    func getEventByID(req: Request) throws -> EventLoopFuture<PeopleEvent> {
        guard let id = req.parameters.get("id", as: PeopleEvent.IDValue.self) else {
            throw Abort(.badRequest)
        }

        return PeopleEvent.find(id, on: req.db)
            .unwrap(or: Abort(.notFound))
    }

    func updateEventByID(req: Request) async throws -> PeopleEvent {
        let id = try req.parameters.require("id", as: UUID.self)
        return try await withRegistrationLock(eventID: id, req: req) {
            try await self.updateEventUnlocked(req: req).get()
        }
    }

    private func updateEventUnlocked(req: Request) throws -> EventLoopFuture<PeopleEvent> {
        guard let id = req.parameters.get("id", as: PeopleEvent.IDValue.self) else {
            throw Abort(.badRequest)
        }

        let dto = try req.content.decode(PeopleEventUpdateDTO.self)
        try TicketType.validate(dto.ticketTypes)
        try dto.prizes?.forEach { try $0.validate() }

        return PeopleEvent.find(id, on: req.db)
            .unwrap(or: Abort(.notFound))
            .flatMap { existing in
                if let value = dto.title { existing.title = value }
                if let value = dto.subtitle { existing.subtitle = value }
                if let value = dto.text { existing.text = value }
                if let value = dto.image { existing.image = value }
                if let value = dto.location { existing.location = value }
                if let value = dto.startDate { existing.startDate = value }
                if let value = dto.endDate { existing.endDate = value }
                if let value = dto.maxCapacity { existing.maxCapacity = value }
                if let value = dto.isRegistrationOpen { existing.isRegistrationOpen = value }
                if let value = dto.registrationDeadline { existing.registrationDeadline = value }
                if let value = dto.eventType { existing.eventType = value }
                if let value = dto.appVisible { existing.appVisible = value }
                if let value = dto.visibleFrom { existing.visibleFrom = value }
                if let value = dto.visibleUntil { existing.visibleUntil = value }
                for field in dto.clearFields ?? [] {
                    switch field {
                    case "visibleFrom": existing.visibleFrom = nil
                    case "visibleUntil": existing.visibleUntil = nil
                    case "registrationDeadline": existing.registrationDeadline = nil
                    case "maxCapacity": existing.maxCapacity = nil
                    case "endDate": existing.endDate = nil
                    case "startDate": existing.startDate = nil
                    default: return req.eventLoop.makeFailedFuture(Abort(.badRequest))
                    }
                }
                do { try existing.validateSettings() }
                catch { return req.eventLoop.makeFailedFuture(error) }
                if let types = dto.ticketTypes { existing.ticketTypes = types }
                if let prizes = dto.prizes { existing.prizes = prizes }
                if let value = dto.tag { existing.tag = value }
                if let value = dto.publicRegistrationEnabled { existing.publicRegistrationEnabled = value }

                return existing.update(on: req.db).map { existing }
            }
    }

    func deleteEventByID(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("id", as: UUID.self)
        return try await withRegistrationLock(eventID: id, req: req) {
            try await self.deleteEventUnlocked(req: req).get()
        }
    }

    private func deleteEventUnlocked(req: Request) throws -> EventLoopFuture<HTTPStatus> {
        guard let id = req.parameters.get("id", as: PeopleEvent.IDValue.self) else {
            throw Abort(.badRequest)
        }

        return PeopleEvent.find(id, on: req.db)
            .unwrap(or: Abort(.notFound))
            .flatMap { event in
                event.delete(on: req.db).transform(to: .ok)
            }
    }

    // MARK: - Guests

    func addGuestToEvent(req: Request) async throws -> PeopleEventGuestResponseDTO {
        let eventID = try req.parameters.require("id", as: UUID.self)
        let dto = try req.content.decode(PeopleEventGuestCreateDTO.self)
        return try await withRegistrationLock(eventID: eventID, req: req) {
            try await self.addGuest(eventID: eventID, dto: dto, req: req)
        }
    }

    func getGuestsForEvent(req: Request) throws -> EventLoopFuture<[PeopleEventGuestResponseDTO]> {
        guard let eventID = req.parameters.get("id", as: PeopleEvent.IDValue.self) else {
            throw Abort(.badRequest)
        }

        return PeopleEventGuest.query(on: req.db)
            .filter(\.$event.$id == eventID)
            .sort(\.$created, .descending)
            .all()
            .map { guests in
                guests.map { PeopleEventGuestResponseDTO(from: $0) }
            }
    }

    func getGuestByID(req: Request) throws -> EventLoopFuture<PeopleEventGuestResponseDTO> {
        guard let eventID = req.parameters.get("id", as: PeopleEvent.IDValue.self),
              let guestID = req.parameters.get("guestID", as: PeopleEventGuest.IDValue.self) else {
            throw Abort(.badRequest)
        }

        return PeopleEventGuest.query(on: req.db)
            .filter(\.$id == guestID)
            .filter(\.$event.$id == eventID)
            .first()
            .unwrap(or: Abort(.notFound))
            .map { PeopleEventGuestResponseDTO(from: $0) }
    }

    func updateGuestByID(req: Request) async throws -> PeopleEventGuestResponseDTO {
        let id = try req.parameters.require("id", as: UUID.self)
        return try await withRegistrationLock(eventID: id, req: req) {
            try await self.updateGuestUnlocked(req: req).get()
        }
    }

    private func updateGuestUnlocked(req: Request) throws -> EventLoopFuture<PeopleEventGuestResponseDTO> {
        guard let eventID = req.parameters.get("id", as: PeopleEvent.IDValue.self),
              let guestID = req.parameters.get("guestID", as: PeopleEventGuest.IDValue.self) else {
            throw Abort(.badRequest)
        }

        let dto = try req.content.decode(PeopleEventGuestUpdateDTO.self)

        if let numberOfPeople = dto.numberOfPeople, numberOfPeople <= 0 {
            throw Abort(.badRequest, reason: "Number of people must be at least 1.")
        }

        return PeopleEventGuest.query(on: req.db)
            .filter(\.$id == guestID)
            .filter(\.$event.$id == eventID)
            .first()
            .unwrap(or: Abort(.notFound))
            .flatMap { existing in
                let oldPeopleCount = existing.status == "cancelled" ? 0 : (existing.numberOfPeople ?? 1)
                let newPeopleCount = dto.numberOfPeople ?? existing.numberOfPeople ?? 1
                let newStatus = dto.status ?? existing.status
                let shouldCountReservation = newStatus != "cancelled"

                return PeopleEvent.find(eventID, on: req.db)
                    .unwrap(or: Abort(.notFound))
                    .flatMap { event in
                        self.currentReservedPeople(for: eventID, req: req)
                            .flatMap { currentReservedPeople in
                                let adjustedPeopleCount: Int

                                if shouldCountReservation {
                                    adjustedPeopleCount = currentReservedPeople - oldPeopleCount + newPeopleCount
                                } else {
                                    adjustedPeopleCount = currentReservedPeople - oldPeopleCount
                                }

                                if let maxCapacity = event.maxCapacity,
                                   adjustedPeopleCount > maxCapacity {
                                    return req.eventLoop.makeFailedFuture(
                                        Abort(.badRequest, reason: "Event capacity exceeded.")
                                    )
                                }

                                if let value = dto.name { existing.name = value }
                                if let value = dto.team { existing.team = value }
                                if let value = dto.email { existing.email = value }
                                if let value = dto.phone { existing.phone = value }
                                if let value = dto.numberOfPeople { existing.numberOfPeople = value }
                                if let value = dto.additionalGuestNames { existing.additionalGuestNames = value }
                                if let value = dto.status { existing.status = value }
                                if let value = dto.notes { existing.notes = value }

                                return existing.update(on: req.db)
                                    .map { PeopleEventGuestResponseDTO(from: existing) }
                            }
                    }
            }
    }

    func deleteGuestFromEvent(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("id", as: UUID.self)
        return try await withRegistrationLock(eventID: id, req: req) {
            try await self.deleteGuestUnlocked(req: req).get()
        }
    }

    private func deleteGuestUnlocked(req: Request) throws -> EventLoopFuture<HTTPStatus> {
        guard let eventID = req.parameters.get("id", as: PeopleEvent.IDValue.self),
              let guestID = req.parameters.get("guestID", as: PeopleEventGuest.IDValue.self) else {
            throw Abort(.badRequest)
        }

        return PeopleEventGuest.query(on: req.db)
            .filter(\.$id == guestID)
            .filter(\.$event.$id == eventID)
            .first()
            .unwrap(or: Abort(.notFound))
            .flatMap { guest in
                guest.delete(on: req.db).transform(to: .ok)
            }
    }

    // MARK: - Summary

    func getEventSummary(req: Request) async throws -> PeopleEventSummaryDTO {
        let id = try req.parameters.require("id", as: UUID.self)
        guard let event = try await PeopleEvent.find(id, on: req.db) else { throw Abort(.notFound) }
        let guests = try await PeopleEventGuest.query(on: req.db).filter(\.$event.$id == id).sort(\.$created, .descending).all()
        let active = guests.filter { $0.status != "cancelled" }
        let orders = try await Tickets.orders(id, req.db).filter { $0.state == "issued" }
        let enabled = try await TeamPaymentController.paymentsEnabled(on: req)
        let config = try? TeamStripeConfiguration()
        let cardMode: String
        if !enabled { cardMode = "disabled" }
        else if let config, (try? config.checkoutReturnURLs(topUpID: "check", playerDebt: true)) != nil {
            cardMode = config.livemode ? "live" : req.application.environment == .production ? "disabled" : "test"
        } else { cardMode = "unconfigured" }
        return PeopleEventSummaryDTO(cardMode: cardMode, maxCents: config?.maximumMinor, event: PeopleEventResponseDTO(from: event, registeredGuests: active.count,
            registeredPeople: orders.reduce(0) { $0 + $1.seats } + active.reduce(0) { $0 + ($1.numberOfPeople ?? 1) }),
            guests: guests.map { PeopleEventGuestResponseDTO(from: $0) },
            tickets: orders.flatMap { order in order.active.map { Tickets.Entry(name: $0.name, email: $0.email, type: order.offer.name, order: order._id) } })
    }

    func getAllEventsWithCounts(req: Request) throws -> EventLoopFuture<[PeopleEventResponseDTO]> {
        return PeopleEvent.query(on: req.db)
            .sort(\.$created, .descending)
            .all()
            .flatMap { events in
                let futures = events.map { event -> EventLoopFuture<PeopleEventResponseDTO> in
                    guard let eventID = event.id else {
                        return req.eventLoop.makeSucceededFuture(
                            PeopleEventResponseDTO(from: event)
                        )
                    }

                    let issued = req.eventLoop.makeFutureWithTask {
                        try await Tickets.orders(eventID, req.db).filter { $0.state == "issued" }.reduce(0) { $0 + $1.seats }
                    }
                    return PeopleEventGuest.query(on: req.db)
                        .filter(\.$event.$id == eventID)
                        .all().and(issued)
                        .map { guests, ticketCount in
                            let activeGuests = guests.filter { $0.status != "cancelled" }
                            let registeredPeople = ticketCount + activeGuests.reduce(0) { result, guest in
                                result + (guest.numberOfPeople ?? 1)
                            }

                            return PeopleEventResponseDTO(
                                from: event,
                                registeredGuests: activeGuests.count,
                                registeredPeople: registeredPeople
                            )
                        }
                }

                return EventLoopFuture.whenAllSucceed(futures, on: req.eventLoop)
            }
    }

    // MARK: - Open / Close Registration

    func openRegistration(req: Request) async throws -> PeopleEvent {
        try await setRegistrationOpen(true, req: req)
    }

    func closeRegistration(req: Request) async throws -> PeopleEvent {
        try await setRegistrationOpen(false, req: req)
    }

    private func setRegistrationOpen(_ open: Bool, req: Request) async throws -> PeopleEvent {
        let id = try req.parameters.require("id", as: UUID.self)
        return try await withRegistrationLock(eventID: id, req: req) {
            guard let event = try await PeopleEvent.find(id, on: req.db) else { throw Abort(.notFound) }
            event.isRegistrationOpen = open
            try await event.update(on: req.db)
            return event
        }
    }

    // MARK: - Helpers

    func validateRegistrationIsPossible(event: PeopleEvent) throws {
        if event.isRegistrationOpen == false {
            throw Abort(.badRequest, reason: "Registration is closed for this event.")
        }

        if let registrationDeadline = event.registrationDeadline,
           Date() > registrationDeadline {
            throw Abort(.badRequest, reason: "Registration deadline has passed.")
        }
    }

    func currentReservedPeople(
        for eventID: PeopleEvent.IDValue,
        req: Request
    ) -> EventLoopFuture<Int> {
        let tickets = req.eventLoop.makeFutureWithTask { try await Tickets.reserved(eventID, req.db) }
        return PeopleEventGuest.query(on: req.db)
            .filter(\.$event.$id == eventID)
            .all().and(tickets)
            .map { guests, held in
                held + guests
                    .filter { $0.status != "cancelled" }
                    .reduce(0) { result, guest in
                        result + (guest.numberOfPeople ?? 1)
                    }
            }
    }
}

// MARK: - Summary DTO

struct PeopleEventSummaryDTO: Content {
    let cardMode: String
    let maxCents: Int?
    var event: PeopleEventResponseDTO
    var guests: [PeopleEventGuestResponseDTO]
    var tickets: [Tickets.Entry]
}
