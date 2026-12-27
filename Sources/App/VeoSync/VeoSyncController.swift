import Foundation
import Fluent
import Vapor

/// Endpoints for the Veo Sync worker (tools/veo-sync). Secured with VEO_SYNC_SERVICE_KEY
/// in the "X-Veo-Sync-Key" header.
///
/// GET  /veo-sync/known                         → slugs already in the database (worker skips completed ones)
/// POST /veo-sync/recordings                    → upsert recording + events + stats, match + map, returns summary
/// POST /veo-sync/recordings/:slug/video        → CDN URL of the full recording
/// POST /veo-sync/recordings/:slug/clips        → clips the worker cut and uploaded
struct VeoSyncController: RouteCollection {

    struct ServiceKeyMiddleware: AsyncMiddleware {
        func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
            let expected = Environment.get("VEO_SYNC_SERVICE_KEY") ?? ""
            let given = request.headers.first(name: "X-Veo-Sync-Key") ?? ""
            guard !expected.isEmpty, given.count == expected.count,
                  zip(given.utf8, expected.utf8).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0 else {
                throw Abort(.unauthorized)
            }
            return try await next.respond(to: request)
        }
    }

    // Global JSON decoder converts snake_case → camelCase, so property names are camelCase without CodingKeys.
    struct RecordingUpsert: Content {
        var veoSlug: String
        var title: String
        var recordedAt: Date?
        var durationSeconds: Double?
        var cameraId: String?
        var veoTeam: String?
        var events: [VeoEvent]
        var stats: [String: [Int]]?
        var raw: [String: String]?
        var analytics: VeoAnalytics?
        /// Set when the run was started for a specific match from the admin.
        var matchId: UUID?
    }
    struct MatchInfo: Content { let matchId: UUID; let date: Date?; let homeName: String; let awayName: String; let score: Score }
    struct VideoUpdate: Content { var videoUrl: String }
    struct ClipUpsert: Content {
        var veoEventId: String?
        var type: String
        var eventSecond: Double
        var startSecond: Double
        var endSecond: Double
        var videoUrl: String
        var thumbnailUrl: String?
    }
    struct KnownRecording: Content { let veoSlug: String; let status: VeoImportStatus; let hasVideo: Bool }

    func boot(routes: RoutesBuilder) throws {
        let sync = routes.grouped("veo-sync").grouped(ServiceKeyMiddleware())
        sync.get("known", use: known)
        sync.get("match", ":id", use: matchInfo)
        // Job queue for the standalone worker (VEO_SYNC_MODE=queue).
        sync.post("jobs", "claim", use: claimJob)
        sync.post("jobs", ":jobId", "log", use: jobLog)
        sync.get("jobs", ":jobId", "summary-render", use: renderSummaryJob)
        sync.post("jobs", ":jobId", "summary-url", use: setSummaryURL)
        sync.on(.POST, "recordings", body: .collect(maxSize: "10mb"), use: upsertRecording)
        sync.post("recordings", ":slug", "video", use: setVideo)
        sync.post("recordings", ":slug", "clips", use: addClips)
    }

    func known(req: Request) async throws -> [KnownRecording] {
        try await VeoRecording.query(on: req.db).all()
            .map { KnownRecording(veoSlug: $0.veoSlug, status: $0.status, hasVideo: $0.videoURL != nil) }
    }

    struct ClaimedJob: Content { let id: UUID; let matchId: UUID; let veoSlug: String?; let withVideo: Bool; let kind: String? }
    struct JobLogUpdate: Content { var lines: [String]; var status: String? }

    /// Oldest queued job → "running", returned to the worker. 204 when there is nothing to do.
    func claimJob(req: Request) async throws -> Response {
        let query = VeoSyncJob.query(on: req.db).filter(\.$status == "queued")
        if req.query[Bool.self, at: "supports_shots"] != true { query.filter(\.$kind != "shots") }
        if req.query[Bool.self, at: "supports_summary"] != true { query.filter(\.$kind != "summary") }
        guard let job = try await query.sort(\.$createdAt, .ascending).first(),
              let id = job.id else { return Response(status: .noContent) }
        job.status = "running"
        job.log.append("Worker hat den Auftrag übernommen")
        try await job.save(on: req.db)
        return try await ClaimedJob(id: id, matchId: job.matchID, veoSlug: job.veoSlug, withVideo: job.withVideo, kind: job.kind).encodeResponse(for: req)
    }

    /// Appends worker output to a job (last 300 lines) and optionally sets its final status.
    func jobLog(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("jobId", as: UUID.self)
        guard let job = try await VeoSyncJob.find(id, on: req.db) else { throw Abort(.notFound) }
        let body = try req.content.decode(JobLogUpdate.self)
        job.log = Array((job.log + body.lines).suffix(300))
        if let status = body.status, ["running", "completed", "failed"].contains(status) { job.status = status }
        try await job.save(on: req.db)
        return .ok
    }

    func setSummaryURL(req: Request) async throws -> HTTPStatus {
        let jobID = try req.parameters.require("jobId", as: UUID.self)
        guard let job = try await VeoSyncJob.find(jobID, on: req.db), job.kind == "summary", job.status == "running",
              let match = try await Match.find(job.matchID, on: req.db) else { throw Abort(.notFound) }
        let body = try req.content.decode(VideoUpdate.self)
        let expectedPath = "/matches/\(job.matchID.uuidString.lowercased())/summary/\(jobID.uuidString.lowercased()).mp4"
        guard let url = URL(string: body.videoUrl), url.scheme == "https",
              ["oekfb-media.fra1.digitaloceanspaces.com", "oekfb-media.fra1.cdn.digitaloceanspaces.com"].contains(url.host ?? ""),
              url.path == expectedPath, url.user == nil, url.password == nil, url.query == nil else {
            throw Abort(.badRequest, reason: "Invalid summary CDN URL")
        }
        match.highlightSummaryVideoURL = body.videoUrl
        try await match.update(on: req.db)
        return .ok
    }

    /// Date and team names of one ÖKFB match, so the worker can find it in the Veo library.
    func matchInfo(req: Request) async throws -> MatchInfo {
        let id = try req.parameters.require("id", as: UUID.self)
        guard let match = try await Match.query(on: req.db).filter(\.$id == id).with(\.$homeTeam).with(\.$awayTeam).first() else {
            throw Abort(.notFound, reason: "Spiel nicht gefunden.")
        }
        return MatchInfo(matchId: id, date: match.details.date,
                         homeName: match.homeBlanket?.name ?? match.homeTeam.teamName,
                         awayName: match.awayBlanket?.name ?? match.awayTeam.teamName,
                         score: match.score)
    }

    func upsertRecording(req: Request) async throws -> VeoRecordingSummary {
        let body = try req.content.decode(RecordingUpsert.self)
        let recording = try await VeoRecording.query(on: req.db).filter(\.$veoSlug == body.veoSlug).first()
            ?? VeoRecording(veoSlug: body.veoSlug, title: body.title)
        recording.title = body.title
        recording.recordedAt = body.recordedAt
        recording.durationSeconds = body.durationSeconds
        recording.cameraID = body.cameraId
        recording.veoTeam = body.veoTeam
        recording.stats = body.stats
        recording.raw = body.raw
        if let analytics = body.analytics { recording.analytics = analytics }
        recording.sidesFlipped = false // fresh data from the worker, in the worker's orientation
        recording.events = body.events.sorted { $0.videoSecond < $1.videoSecond }
        try await Self.assign(recording, to: body.matchId, on: req.db)
        return VeoRecordingSummary(recording)
    }

    func setVideo(req: Request) async throws -> VeoRecordingSummary {
        let recording = try await Self.recording(req)
        recording.videoURL = try req.content.decode(VideoUpdate.self).videoUrl
        if recording.status == .matched { recording.status = .videoUploaded }
        try await recording.save(on: req.db)
        return VeoRecordingSummary(recording)
    }

    func addClips(req: Request) async throws -> [MatchClipResponse] {
        let recording = try await Self.recording(req)
        guard let matchID = recording.matchID else { throw Abort(.conflict, reason: "Aufnahme ist noch keinem Spiel zugeordnet.") }
        let clips = try req.content.decode([ClipUpsert].self)
        let recordingID = try recording.requireID()

        // Reuse the document for a re-cut event, preserving playback counters
        // and cached clip links. Only discard stale clips after successful saves.
        var previous = try await MatchClip.query(on: req.db).filter(\.$veoRecordingID == recordingID).all()

        guard let match = try await Match.find(matchID, on: req.db) else { throw Abort(.notFound, reason: "Spiel nicht gefunden.") }
        let oldTypes = Set(previous.map { $0.editorLink?.originalType ?? $0.type })
        var saved: [MatchClip] = []
        var usedEvents = Set<String>()
        for c in clips {
            let probe = MatchClip()
            probe.type = c.type
            probe.eventSecond = c.eventSecond
            probe.veoEventID = c.veoEventId
            let event = VeoClipSync.event(for: probe, in: recording.events)
            let eventID = event?.veoId ?? c.veoEventId
            if let eventID, !usedEvents.insert(eventID).inserted { continue }
            let index = previous.firstIndex { old in
                if let eventID, let oldID = old.veoEventID { return eventID == oldID }
                return (old.editorLink?.originalType ?? old.type) == c.type && old.eventSecond == c.eventSecond
            }
            let clip = index.map { previous.remove(at: $0) } ?? probe
            if clip.id != nil && clip.matchID != matchID { clip.editorLink = nil }
            clip.matchID = matchID
            clip.veoRecordingID = recordingID
            clip.source = "veo"
            clip.type = c.type
            clip.eventSecond = c.eventSecond
            clip.startSecond = c.startSecond
            clip.endSecond = c.endSecond
            clip.videoURL = c.videoUrl
            clip.thumbnailURL = c.thumbnailUrl
            clip.veoEventID = c.veoEventId
            VeoClipSync.apply(clip, event: event, match: match)
            try await clip.save(on: req.db)
            saved.append(clip)
        }
        // Each import owns only the categories it actually delivered.
        let imported = Set(clips.map(\.type))
        for stale in previous where imported.contains(stale.editorLink?.originalType ?? stale.type) {
            try await stale.delete(on: req.db)
        }
        if recording.status != .needsReview { recording.status = .completed }
        try await recording.save(on: req.db)
        try await VeoClipSync.refresh(recording, match: match, on: req.db)
        if !imported.subtracting(oldTypes).isEmpty {
            await ContentNotice.highlights(saved, match: match, req: req)
        }
        return saved.map { MatchClipResponse($0) }
    }

    // MARK: - Shared

    static func recording(_ req: Request) async throws -> VeoRecording {
        let slug = try req.parameters.require("slug")
        guard let recording = try await VeoRecording.query(on: req.db).filter(\.$veoSlug == slug).first() else {
            throw Abort(.notFound, reason: "Veo-Aufnahme \(slug) unbekannt.")
        }
        return recording
    }

    /// Match (automatic or forced by an admin), map teams/players, link referee events, set status.
    static func assign(_ recording: VeoRecording, to forcedMatchID: UUID?, on db: Database) async throws {
        var notes: [String] = []
        var match: Match?
        if let forcedMatchID {
            match = try await Match.find(forcedMatchID, on: db)
        } else {
            let result = try await VeoMatcher.findMatch(title: recording.title, recordedAt: recording.recordedAt, on: db)
            match = result.match; notes += result.notes
        }
        if let match, let matchID = match.id {
            let mapped = VeoMatcher.mapEvents(recording.events, match: match)
            let linked = try await VeoEventLinker.link(mapped.events, match: match, starts: VeoEventLinker.periodStarts(recording), on: db)
            recording.events = linked.events
            notes += mapped.notes + linked.notes
            // Analytics follow the final teams: shots take the team of their event, the rest flips with the sides.
            let flipNow = mapped.flipped != (recording.sidesFlipped ?? false)
            if flipNow, let stats = recording.stats { recording.stats = stats.mapValues { $0.count == 2 ? [$0[1], $0[0]] : $0 } }
            recording.sidesFlipped = mapped.flipped
            if var analytics = recording.analytics {
                let teamByEvent = Dictionary(recording.events.compactMap { e in e.veoId.map { ($0, e.team?.rawValue) } }, uniquingKeysWith: { a, _ in a })
                if flipNow { analytics.flipSides() }
                for i in analytics.shots.indices { if let id = analytics.shots[i].veoId, let t = teamByEvent[id] { analytics.shots[i].team = t } }
                recording.analytics = analytics
            }
            recording.matchID = matchID
            let needsReview = notes.contains { !$0.hasPrefix("ℹ︎") }
            recording.status = !needsReview ? (recording.videoURL == nil ? .matched : .videoUploaded) : .needsReview
        } else {
            recording.matchID = nil
            recording.status = .needsReview
        }
        recording.reviewNotes = notes.isEmpty ? nil : notes
        recording.error = nil
        try await recording.save(on: db)
        // Clips copy player/team/score from their event: keep them in step after every re-link.
        if let match { try await VeoClipSync.refresh(recording, match: match, on: db) }
    }
}
