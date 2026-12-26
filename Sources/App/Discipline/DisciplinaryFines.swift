import Fluent
import MongoKitten
import Vapor

struct DisciplinaryFineBooking: Codable {
    let id: UUID
    let deltaCents: Int
    let date: Date
}

extension DisciplinarySubject {
    mutating func assessFine(_ finalVerdict: DisciplinaryVerdict, at date: Date) {
        let cents = finalVerdict.amountCents ?? 0
        // Historical fines have no booking marker. Avoid charging or refunding
        // amounts that might already have been handled manually.
        if assessedFineCents == nil, (final?.verdict.amountCents ?? 0) > 0 { return }
        let delta = cents - (assessedFineCents ?? 0)
        assessedFineCents = cents
        guard delta != 0 else { return }
        fineBookings = (fineBookings ?? []) + [.init(id: UUID(), deltaCents: delta, date: date)]
    }
}

extension DisciplineService {
    func closeDepartureCases(playerID: UUID, teamID: UUID, actor: UUID) async throws {
        let subjectFilter: Document = ["playerId": playerID.uuidString, "teamId": teamID.uuidString,
            "final": Null()]
        struct Case: Decodable {
            let id: UUID
            enum CodingKeys: String, CodingKey { case id = "_id" }
        }
        let cases = try await collection(Strafsenat.schema)
            .find(["review.subjects": ["$elemMatch": subjectFilter] as Document], as: Case.self).allResults().get()
        for item in cases {
            try await change(item.id) { review in
                for index in review.subjects.indices {
                    let subject = review.subjects[index]
                    guard subject.playerId == playerID, subject.teamId == teamID, subject.final == nil else { continue }
                    review.subjects[index].closeOnDeparture(at: Date(), actor: actor)
                    if subject.provisional?.verdict.kind == .suspension { review.suspensionPending = true }
                }
            }
            try await syncSuspensions(item.id)
            try await syncFines(item.id)
        }
    }

    func syncFines(_ caseID: UUID) async throws {
        guard let review = try await review(caseID) else { return }
        var completed = Set<UUID>()
        for subject in review.subjects {
            for entry in subject.fineBookings ?? [] {
                if subject.personalFine == true {
                    try await PlayerDebtWallet(db: db).book(playerID: subject.playerId,
                        key: "fine-\(entry.id.uuidString)", delta: -entry.deltaCents)
                } else {
                    try await bookFine(entry, for: subject.teamId)
                }
                completed.insert(entry.id)
            }
        }
        guard !completed.isEmpty else { return }
        try await change(caseID) { review in
            for index in review.subjects.indices {
                guard let pending = review.subjects[index].fineBookings else { continue }
                let remaining = pending.filter { !completed.contains($0.id) }
                review.subjects[index].fineBookings = remaining.isEmpty ? nil : remaining
            }
        }
    }

    private func bookFine(_ entry: DisciplinaryFineBooking, for teamID: UUID) async throws {
        guard let team = try await Team.find(teamID, on: db) else {
            throw Abort(.notFound, reason: "Das Teamkonto für die Geldstrafe wurde nicht gefunden.")
        }
        let delta = -Double(entry.deltaCents) / 100
        let invoiceID = entry.id
        let reference = invoiceID.uuidString.lowercased()
        let receipt = try await TeamBookingStore(database: db).apply(teamID: teamID, key: "discipline-\(reference)") { team in
            let before = try TeamBookingStore.balance(team)
            return ["balance": before + delta, "_before": before]
        }
        if try await Rechnung.find(invoiceID, on: db) == nil {
            struct Booking: Decodable { let _before: Double }
            let before = try BSONDecoder().decode(Booking.self, from: receipt)._before
            let invoice = Rechnung(id: invoiceID, team: teamID, teamName: team.teamName,
                status: .bezahlt, number: "STR-\(reference)", summ: delta, topay: 0,
                previousBalance: before, kennzeichen: delta < 0 ? "Strafsenat – Geldstrafe" : "Strafsenat – Korrekturgutschrift",
                created: entry.date)
            invoice.paymentSource = "disciplinaryFine"
            invoice.dueDate = nil
            invoice.allowsStripeCreation = true
            do { try await invoice.create(on: db) }
            catch { if try await Rechnung.find(invoiceID, on: db) == nil { throw error } }
        }
        guard let invoice = try await Rechnung.find(invoiceID, on: db),
              invoice.$team.id == teamID, invoice.paymentSource == "disciplinaryFine", invoice.summ == delta else {
            throw Abort(.conflict, reason: "Der Beleg stimmt nicht mit der Strafbuchung überein.")
        }
    }

    func recoverFines(logger: Logger) async throws {
        struct Pending: Decodable {
            let id: UUID
            enum CodingKeys: String, CodingKey { case id = "_id" }
        }
        let pending = try await collection(Strafsenat.schema)
            .find(["review.subjects.fineBookings.0": ["$exists": true] as Document], as: Pending.self).allResults().get()
        for item in pending {
            do { try await syncFines(item.id) }
            catch {
                logger.error("Could not book disciplinary fine", metadata: [
                    "caseID": .string(item.id.uuidString), "error": .string(String(describing: error))
                ])
            }
        }
    }
}
