import Vapor
import Fluent

final class MatchEventController: RouteCollection {
    let repository: StandardControllerRepository<MatchEvent>

    init(path: String) {
        self.repository = StandardControllerRepository<MatchEvent>(path: path)
    }

    func setupRoutes(on app: RoutesBuilder) throws {
        let route = app.grouped(PathComponent(stringLiteral: repository.path))

        route.post(use: createEvent)
        route.post("batch", use: createEvents)

        route.get(use: repository.index)
        route.get(":id", use: repository.getbyID)
        route.delete(":id", use: deleteEvent)

        route.patch(":id", use: updateEvent)
        route.patch("batch", use: updateEvents)
        route.get("player", ":playerId", use: getPlayerEventsSummary) // New route for player events
        route.get("detail", "player", ":playerId", use: getPlayerEvents) 

    }

    func boot(routes: RoutesBuilder) throws {
        try setupRoutes(on: routes)
    }

    struct MatchEventSummary: Content {
        let goalCount: Int
        let assistCount: Int
        let redCardCount: Int
        let yellowCardCount: Int
        let yellowRedCardCount: Int
        let totalAppearances: Int
        let totalMatches: Int
    }

    func createEvent(req: Request) throws -> EventLoopFuture<MatchEvent> {
        let event = try req.content.decode(MatchEvent.self)
        try validateGenericWrite(event)
        return event.create(on: req.db).flatMap {
            self.notifyLiveEvents([event], req: req)
            return self.invalidateStats(for: [event], req: req).transform(to: event)
        }
    }

    func createEvents(req: Request) throws -> EventLoopFuture<HTTPStatus> {
        let events = try req.content.decode([MatchEvent].self)
        try events.forEach(validateGenericWrite)
        return events.create(on: req.db)
            .flatMap {
                self.notifyLiveEvents(events, req: req)
                return self.invalidateStats(for: events, req: req)
            }
            .transform(to: .created)
    }

    func updateEvent(req: Request) async throws -> MatchEvent {
        let id = try req.parameters.require("id", as: UUID.self)
        let updated = try req.content.decode(MatchEvent.self)
        let current = try await validateUpdate(updated, id: id, on: req.db)
        let merged = current.merge(from: updated)
        merged.id = id
        try await merged.update(on: req.db)
        try await invalidateStats(for: [merged], req: req).get()
        return merged
    }

    func updateEvents(req: Request) async throws -> [MatchEvent] {
        let updates = try req.content.decode([MatchEvent].self)
        var merged: [MatchEvent] = []
        for updated in updates {
            let id = try updated.requireID()
            let current = try await validateUpdate(updated, id: id, on: req.db)
            merged.append(current.merge(from: updated))
        }
        for event in merged { try await event.update(on: req.db) }
        try await invalidateStats(for: merged, req: req).get()
        return merged
    }

    private func notifyLiveEvents(_ events: [MatchEvent], req: Request) {
        let grouped = Dictionary(grouping: events, by: { $0.$match.id })
        guard !grouped.isEmpty else { return }
        _ = Match.query(on: req.db)
            .filter(\.$id ~~ Array(grouped.keys))
            .filter(\.$status ~~ [.first, .halftime, .second])
            .all()
            .map { matches in
                for match in matches {
                    guard let id = match.id else { continue }
                    for event in grouped[id, default: []] {
                        MatchPushNotifier.fire(event, match: match, req: req)
                    }
                }
            }
    }

    private func validateGenericWrite(_ event: MatchEvent) throws {
        guard event.type != .assist, event.goalEventId == nil else {
            throw Abort(.badRequest, reason: "Vorlagen werden über das zugehörige Tor bearbeitet.")
        }
    }

    private func validateUpdate(_ update: MatchEvent, id: UUID, on db: Database) async throws -> MatchEvent {
        try validateGenericWrite(update)
        guard let current = try await MatchEvent.find(id, on: db) else { throw Abort(.notFound) }
        try validateGenericWrite(current)
        if current.type == .goal,
           try await GoalEvents.assists(for: id, matchID: current.$match.id, on: db).first() != nil {
            throw Abort(.conflict, reason: "Entfernen Sie zuerst die Vorlage dieses Tors.")
        }
        return current
    }

    private func invalidateStats(for events: [MatchEvent], req: Request) -> EventLoopFuture<Void> {
        let matchIDs = Array(Set(events.map { $0.$match.id }))
        return Match.query(on: req.db)
            .filter(\.$id ~~ matchIDs)
            .all()
            .flatMap { matches in
                EventLoopFuture.andAllSucceed(
                    matches.map { StatsCacheManager.invalidateStats(for: $0, on: req.db) },
                    on: req.eventLoop
                )
            }
    }

    func getPlayerEventsSummary(req: Request) throws -> EventLoopFuture<MatchEventSummary> {
        let playerId = try req.parameters.require("playerId", as: UUID.self)
        return PlayerStatisticsService.calculate(playerID: playerId, on: req.db)
            .map { pair in
                let stats = pair.all
                return MatchEventSummary(
                    goalCount: stats.goalsScored,
                    assistCount: stats.assists,
                    redCardCount: stats.redCards,
                    yellowCardCount: stats.yellowCards,
                    yellowRedCardCount: stats.yellowRedCrd,
                    totalAppearances: stats.matchesPlayed,
                    totalMatches: stats.matchesPlayed
                )
            }
    }
    
    func getPlayerEvents(req: Request) throws -> EventLoopFuture<[MatchEvent]> {
        // Extract the player's UUID from the request parameters
        let playerId = try req.parameters.require("playerId", as: UUID.self)

        // Query the database to find all events associated with the player
        return MatchEvent.query(on: req.db)
            .filter(\.$player.$id == playerId)
            .all()
            .flatMap { MatchEvent.retainingLinkedAssists($0, on: req.db) }
    }

    // Custom delete function to handle event deletion and score/card adjustment
    func deleteEvent(req: Request) throws -> EventLoopFuture<HTTPStatus> {
        try deleteEvent(req: req, eventID: req.parameters.require("id", as: UUID.self))
    }

    func deleteEvent(req: Request, eventID: UUID, expectedMatchID: UUID? = nil) -> EventLoopFuture<HTTPStatus> {
        return req.eventLoop.makeFutureWithTask {
            guard let event = try await MatchEvent.find(eventID, on: req.db) else {
                if let expectedMatchID {
                    return try await GoalEvents.deleteGoal(req: req, matchID: expectedMatchID, goalID: eventID)
                }
                throw Abort(.notFound, reason: "Event not found")
            }
            guard expectedMatchID == nil || expectedMatchID == event.$match.id else {
                throw Abort(.forbidden, reason: "Event does not belong to this match.")
            }
            if event.type == .goal {
                return try await GoalEvents.deleteGoal(req: req, matchID: event.$match.id, goalID: eventID)
            }
            guard let match = try await Match.find(event.$match.id, on: req.db) else { throw Abort(.notFound) }
            switch event.type {
            case .yellowCard, .redCard, .yellowRedCard:
                TeamStatisticsService.removeCardFromSheet(event, match: match)
                try await match.save(on: req.db)
            default: break
            }
            try await event.delete(on: req.db)
            await GoalEvents.invalidate(match, req: req)
            return .ok
        }
    }

}

extension MatchEvent: Mergeable {
    func merge(from other: MatchEvent) -> MatchEvent {
        var merged = self
        merged.id = other.id
        merged.type = other.type
        merged.$match.id = other.$match.id
        merged.$player.id = other.$player.id
        merged.minute = other.minute
        merged.name = other.name
        merged.image = other.image
        merged.number = other.number
        merged.assign = other.assign
        merged.ownGoal = other.ownGoal

        return merged
    }
}
