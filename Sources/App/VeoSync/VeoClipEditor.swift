import Fluent
import Vapor

// The Veo event ID remains the import identity. Manual classification and
// the official goal link survive a new cut or automatic referee reconciliation.
struct VeoEditorLink: Codable {
    let originalType: String
    let type: String
    let eventId: UUID?
    let playerId: UUID?
}

struct VeoAdminGoal: Content {
    let id: UUID?
    let minute: Int
    let side: MatchAssignment?
    let playerId: UUID?
    let name: String?
    let assistPlayerId: UUID?
    let ownGoal: Bool
    init(_ event: MatchEvent, sheet: [MatchEvent]) {
        id = event.id
        minute = event.minute
        playerId = event.$player.id
        side = event.assign
        name = event.name
        ownGoal = event.ownGoal == true
        assistPlayerId = sheet.first { $0.type == .assist && $0.goalEventId == event.id }?.$player.id
    }
}

struct VeoAdminClip: Content {
    let clip: MatchClipResponse
    let eventId: UUID?
    let assistPlayerId: UUID?
    let edited: Bool
    init(_ model: MatchClip, recording: VeoRecording?, goals: [VeoAdminGoal]) {
        clip = MatchClipResponse(model)
        edited = model.editorLink != nil
        let inferred = VeoClipSync.event(for: model, in: recording?.events ?? [])?.refereeEventId
        let link = edited ? model.editorLink?.eventId : inferred
        let goal = goals.first { $0.id == link }
        eventId = goal?.id
        assistPlayerId = goal?.assistPlayerId
    }
}

enum VeoClipEditor {
    struct Edit: Content {
        let type: String
        let eventId: UUID?
        let playerId: UUID?
        let assistPlayerId: UUID?
    }

    static func save(req: Request) async throws -> HTTPStatus {
        let matchID = try req.parameters.require("id", as: UUID.self)
        let clipID = try req.parameters.require("clipId", as: UUID.self)
        let edit = try req.content.decode(Edit.self)
        guard ["goal", "shot", "save", "penalty", "chance", "other"].contains(edit.type),
              edit.type == "goal" || edit.eventId == nil,
              edit.eventId != nil || edit.assistPlayerId == nil else { throw Abort(.badRequest) }
        let match = try await GoalEvents.withGoalWrites(on: req.db) { db in
            guard let match = try await Match.find(matchID, on: db),
                  let clip = try await MatchClip.find(clipID, on: db), clip.matchID == matchID,
                  let recording = try await VeoRecording.find(clip.veoRecordingID, on: db),
                  recording.matchID == matchID else { throw Abort(.notFound) }
            let home = match.homeBlanket?.players ?? []
            let away = match.awayBlanket?.players ?? []
            let player = (home + away).first { $0.id == edit.playerId }
            guard edit.playerId == nil || player != nil else {
                throw Abort(.badRequest, reason: "Spieler ist nicht aufgestellt.")
            }
            if let eventID = edit.eventId {
                guard let goal = try await MatchEvent.find(eventID, on: db), goal.$match.id == matchID,
                      goal.type == .goal, let player,
                      let side = TeamStatisticsService.scoringAssignment(for: goal, in: match) else {
                    throw Abort(.badRequest, reason: "Bitte ein Tor und einen Spieler dieses Spiels wählen.")
                }
                let scorerSide: MatchAssignment = home.contains { $0.id == player.id } ? .home : .away
                goal.assign = side
                goal.ownGoal = scorerSide != side
                goal.$player.id = player.id
                goal.name = player.name
                goal.number = String(player.number)
                goal.image = player.image
                let assist = try edit.assistPlayerId.map { try GoalEvents.makeAssist(playerID: $0, goal: goal, match: match) }
                let existing = GoalEvents.assists(for: eventID, matchID: matchID, on: db)
                if let assist {
                    if let old = try await existing.first() {
                        old.$player.id = assist.$player.id
                        old.name = assist.name
                        old.number = assist.number
                        old.image = assist.image
                        old.assign = side
                        old.minute = goal.minute
                        try await old.save(on: db)
                    } else { try await assist.create(on: db) }
                } else { try await existing.delete() }
                try await goal.save(on: db)
            }
            clip.editorLink = VeoEditorLink(originalType: clip.editorLink?.originalType ?? clip.type,
                type: edit.type, eventId: edit.eventId, playerId: edit.playerId)
            try await clip.save(on: db)
            // Reload after MatchEvent middleware so we never restore stale mappings.
            guard let latest = try await VeoRecording.find(recording.id, on: db) else { throw Abort(.notFound) }
            try await VeoClipSync.refresh(latest, match: match, on: db)
            return match
        }
        if edit.eventId != nil { await GoalEvents.invalidate(match, req: req) }
        return .noContent
    }

    static func reconcile(_ clip: MatchClip, event: VeoEvent?, match: Match, sheet: [MatchEvent], events: [VeoEvent]) {
        let manual = clip.editorLink
        let link = manual == nil ? event?.refereeEventId : manual?.eventId
        let goal = sheet.first { $0.type == .goal && $0.id == link }
        clip.assistPlayerID = goal.flatMap { goal in sheet.first { $0.type == .assist && $0.goalEventId == goal.id }?.$player.id }
        guard let manual else { return }
        clip.type = manual.type
        let id = manual.eventId == nil ? manual.playerId : goal?.$player.id
        let home = match.homeBlanket?.players ?? []
        let lineup = home + (match.awayBlanket?.players ?? [])
        let player = lineup.first { $0.id == id }
        clip.playerID = player?.id
        clip.playerName = player?.name
        clip.jerseyNumber = player?.number
        clip.team = goal?.assign ?? player.map { p in home.contains { $0.id == p.id } ? .home : .away } ?? event?.team
        clip.minute = goal?.minute ?? event?.minute
        clip.ownGoal = goal?.ownGoal
        clip.scoreAfter = goal.flatMap { g in events.first { $0.refereeEventId == g.id }?.scoreAfter }
    }
}
