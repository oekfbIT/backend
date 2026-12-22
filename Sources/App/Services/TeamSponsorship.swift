import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor

struct TeamSponsorTariff: Content, Equatable {
    var priceMinor: Int = 10000
    var maximumSlots: Int = 6
    var enabled: Bool = true
    var version: Int = 1

    func validate() throws {
        guard (0...100_000_000).contains(priceMinor), (0...30).contains(maximumSlots) else {
            throw Abort(.badRequest, reason: "Ungültiger Sponsoringtarif.")
        }
    }
}

struct TeamSponsorCreative: Content, Equatable {
    let name: String
    let link: String
    let logo: String
    let type: SponsorType

    func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 120,
              [link, logo].allSatisfy({ value in
                  guard value.count <= 2048, let url = URLComponents(string: value),
                        url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
                        url.user == nil, url.password == nil else { return false }
                  return true
              }) else { throw Abort(.badRequest, reason: "Name und gültige HTTPS-Links sind erforderlich.") }
    }
}

struct TeamSponsorSlot: Content {
    let id: UUID
    let complimentary: Bool
    let invoiceID: UUID?
    let grantedBy: UUID?
    var creative: TeamSponsorCreative?
}

struct TeamSponsorReceipt: Content {
    let id: UUID
    let count: Int
    let unitPriceMinor: Int
    let tariffVersion: Int
    let previousBalance: Double
    let createdAt: Date
    var purchaserUserID: UUID? = nil
    var slotIDs: [UUID]? = nil
}

struct TeamSponsorSeason: Content {
    let seasonID: UUID
    var slots: [TeamSponsorSlot] = []
    var receipts: [TeamSponsorReceipt] = []
}

struct TeamSponsorView: Content {
    let tariff: TeamSponsorTariff
    let seasonID: UUID?
    let seasonName: String?
    let startsAt: Date?
    let endsAt: Date?
    let active: Bool
    let balance: Double
    let slots: [TeamSponsorSlot]
    let receipts: [TeamSponsorReceipt]
    let previous: [TeamSponsorSeason]
}

struct TeamSponsorPurchase: Content {
    let idempotencyKey: UUID
    let seasonID: UUID
    let count: Int
    let tariffVersion: Int
}

struct TeamSponsorEdit: Content {
    let seasonID: UUID
    let creative: TeamSponsorCreative?
}

struct TeamSponsorship {
    let db: Database
    private let field = "teamSponsorSeasons"

    private func collection(_ name: String) throws -> MongoCollection {
        guard let mongo = db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }
        return mongo.raw[name]
    }

    func tariff() async throws -> TeamSponsorTariff {
        try await collection("team_sponsor_settings").findOne(["_id": "global"], as: TeamSponsorTariff.self).get() ?? .init()
    }

    func updateTariff(_ input: TeamSponsorTariff) async throws -> TeamSponsorTariff {
        try input.validate()
        let settings = try collection("team_sponsor_settings")
        var defaults = try BSONEncoder().encode(TeamSponsorTariff())
        defaults["_id"] = "global"
        _ = try await settings.upsert(["$setOnInsert": defaults], where: ["_id": "global"]).get()
        var updated = input
        updated.version += 1
        guard try await settings.findOneAndUpdate(where: ["_id": "global", "version": input.version],
            to: ["$set": try BSONEncoder().encode(updated)]).stripeExecute().get() != nil else {
            throw Abort(.conflict, reason: "Tarif wurde zwischenzeitlich geändert.")
        }
        return updated
    }

    private func currentSeason(_ team: Team) async throws -> Season? {
        try await SeasonTransfers.primarySeason(for: team, on: db)
    }

    /// The first scheduled match identifies the federation season. The last currently
    /// scheduled fixture can be in December or move later as rounds are added; it is
    /// not the end of the seasonal sponsorship entitlement.
    static func sponsorshipWindow(for season: Season?) -> DateInterval? {
        guard let firstMatch = season?.startDate else { return nil }
        return DateInterval(start: TransferCalendar.calendar.startOfDay(for: firstMatch),
                            end: TransferCalendar.season(containing: firstMatch).end)
    }

    private func active(_ season: Season?, now: Date = Date()) -> Bool {
        guard let window = Self.sponsorshipWindow(for: season) else { return false }
        return now >= window.start && now < window.end
    }

    struct StoredSeasons: Codable { let teamSponsorSeasons: [TeamSponsorSeason]? }

    private func seasons(_ document: Document) throws -> [TeamSponsorSeason] {
        try BSONDecoder().decode(StoredSeasons.self, from: document).teamSponsorSeasons ?? []
    }

    private func encodeSeasons(_ history: [TeamSponsorSeason]) throws -> Primitive {
        guard let value = try BSONEncoder().encode(StoredSeasons(teamSponsorSeasons: history))[field] else { throw Abort(.internalServerError) }
        return value
    }

    func repairInvoices(_ team: Team) async throws {
        for season in try seasons(await teamDocument(team)) {
            for receipt in season.receipts { try await ensureInvoice(team, receipt) }
        }
    }

    private func teamDocument(_ team: Team) async throws -> Document {
        guard let document = try await collection(Team.schema).findOne(["_id": try BSONEncoder().encodePrimitive(team.requireID())!]).get() else { throw Abort(.notFound) }
        return document
    }

    func view(_ team: Team) async throws -> TeamSponsorView {
        let document = try await teamDocument(team)
        let history = try seasons(document)
        for season in history { for receipt in season.receipts { try await ensureInvoice(team, receipt) } }
        let season = try await currentSeason(team)
        let window = Self.sponsorshipWindow(for: season)
        // The API shows the last inclusive calendar day to match the purchase terms.
        let endDay = window.flatMap { TransferCalendar.calendar.date(byAdding: .day, value: -1, to: $0.end) }
        return .init(tariff: try await tariff(), seasonID: season?.id, seasonName: season?.name,
                     startsAt: window?.start, endsAt: endDay, active: active(season),
                     balance: try TeamBookingStore.balance(document), slots: history.first { $0.seasonID == season?.id }?.slots ?? [],
                     receipts: history.first { $0.seasonID == season?.id }?.receipts ?? [],
                     previous: history.filter { $0.seasonID != season?.id })
    }

    func publicSlots(_ team: Team) async throws -> [TeamSponsorCreative] {
        let season = try await currentSeason(team)
        guard active(season), let id = season?.id else { return [] }
        return try seasons(await teamDocument(team)).first { $0.seasonID == id }?.slots.compactMap(\.creative) ?? []
    }

    func purchase(_ team: Team, input: TeamSponsorPurchase, purchaserUserID: UUID? = nil, complimentaryBy admin: UUID? = nil) async throws -> TeamSponsorView {
        guard (1...30).contains(input.count) else { throw Abort(.badRequest) }
        let tariff = try await tariff()
        let season = try await currentSeason(team)
        let teamID = try team.requireID()
        let invoiceID = TeamBookingStore.identifier(input.idempotencyKey, namespace: "sponsor-\(teamID)")
        let result = try await TeamBookingStore(database: db).apply(teamID: teamID, key: "sponsor-\(input.idempotencyKey.uuidString.lowercased())") { stored in
            guard season?.id == input.seasonID, active(season), admin != nil || tariff.enabled else { throw Abort(.conflict, reason: "Sponsoring ist für diese Saison nicht verfügbar.") }
            guard admin != nil || tariff.version == input.tariffVersion else { throw Abort(.conflict, reason: "Bitte den aktuellen Tarif bestätigen.") }
            var history = try seasons(stored)
            if !history.contains(where: { $0.seasonID == input.seasonID }) { history.append(.init(seasonID: input.seasonID)) }
            let index = history.firstIndex { $0.seasonID == input.seasonID }!
            guard history[index].slots.count + input.count <= tariff.maximumSlots else { throw Abort(.conflict, reason: "Maximale Anzahl an Sponsorenplätzen erreicht.") }
            let balance = try TeamBookingStore.balance(stored)
            let total = admin == nil ? Double(tariff.priceMinor * input.count) / 100 : 0
            guard admin != nil || balance >= total else { throw Abort(.paymentRequired, reason: "Nicht genügend Guthaben.") }
            let slotIDs = (0..<input.count).map { _ in UUID() }
            for id in slotIDs {
                history[index].slots.append(.init(id: id, complimentary: admin != nil, invoiceID: admin == nil ? invoiceID : nil, grantedBy: admin, creative: nil))
            }
            if admin == nil {
                history[index].receipts.append(.init(id: invoiceID, count: input.count, unitPriceMinor: tariff.priceMinor,
                    tariffVersion: tariff.version, previousBalance: balance, createdAt: Date(),
                    purchaserUserID: purchaserUserID, slotIDs: slotIDs))
            }
            var changes: Document = [field: try encodeSeasons(history), "_season": input.seasonID.uuidString, "_count": input.count, "_complimentary": admin != nil]
            if admin == nil { changes["balance"] = balance - total }
            return changes
        }
        struct Booking: Decodable { let _season: String; let _count: Int; let _complimentary: Bool }
        let booking = try BSONDecoder().decode(Booking.self, from: result)
        guard booking._season == input.seasonID.uuidString, booking._count == input.count, booking._complimentary == (admin != nil) else { throw Abort(.conflict, reason: "Buchungsschlüssel wurde bereits verwendet.") }
        return try await view(team)
    }

    func edit(_ team: Team, slotID: UUID, input: TeamSponsorEdit) async throws -> TeamSponsorView {
        try input.creative?.validate()
        let season = try await currentSeason(team)
        guard season?.id == input.seasonID, active(season) else { throw Abort(.conflict, reason: "Saison ist nicht aktiv.") }
        let teams = try collection(Team.schema)
        let id = try BSONEncoder().encodePrimitive(team.requireID())!
        for _ in 0..<20 {
            let stored = try await teamDocument(team)
            var history = try seasons(stored)
            guard let s = history.firstIndex(where: { $0.seasonID == input.seasonID }),
                  let i = history[s].slots.firstIndex(where: { $0.id == slotID }) else { throw Abort(.notFound) }
            history[s].slots[i].creative = input.creative
            if try await teams.findOneAndUpdate(where: ["_id": id, field: stored[field] ?? Null()],
                to: ["$set": [field: try encodeSeasons(history)] as Document]).stripeExecute().get() != nil { return try await view(team) }
        }
        throw Abort(.conflict, reason: "Bitte erneut versuchen.")
    }

    private func ensureInvoice(_ team: Team, _ receipt: TeamSponsorReceipt) async throws {
        if let existing = try await Rechnung.find(receipt.id, on: db) {
            guard existing.$team.id == team.id, existing.kennzeichen == "Sponsoring" else { throw Abort(.conflict) }
            return
        }
        let invoice = Rechnung(id: receipt.id, team: team.id, teamName: team.teamName, status: .bezahlt,
            number: "SPO-\(receipt.id.uuidString)", summ: -Double(receipt.count * receipt.unitPriceMinor) / 100,
            topay: 0, previousBalance: receipt.previousBalance, kennzeichen: "Sponsoring", created: receipt.createdAt)
        invoice.paymentSource = "teamSponsor"
        invoice.allowsStripeCreation = true
        do { try await invoice.create(on: db) }
        catch { guard let existing = try await Rechnung.find(receipt.id, on: db), existing.$team.id == team.id, existing.kennzeichen == "Sponsoring" else { throw error } }
    }
}
