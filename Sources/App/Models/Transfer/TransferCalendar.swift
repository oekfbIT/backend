import Fluent
import Vapor

enum TransferCalendar {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
        return calendar
    }()

    // ÖKFB seasons share an annual transfer period starting with the summer window, including
    // teams that have not yet been assigned a competition season.
    static func season(containing date: Date) -> DateInterval {
        let components = calendar.dateComponents([.year, .month], from: date)
        let startYear = components.year! - (components.month! < 6 ? 1 : 0)
        let start = calendar.date(from: DateComponents(year: startYear, month: 6, day: 1))!
        let end = calendar.date(byAdding: .year, value: 1, to: start)!
        return DateInterval(start: start, end: end)
    }
}

// Transfer history determines eligibility. This unique key serializes new
// confirmations, even when two transactions read the same transfer history.
final class TransferSeasonClaim: Model {
    static let schema = "transfer_year_claims" // Keep the existing collection for migration compatibility.

    @ID(custom: .id, generatedBy: .user) var id: String?
    @Field(key: "transferID") var transferID: UUID

    init() {}

    init(playerID: UUID, date: Date, transferID: UUID) {
        id = Self.key(playerID: playerID, date: date)
        self.transferID = transferID
    }

    static func key(playerID: UUID, date: Date) -> String {
        "season:\(TransferCalendar.calendar.component(.year, from: TransferCalendar.season(containing: date).start)):\(playerID)"
    }
}

struct TransferCalendarMigration: AsyncMigration {
    func prepare(on db: Database) async throws {
        try await db.schema(TransferSeasonClaim.schema)
            .field(.id, .string, .identifier(auto: false))
            .field("transferID", .uuid, .required)
            .create()
        try await db.schema(Transfer.schema)
            .field("completedAt", .datetime)
            .field("revokedAt", .datetime)
            .update()
        try await db.schema(TransferSettings.schema).field("transferWindowOpenedAt", .datetime).update()

        let wasOpen = try await SeasonTransfers.activeSeasons(on: db)
            .filter(\.$transferOpen == true).first() != nil
        // Preserve the effective legacy window on the one-time migration.
        // If a global window was already initialized, keep its existing state.
        if try await TransferSettings.query(on: db).first()?.transferWindowOpenedAt == nil {
            try await SeasonTransfers.setOpen(wasOpen, on: db)
        }

        // Legacy records contain request dates only. Keep the original data
        // intact and report approximate or missing dates for admin review.
        let history = try await Transfer.query(on: db).filter(\.$status == .angenommen).all()
        var counts = [String: Int]()
        var missing = [UUID]()
        var estimated = 0
        for transfer in history {
            guard let date = transfer.completedAt ?? transfer.created else {
                if let id = transfer.id { missing.append(id) }
                continue
            }
            if transfer.completedAt == nil { estimated += 1 }
            counts[TransferSeasonClaim.key(playerID: transfer.player, date: date), default: 0] += 1
        }
        let duplicates = counts.values.filter { $0 > 1 }.count
        db.logger.info("Transfer history audit: \(history.count) completed, \(estimated) dated by request, \(duplicates) player-seasons with multiple transfers")
        if !missing.isEmpty {
            db.logger.warning("Accepted transfers without dates: \(missing)")
        }
    }

    func revert(on db: Database) async throws {
        try await db.schema(TransferSeasonClaim.schema).delete()
    }
}
