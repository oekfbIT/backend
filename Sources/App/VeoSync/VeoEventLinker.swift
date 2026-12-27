import Foundation
import Vapor
import Fluent

extension Score: Equatable {
    static func == (lhs: Score, rhs: Score) -> Bool {
        lhs.home == rhs.home && lhs.away == rhs.away
    }
}

/// Links Veo goals/cards to the referee's MatchEvents by match minute, and keeps clips in sync.
///
/// Veo is trusted for *when* something happened (video second); the referee sheet is trusted for
/// *who* and *which team*. Pairing keeps the order of both lists and only matches events whose
/// minutes are close (a missed or extra Veo goal no longer shifts every later goal).
enum VeoEventLinker {
    // MARK: Settings
    /// Minutes per half (Kleinfeld: 25). The referee's minutes run on (2nd half = 26…50).
    static var halfMinutes: Int { Environment.get("VEO_HALF_MINUTES").flatMap(Int.init) ?? 25 }
    /// Allowed difference referee minute − Veo minute. Referees usually log a goal a bit late.
    static var earlyTolerance: Int { Environment.get("VEO_LINK_MINUTES_EARLY").flatMap(Int.init) ?? 3 }
    static var lateTolerance: Int { Environment.get("VEO_LINK_MINUTES_LATE").flatMap(Int.init) ?? 6 }

    // MARK: Minutes

    /// Video second where each half starts (period → second), from analytics or the raw periods.
    static func periodStarts(_ recording: VeoRecording) -> [Int: Double] {
        var starts: [Int: Double] = [:]
        for p in recording.analytics?.periods ?? [] { if let s = p.start { starts[p.period] = s } }
        if starts.isEmpty, let json = recording.raw?["periods"], let data = json.data(using: .utf8) {
            struct P: Decodable { let period: Int; let start: Double? }
            for p in (try? JSONDecoder().decode([P].self, from: data)) ?? [] { if let s = p.start { starts[p.period] = s } }
        }
        return starts
    }

    /// Match minute (1-based, continuous over halves) of a Veo event, or nil without period data.
    static func minute(of event: VeoEvent, starts: [Int: Double]) -> Int? {
        guard !starts.isEmpty else { return nil }
        let period = event.period ?? starts.filter { event.videoSecond >= $0.value - 5 }.map(\.key).max() ?? 1
        guard let start = starts[period] else { return nil }
        let inHalf = max(0, Int(((event.videoSecond - start) / 60).rounded(.down))) + 1
        return inHalf + (period - 1) * halfMinutes
    }

    // MARK: Linking

    struct RefEvent { let event: MatchEvent; let team: MatchAssignment?; let minute: Int }

    /// Order-preserving alignment (edit-distance style) of Veo events and referee events.
    /// Returns pairs (veoIndex, refIndex). Matching costs the minute gap (+ a penalty if the teams differ);
    /// leaving an event unmatched costs `skip`. Pairs outside the tolerance window are never matched.
    static func align(veo: [(minute: Int, team: MatchAssignment?)], refs: [RefEvent]) -> [(Int, Int)] {
        let n = veo.count, m = refs.count
        guard n > 0, m > 0 else { return [] }
        let skip = 6.0
        func cost(_ i: Int, _ j: Int) -> Double? {
            let d = refs[j].minute - veo[i].minute
            guard d >= -earlyTolerance && d <= lateTolerance else { return nil }
            let gap = d >= 0 ? Double(d) * 0.5 : Double(-d)
            let teamPenalty = (veo[i].team != nil && refs[j].team != nil && veo[i].team != refs[j].team) ? 4.0 : 0
            return gap + teamPenalty
        }
        var dp = Array(repeating: Array(repeating: Double.infinity, count: m + 1), count: n + 1)
        var move = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1) // 1 match, 2 skip veo, 3 skip ref
        dp[0][0] = 0
        for i in 0...n {
            for j in 0...m {
                if i == 0 && j == 0 { continue }
                if i > 0, j > 0, let c = cost(i - 1, j - 1), dp[i - 1][j - 1] + c < dp[i][j] { dp[i][j] = dp[i - 1][j - 1] + c; move[i][j] = 1 }
                if i > 0, dp[i - 1][j] + skip < dp[i][j] { dp[i][j] = dp[i - 1][j] + skip; move[i][j] = 2 }
                if j > 0, dp[i][j - 1] + skip < dp[i][j] { dp[i][j] = dp[i][j - 1] + skip; move[i][j] = 3 }
            }
        }
        var pairs: [(Int, Int)] = []
        var i = n, j = m
        while i > 0 || j > 0 {
            switch move[i][j] {
            case 1: pairs.append((i - 1, j - 1)); i -= 1; j -= 1
            case 2: i -= 1
            default: j -= 1
            }
        }
        return pairs.reversed()
    }

    /// Links goals and cards to the referee sheet. The referee decides player, team, own goal and the
    /// running score; Veo only provides the moment. Returns the events and review notes.
    static func link(_ input: [VeoEvent], match: Match, starts: [Int: Double], on db: Database) async throws -> (events: [VeoEvent], notes: [String]) {
        guard let matchID = match.id else { return (input, []) }
        var events = input
        var notes: [String] = []
        let referee = try await MatchEvent.query(on: db).filter(\.$match.$id == matchID).all()
        for i in events.indices { events[i].minute = minute(of: events[i], starts: starts) }

        let categories: [(veoType: String, label: String, refTypes: [MatchEventType], isGoal: Bool)] = [
            ("goal", "Tore", [.goal], true),
            ("yellow_card", "Gelbe Karten", [.yellowCard], false),
            ("red_card", "Rote Karten", [.redCard, .yellowRedCard], false),
        ]
        for category in categories {
            let veoIdx = events.indices.filter { events[$0].type == category.veoType }.sorted { events[$0].videoSecond < events[$1].videoSecond }
            let refs: [RefEvent] = referee.filter { category.refTypes.contains($0.type) }
                .map { RefEvent(event: $0, team: category.isGoal ? TeamStatisticsService.scoringAssignment(for: $0, in: match) : TeamStatisticsService.assignment(for: $0, in: match), minute: $0.minute) }
                .sorted { $0.minute < $1.minute }
            guard !veoIdx.isEmpty else { continue }

            if refs.isEmpty {
                if category.isGoal { notes.append("Kein Tor auf dem Spielbericht – Torschützen nur über Veo-Rückennummern (unsicher)") }
                continue
            }

            var pairs: [(Int, Int)]
            if veoIdx.allSatisfy({ events[$0].minute != nil }) {
                pairs = align(veo: veoIdx.map { (minute: events[$0].minute!, team: events[$0].team) }, refs: refs)
            } else {
                // No half start times: fall back to order per team (old behaviour).
                notes.append("ℹ︎ \(category.label): keine Halbzeit-Zeiten von Veo – Zuordnung nur nach Reihenfolge")
                pairs = []
                for team in [MatchAssignment.home, .away] {
                    let v = veoIdx.indices.filter { events[veoIdx[$0]].team == team }
                    let r = refs.indices.filter { refs[$0].team == team }
                    for (a, b) in zip(v, r) { pairs.append((a, b)) }
                }
            }

            var matchedVeo = Set<Int>(), matchedRef = Set<Int>()
            for (vi, rj) in pairs {
                let idx = veoIdx[vi], ref = refs[rj]
                matchedVeo.insert(vi); matchedRef.insert(rj)
                let veoTeam = events[idx].team
                events[idx].refereeEventId = ref.event.id
                events[idx].refereeMinute = ref.minute
                if let team = ref.team { events[idx].team = team }
                events[idx].ownGoal = category.isGoal ? (ref.event.ownGoal == true) : nil
                if let player = ref.event.$player.id {
                    events[idx].playerId = player
                    events[idx].playerName = ref.event.name
                } else if veoTeam != events[idx].team {
                    // Team corrected by the referee: the jersey-number player belongs to the other team.
                    events[idx].playerId = nil; events[idx].playerName = nil
                }
            }
            // Veo events the referee doesn't know: no player (a misread jersey number would credit the wrong player).
            let extra = veoIdx.indices.filter { !matchedVeo.contains($0) }
            for vi in extra { events[veoIdx[vi]].playerId = nil; events[veoIdx[vi]].playerName = nil }
            if !extra.isEmpty {
                let minutes = extra.compactMap { events[veoIdx[$0]].minute }.map { "\($0)'" }.joined(separator: ", ")
                notes.append("\(extra.count) \(category.label) in Veo ohne passenden Eintrag im Spielbericht\(minutes.isEmpty ? "" : " (\(minutes))") – kein Spieler zugeordnet")
            }
            let missing = refs.indices.filter { !matchedRef.contains($0) }
            if !missing.isEmpty {
                notes.append("ℹ︎ \(missing.count) \(category.label) aus dem Spielbericht nicht in Veo gefunden (\(missing.map { "\(refs[$0].minute)'" }.joined(separator: ", ")))")
            }

            // Running score from the referee sheet (official), stored on the matched Veo goals.
            if category.isGoal {
                var home = 0, away = 0
                var scoreByRef: [UUID: Score] = [:]
                for ref in refs {
                    if ref.team == .home { home += 1 } else if ref.team == .away { away += 1 }
                    if let id = ref.event.id { scoreByRef[id] = Score(home: home, away: away) }
                }
                for idx in veoIdx { events[idx].scoreAfter = events[idx].refereeEventId.flatMap { scoreByRef[$0] } }
            }
        }
        return (events, notes)
    }
}

/// Keeps MatchClips in sync with their Veo event (player, team, score, own goal, jersey number).
enum VeoClipSync {
    /// The event a clip shows: by Veo event id, else the nearest event of the same type (±20 s).
    static func event(for clip: MatchClip, in events: [VeoEvent]) -> VeoEvent? {
        if let id = clip.veoEventID, let e = events.first(where: { $0.veoId == id }) { return e }
        return events.filter { $0.type == clip.type && abs($0.videoSecond - clip.eventSecond) <= 20 }
            .min { abs($0.videoSecond - clip.eventSecond) < abs($1.videoSecond - clip.eventSecond) }
    }

    /// Copies the event's mapping onto the clip. Jersey number comes from the lineup of the assigned player.
    static func apply(_ clip: MatchClip, event: VeoEvent?, match: Match) {
        clip.veoEventID = event?.veoId ?? clip.veoEventID
        clip.team = event?.team
        clip.playerID = event?.playerId
        clip.playerName = event?.playerName
        clip.ownGoal = event?.ownGoal
        clip.minute = event?.refereeMinute ?? event?.minute
        clip.scoreAfter = event?.scoreAfter
        let lineup = (match.homeBlanket?.players ?? []) + (match.awayBlanket?.players ?? [])
        clip.jerseyNumber = event?.playerId.flatMap { id in lineup.first { $0.id == id }?.number } ?? event?.jerseyNumber
    }

    /// Re-applies the current event mapping to all clips of a recording.
    static func refresh(_ recording: VeoRecording, match: Match, on db: Database) async throws {
        guard let recordingID = recording.id, let matchID = match.id else { return }
        let clips = try await MatchClip.query(on: db).filter(\.$veoRecordingID == recordingID).all()
        let sheet = try await MatchEvent.query(on: db).filter(\.$match.$id == matchID).all()
        for clip in clips {
            let mapped = event(for: clip, in: recording.events)
            apply(clip, event: mapped, match: match)
            VeoClipEditor.reconcile(clip, event: mapped, match: match, sheet: sheet, events: recording.events)
            if clip.hasChanges { try await clip.save(on: db) }
        }
    }
}

/// When the referee adds, changes or deletes a goal/card, re-link the match's Veo recording so the
/// clips show the corrected scorer. Never blocks or fails the referee's save.
struct MatchEventVeoSyncMiddleware: AsyncModelMiddleware {
    func create(model: MatchEvent, on db: Database, next: AnyAsyncModelResponder) async throws {
        try await next.create(model, on: db); await relink(model, on: db)
    }
    func update(model: MatchEvent, on db: Database, next: AnyAsyncModelResponder) async throws {
        try await next.update(model, on: db); await relink(model, on: db)
    }
    func delete(model: MatchEvent, force: Bool, on db: Database, next: AnyAsyncModelResponder) async throws {
        try await next.delete(model, force: force, on: db); await relink(model, on: db)
    }

    private func relink(_ event: MatchEvent, on db: Database) async {
        guard [MatchEventType.goal, .assist, .yellowCard, .redCard, .yellowRedCard].contains(event.type) else { return }
        let matchID = event.$match.id
        do {
            guard let recording = try await VeoRecording.query(on: db).filter(\.$matchID == matchID).first() else { return }
            try await VeoSyncController.assign(recording, to: matchID, on: db)
        } catch {
            db.logger.warning("Veo re-link after referee event change failed: \(error)")
        }
    }
}
