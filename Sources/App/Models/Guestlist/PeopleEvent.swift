//
//  PeopleEvent.swift
//
//
//  Created by Alon Yakoby
//

import Foundation
import Fluent
import Vapor

struct EventPrize: Content {
    let placement: String
    let text: String?
    let image: String?

    func validate() throws {
        let label = placement.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let photo = image ?? ""
        guard !label.isEmpty, !description.isEmpty || !photo.isEmpty else {
            throw Abort(.badRequest, reason: "Platzierung und Preistext oder Bild erforderlich.")
        }
        if !photo.isEmpty {
            guard let url = URL(string: photo), url.scheme == "https", url.host != nil else {
                throw Abort(.badRequest, reason: "Ungültige Bild-URL.")
            }
        }
    }
}

// MARK: - PeopleEvent Model

final class PeopleEvent: Model, Content, Codable {
    static let schema = "people_events"

    @ID(custom: FieldKeys.id) var id: UUID?

    @OptionalField(key: "event_type") var eventType: String?
    @OptionalField(key: "app_visible") var appVisible: Bool?
    @OptionalField(key: "visible_from") var visibleFrom: Date?
    @OptionalField(key: "visible_until") var visibleUntil: Date?
    @OptionalField(key: "ticket_types") var ticketTypes: [TicketType]?
    var offers: [TicketType] { ticketTypes.flatMap { $0.isEmpty ? nil : $0 } ?? [.standard] }
    @OptionalField(key: "prizes") var prizes: [EventPrize]?
    @OptionalField(key: FieldKeys.title) var title: String?
    @OptionalField(key: FieldKeys.subtitle) var subtitle: String?
    @OptionalField(key: FieldKeys.text) var text: String?
    @OptionalField(key: FieldKeys.image) var image: String?
    @OptionalField(key: FieldKeys.location) var location: String?

    @OptionalField(key: FieldKeys.startDate) var startDate: Date?
    @OptionalField(key: FieldKeys.endDate) var endDate: Date?

    @OptionalField(key: FieldKeys.maxCapacity) var maxCapacity: Int?
    @OptionalField(key: FieldKeys.isRegistrationOpen) var isRegistrationOpen: Bool?
    @OptionalField(key: FieldKeys.registrationDeadline) var registrationDeadline: Date?
    @OptionalField(key: "public_registration_enabled") var publicRegistrationEnabled: Bool?

    @OptionalField(key: FieldKeys.tag) var tag: String?

    @Timestamp(key: FieldKeys.created, on: .create) var created: Date?

    @Children(for: \.$event) var guests: [PeopleEventGuest]

    struct FieldKeys {
        static var id: FieldKey { "id" }
        static var title: FieldKey { "title" }
        static var subtitle: FieldKey { "subtitle" }
        static var text: FieldKey { "text" }
        static var image: FieldKey { "image" }
        static var location: FieldKey { "location" }
        static var startDate: FieldKey { "start_date" }
        static var endDate: FieldKey { "end_date" }
        static var maxCapacity: FieldKey { "max_capacity" }
        static var isRegistrationOpen: FieldKey { "is_registration_open" }
        static var registrationDeadline: FieldKey { "registration_deadline" }
        static var tag: FieldKey { "tag" }
        static var created: FieldKey { "created" }
    }

    func validateSettings() throws {
        if let startDate, let endDate, endDate <= startDate {
            throw Abort(.badRequest, reason: "Das Ende muss nach dem Beginn liegen.")
        }
        if let visibleFrom, let visibleUntil, visibleUntil <= visibleFrom {
            throw Abort(.badRequest, reason: "Ungültiger Sichtbarkeitszeitraum.")
        }
        if let maxCapacity, maxCapacity < 1 { throw Abort(.badRequest) }
        if let eventType, !(1...80).contains(eventType.trimmingCharacters(in: .whitespacesAndNewlines).count) {
            throw Abort(.badRequest)
        }
    }

    init() {}

    init(
        id: UUID? = nil,
        eventType: String? = nil,
        appVisible: Bool? = nil,
        visibleFrom: Date? = nil,
        visibleUntil: Date? = nil,
        ticketTypes: [TicketType]? = nil,
        prizes: [EventPrize]? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        text: String? = nil,
        image: String? = nil,
        location: String? = nil,
        startDate: Date? = nil,
        endDate: Date? = nil,
        maxCapacity: Int? = nil,
        isRegistrationOpen: Bool? = true,
        registrationDeadline: Date? = nil,
        tag: String? = nil,
        publicRegistrationEnabled: Bool? = nil
    ) {
        self.id = id
        self.eventType = eventType
        self.appVisible = appVisible
        self.visibleFrom = visibleFrom
        self.visibleUntil = visibleUntil
        self.ticketTypes = ticketTypes
        self.prizes = prizes
        self.title = title
        self.subtitle = subtitle
        self.text = text
        self.image = image
        self.location = location
        self.startDate = startDate
        self.endDate = endDate
        self.maxCapacity = maxCapacity
        self.isRegistrationOpen = isRegistrationOpen
        self.registrationDeadline = registrationDeadline
        self.tag = tag
        self.publicRegistrationEnabled = publicRegistrationEnabled
        self.created = Date.viennaNow
    }
}

// MARK: - PeopleEvent Mergeable

extension PeopleEvent: Mergeable {
    func merge(from other: PeopleEvent) -> PeopleEvent {
        var merged = self
        merged.eventType = other.eventType ?? self.eventType
        merged.appVisible = other.appVisible ?? self.appVisible
        merged.visibleFrom = other.visibleFrom ?? self.visibleFrom
        merged.visibleUntil = other.visibleUntil ?? self.visibleUntil
        merged.ticketTypes = other.ticketTypes ?? self.ticketTypes
        merged.prizes = other.prizes ?? self.prizes
        merged.title = other.title ?? self.title
        merged.subtitle = other.subtitle ?? self.subtitle
        merged.text = other.text ?? self.text
        merged.image = other.image ?? self.image
        merged.location = other.location ?? self.location
        merged.startDate = other.startDate ?? self.startDate
        merged.endDate = other.endDate ?? self.endDate
        merged.maxCapacity = other.maxCapacity ?? self.maxCapacity
        merged.isRegistrationOpen = other.isRegistrationOpen ?? self.isRegistrationOpen
        merged.registrationDeadline = other.registrationDeadline ?? self.registrationDeadline
        merged.tag = other.tag ?? self.tag
        merged.publicRegistrationEnabled = other.publicRegistrationEnabled ?? self.publicRegistrationEnabled
        merged.created = other.created ?? self.created
        return merged
    }
}

