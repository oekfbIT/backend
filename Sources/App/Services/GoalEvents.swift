import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor

/// Shared by referee, admin and legacy goal routes.
enum GoalEvents {
    struct RequestBody: Content {
        let playerId: UUID
        let scoreTeam: String
        let minute: Int
        let name: String?
        let image: String?
        let number: String?
        let ownGoal: Bool?
        let assistPlayerId: UUID?
        let requestId: UUID?
    }

    struct AssistBody: Content {
        let playerId: UUID?
    }

    static func record(req: Request, matchID: UUID, notify: Bool = false) async throws -> HTTPStatus {
        let body = try req.content.decode(RequestBody.self)
        guard let side = MatchAssignment(rawValue: body.scoreTeam.lowercased()) else {
            throw Abort(.badRequest, reason: "Ungültige Mannschaft.")
        }
        let goalID = body.requestId ?? UUID()
        let (match, scoreChanged) = try await withGoalWrites(on: req.db) { db in
            guard let match = try await Match.find(matchID, on: db) else { throw Abort(.notFound) }
            let existing = try await MatchEvent.find(goalID, on: db)
            if let existing {
                guard existing.$match.id == matchID, existing.type == .goal, existing.$player.id == body.playerId,
                      existing.minute == body.minute, existing.assign == side,
                      (existing.ownGoal == true) == (body.ownGoal == true) else {
                    throw Abort(.conflict, reason: "Diese Toreingabe wurde bereits verwendet.")
                }
            } else {
                if try await scoreReceipt(for: goalID, matchID: matchID, on: db) != nil {
                    throw Abort(.conflict, reason: "Dieses Tor wurde bereits gelöscht oder zurückgesetzt.")
                }
                let goal = MatchEvent(id: goalID, matchId: matchID, type: .goal, playerId: body.playerId,
                                      minute: body.minute, name: body.name, image: body.image,
                                      number: body.number, assign: side, ownGoal: body.ownGoal)
                goal.recordedHalf = match.status == .second ? 2 : (match.status == .first ? 1 : nil)
                if let playerID = body.assistPlayerId {
                    let assist = try makeAssist(playerID: playerID, goal: goal, match: match, liveEntry: true)
                    try await insertOnce(assist, on: db)
                }
                try await insertOnce(goal, on: db)
            }
            let changed = try await applyScore(to: match, goalID: goalID, side: side, deleting: false, on: db)
            return (match, changed)
        }

        await invalidate(match, req: req)
        if notify && scoreChanged {
            MatchPushNotifier.fire(.goal, match: match, req: req, extra: [
                "minute": String(body.minute), "playerName": body.name ?? "",
                "playerNumber": body.number ?? "", "playerId": body.playerId.uuidString,
                "teamSide": side.rawValue, "eventId": goalID.uuidString,
                "assistPlayerId": body.assistPlayerId?.uuidString ?? ""
            ])
        }
        return .created
    }

    static func setAssist(req: Request, matchID: UUID, goalID: UUID) async throws -> HTTPStatus {
        let body = try req.content.decode(AssistBody.self)
        let match = try await withGoalWrites(on: req.db) { db in
            guard let goal = try await MatchEvent.find(goalID, on: db), goal.$match.id == matchID,
                  goal.type == .goal, let match = try await Match.find(matchID, on: db) else {
                throw Abort(.notFound)
            }
            let events = assists(for: goalID, matchID: matchID, on: db)
            if let playerID = body.playerId {
                let replacement = try makeAssist(playerID: playerID, goal: goal, match: match)
                if let assist = try await events.first() {
                    assist.$player.id = replacement.$player.id
                    assist.name = replacement.name
                    assist.number = replacement.number
                    assist.image = replacement.image
                    try await assist.update(on: db)
                } else {
                    try await replacement.create(on: db)
                }
                // Standalone Mongo can interleave these writes with goal deletion.
                if try await scoreReceipt(for: goalID, matchID: matchID, on: db) == "deleted" {
                    try await assists(for: goalID, matchID: matchID, on: db).delete()
                    throw Abort(.notFound)
                }
            } else {
                try await events.delete()
            }
            return match
        }
        await invalidate(match, req: req)
        return .noContent
    }

    static func deleteGoal(req: Request, matchID: UUID, goalID: UUID) async throws -> HTTPStatus {
        let match = try await withGoalWrites(on: req.db) { db in
            guard let match = try await Match.find(matchID, on: db) else { throw Abort(.notFound) }
            guard let goal = try await MatchEvent.find(goalID, on: db) else {
                if try await scoreReceipt(for: goalID, matchID: matchID, on: db) == "deleted" { return match }
                throw Abort(.notFound)
            }
            guard goal.$match.id == matchID, goal.type == .goal else { throw Abort(.notFound) }
            guard let side = TeamStatisticsService.scoringAssignment(for: goal, in: match) else {
                throw Abort(.badRequest, reason: "Die Mannschaft für dieses Tor konnte nicht bestimmt werden.")
            }
            _ = try await applyScore(to: match, goalID: goalID, side: side, deleting: true, on: db)
            try await assists(for: goalID, matchID: matchID, on: db).delete()
            try await goal.delete(on: db)
            return match
        }
        await invalidate(match, req: req)
        return .ok
    }

    static func assists(for goalID: UUID, matchID: UUID, on db: Database) -> QueryBuilder<MatchEvent> {
        MatchEvent.query(on: db)
            .filter(\.$match.$id == matchID).filter(\.$type == .assist).filter(\.$goalEventId == goalID)
    }

    static func makeAssist(playerID: UUID, goal: MatchEvent, match: Match, liveEntry: Bool = false) throws -> MatchEvent {
        guard goal.ownGoal != true, let side = TeamStatisticsService.scoringAssignment(for: goal, in: match),
              let goalID = goal.id, playerID != goal.$player.id else {
            throw Abort(.badRequest, reason: "Für dieses Tor kann keine Vorlage eingetragen werden.")
        }
        let players = (side == .home ? match.homeBlanket : match.awayBlanket)?.players ?? []
        guard let player = players.first(where: { $0.id == playerID }),
              !liveEntry || (players.contains { $0.id == goal.$player.id }
               && (player.redCard ?? 0) == 0 && (player.redYellowCard ?? 0) == 0) else {
            throw Abort(.badRequest, reason: "Die Vorlage muss von einem berechtigten Mitspieler stammen.")
        }
        let id = TeamBookingStore.identifier(goalID, namespace: "goal-assist")
        return MatchEvent(id: id, matchId: goal.$match.id, type: .assist, playerId: player.id,
                          minute: goal.minute, name: player.name, image: player.image,
                          number: String(player.number), assign: side, goalEventId: goalID)
    }

    private static func insertOnce(_ event: MatchEvent, on db: Database) async throws {
        do { try await event.create(on: db) }
        catch {
            guard let existing = try await MatchEvent.find(event.requireID(), on: db),
                  existing.type == event.type, existing.$match.id == event.$match.id,
                  existing.$player.id == event.$player.id, existing.goalEventId == event.goalEventId,
                  existing.minute == event.minute, existing.assign == event.assign,
                  (existing.ownGoal == true) == (event.ownGoal == true) else { throw error }
        }
    }

    static func withGoalWrites<T>(on db: Database, _ write: @escaping @Sendable (Database) async throws -> T) async throws -> T {
        if let mongo = db as? MongoDatabaseRepresentable {
            let connection = try await mongo.raw.pool.next(for: .init(writable: true)).get()
            let hello = connection.serverHandshake
            // Standalone MongoDB uses ordered writes and a durable score receipt.
            if hello?.setName == nil && hello?.msg != "isdbgrid" { return try await write(db) }
        }
        return try await db.transaction(write)
    }

    private static func scoreReceipt(for goalID: UUID, matchID: UUID, on db: Database) async throws -> String? {
        guard let mongo = db as? MongoDatabaseRepresentable else { return nil }
        let id = try BSONEncoder().encodePrimitive(matchID)!
        let stored = try await mongo.raw[Match.schema].findOne(["_id": id]).get()
        return (stored?["goalScoreReceipts"] as? Document)?[goalID.uuidString] as? String
    }

    /// The score and receipt share a MongoDB write so replaying a request cannot
    /// apply the same goal or removal twice, including on standalone Mongo.
    private static func applyScore(to match: Match, goalID: UUID, side: MatchAssignment, deleting: Bool, on db: Database) async throws -> Bool {
        let matchID = try match.requireID()
        let value = side == .home ? match.score.home : match.score.away
        guard let mongo = db as? MongoDatabaseRepresentable else {
            if side == .home { match.score.home = max(0, value + (deleting ? -1 : 1)) }
            else { match.score.away = max(0, value + (deleting ? -1 : 1)) }
            try await match.save(on: db)
            return true
        }

        let id = try BSONEncoder().encodePrimitive(matchID)!
        let matches = mongo.raw[Match.schema]
        let receiptPath = "goalScoreReceipts.\(goalID.uuidString)"
        let scorePath = "score.\(side.rawValue)"
        for _ in 0..<12 {
            guard let stored = try await matches.findOne(["_id": id]).get(),
                  let score = stored["score"] as? Document,
                  let prior = score[side.rawValue] else { throw Abort(.notFound) }
            let receipt = (stored["goalScoreReceipts"] as? Document)?[goalID.uuidString] as? String
            if receipt == "deleted" {
                if deleting { return false }
                throw Abort(.conflict, reason: "Dieses Tor wurde bereits gelöscht.")
            }
            if receipt == "recorded", !deleting { return false }
            let current = try BSONDecoder().decode(Score.self, from: score)
            let goals = side == .home ? current.home : current.away
            let updated = max(0, goals + (deleting ? -1 : 1))
            let filter: Document = ["_id": id, scorePath: prior, receiptPath: receipt.map { $0 as Primitive } ?? Null()]
            let update: Document = ["$set": [scorePath: updated, receiptPath: deleting ? "deleted" : "recorded"] as Document]
            let reply = try await matches.updateOne(where: filter, to: update).get()
            guard reply.ok == 1, reply.writeConcernError == nil, (reply.writeErrors ?? []).isEmpty else { throw reply }
            if reply.updatableCount == 1 {
                if side == .home { match.score.home = updated }
                else { match.score.away = updated }
                return true
            }
        }
        throw Abort(.conflict, reason: "Der Spielstand wurde gleichzeitig geändert. Bitte erneut versuchen.")
    }

    static func invalidate(_ match: Match, req: Request) async {
        if let id = match.id { await LiveTicker.enqueue(id, on: req.db) }
        do { try await StatsCacheManager.invalidateStats(for: match, on: req.db).get() }
        catch { req.logger.warning("Could not invalidate match stats after event change: \(error)") }
    }
}
