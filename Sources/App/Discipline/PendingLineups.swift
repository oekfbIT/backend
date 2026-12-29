import Fluent
import MongoKitten
import Vapor

struct PendingLineups {
    let db: Database

    // A player ID identifies one club membership. A fixture-specific ban must
    // leave the same player's other fixtures untouched.
    func remove(_ playerID: UUID, fixtures: [UUID]? = nil) async throws {
        if fixtures?.isEmpty == true { return }
        let matches = try DisciplineService(db: db).collection(Match.schema)
        for side in ["homeBlanket", "awayBlanket"] {
            let path = "\(side).players"
            var filter: Document = ["status": GameStatus.pending.rawValue, "\(path).id": playerID.uuidString]
            if let fixtures { filter["_id"] = ["$in": fixtures.map(\.uuidString)] as Document }
            let pull: Document = [path: ["id": playerID.uuidString] as Document]
            try MongoCommentaryStore.check(try await matches.updateMany(where: filter, to: ["$pull": pull]).get())
        }
    }
}

struct PlayerLineupMiddleware: AsyncModelMiddleware {
    func update(model: Player, on db: Database, next: AnyAsyncModelResponder) async throws {
        try await next.update(model, on: db)
        if model.isFrozen || model.bank == true || model.$eligibility.value.map({ $0 != .Spielberechtigt }) == true {
            try await PendingLineups(db: db).remove(model.requireID())
        }
    }
}
