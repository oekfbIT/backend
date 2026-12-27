//
//  AdminController+Veo.swift
//
//  GET  /admin/matches/:id/veo                 recording linked to the match, latest sync job, clip count
//  POST /admin/matches/:id/veo/sync            { "veo_url": optional link/slug, "with_video": true }  start worker
//  GET  /admin/veo/recordings?status=…         import review list
//  POST /admin/veo/recordings/:slug/assign     { "match_id": "…" }
//

import Foundation
import Vapor
import Fluent

struct AssignVeoRecordingRequest: Content {
    var matchId: UUID   // "match_id" (global snake_case decoder)
}

struct StartVeoSyncRequest: Content {
    var veoUrl: String?
    var withVideo: Bool?
    var shotsOnly: Bool?
}

struct MatchVeoStatus: Content {
    let clips: [VeoAdminClip]
    let goals: [VeoAdminGoal]
    let eventCounts: [String: Int]
    let availableShots: Int?
    let videoPlayback: [AdminVideoPlayback]
    let recording: VeoRecordingSummary?
    let job: VeoSyncJobResponse?
    let clipCount: Int
    let goalClipCount: Int
    let summaryJob: VeoSyncJobResponse?
    let highlightSummaryVideoUrl: String?
}

struct StartVeoSummaryRequest: Content {
    var regenerate: Bool?

    func shouldStart(hasVideo: Bool, jobStatus: String?) -> Bool {
        guard jobStatus != "queued", jobStatus != "running" else { return false }
        return !hasVideo || regenerate == true
    }
}

private enum SummaryStartLock {
    private static let lock = NSLock()
    private static var matches = Set<UUID>()

    static func acquire(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return matches.insert(id).inserted
    }

    static func release(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        matches.remove(id)
    }
}

extension AdminController {
    func setupVeoRoutes(on root: RoutesBuilder) {
        let veo = root.grouped("veo", "recordings")
        veo.get(use: listVeoRecordings)
        veo.post(":slug", "assign", use: assignVeoRecording)

        let match = root.grouped("matches", ":id", "veo")
        match.get(use: matchVeoStatus)
        match.patch("clips", ":clipId", use: VeoClipEditor.save)
        match.post("sync", use: startMatchVeoSync)
        match.post("summary", use: startMatchVeoSummary)
    }

    func listVeoRecordings(req: Request) async throws -> [VeoRecordingSummary] {
        var query = VeoRecording.query(on: req.db).sort(\.$recordedAt, .descending).limit(200)
        if let status = req.query[String.self, at: "status"].flatMap(VeoImportStatus.init(rawValue:)) {
            query = query.filter(\.$status == status)
        }
        return try await query.all().map { VeoRecordingSummary($0) }
    }

    func assignVeoRecording(req: Request) async throws -> VeoRecordingSummary {
        let recording = try await VeoSyncController.recording(req)
        let body = try req.content.decode(AssignVeoRecordingRequest.self)
        try await VeoSyncController.assign(recording, to: body.matchId, on: req.db)
        return VeoRecordingSummary(recording)
    }

    func matchVeoStatus(req: Request) async throws -> MatchVeoStatus {
        let matchID = try req.parameters.require("id", as: UUID.self)
        let recording = try await VeoRecording.query(on: req.db).filter(\.$matchID == matchID).first()
        let job = try await VeoSyncJob.query(on: req.db).filter(\.$matchID == matchID).filter(\.$kind != "summary").sort(\.$createdAt, .descending).first()
        let summaryJob = try await VeoSyncJob.query(on: req.db).filter(\.$matchID == matchID).filter(\.$kind == "summary").sort(\.$createdAt, .descending).first()
        for job in [job, summaryJob].compactMap({ $0 }) {
            if ["running", "queued"].contains(job.status), let updated = job.updatedAt ?? job.createdAt, Date().timeIntervalSince(updated) > 1800 {
                let wasQueued = job.status == "queued"
                job.status = "failed"
                job.log.append(wasQueued ? "✗ Kein Worker hat den Auftrag übernommen (läuft der Veo-Worker?)" : "✗ Keine Rückmeldung mehr (Worker neu gestartet?)")
                try await job.save(on: req.db)
            }
        }
        let clips = try await MatchClip.query(on: req.db).filter(\.$matchID == matchID).sort(\.$eventSecond).all()
        let goals = clips.filter { $0.type == "goal" }
        let playableGoals = goals.filter { !($0.videoURL ?? "").isEmpty || (recording?.videoURL != nil && $0.endSecond > $0.startSecond) }
        let match = try await Match.find(matchID, on: req.db)
        let playback = try await VideoPlayback.breakdown(req, match: match, recording: recording, clips: clips)
        let sheet = try await MatchEvent.query(on: req.db).filter(\.$match.$id == matchID).all()
        let links = sheet.filter { $0.type == .goal }.map { VeoAdminGoal($0, sheet: sheet) }.sorted { $0.minute < $1.minute }
        let cards = clips.map { VeoAdminClip($0, recording: recording, goals: links) }
        let counts = Dictionary(grouping: recording?.events ?? [], by: \.type).mapValues(\.count)
        return MatchVeoStatus(clips: cards, goals: links, eventCounts: counts,
                              availableShots: recording?.raw?["shot_clips"].flatMap(Int.init), videoPlayback: playback, recording: recording.map { VeoRecordingSummary($0) }, job: job.map { VeoSyncJobResponse($0) }, clipCount: clips.count,
                              goalClipCount: playableGoals.count, summaryJob: summaryJob.map { VeoSyncJobResponse($0) }, highlightSummaryVideoUrl: match?.highlightSummaryVideoURL)
    }

    func startMatchVeoSummary(req: Request) async throws -> MatchVeoStatus {
        let matchID = try req.parameters.require("id", as: UUID.self)
        guard SummaryStartLock.acquire(matchID) else { throw Abort(.conflict, reason: "Das Highlight-Video wird bereits angefordert.") }
        defer { SummaryStartLock.release(matchID) }
        guard let match = try await Match.find(matchID, on: req.db) else { throw Abort(.notFound) }
        let status = try await matchVeoStatus(req: req)
        let body = (req.body.data?.readableBytes ?? 0) == 0
            ? StartVeoSummaryRequest() : try req.content.decode(StartVeoSummaryRequest.self)
        // Keep the published URL until the worker has uploaded its replacement.
        guard body.shouldStart(hasVideo: match.highlightSummaryVideoURL?.isEmpty == false,
                               jobStatus: status.summaryJob?.status) else { return status }
        guard !["queued", "running"].contains(status.job?.status ?? ""), status.goalClipCount > 0 else {
            throw Abort(.conflict, reason: "Bitte zuerst die Tor-Highlights importieren.")
        }
        let job = VeoSyncJob(matchID: matchID, veoSlug: nil, withVideo: false, kind: "summary")
        job.log = ["Highlight-Video wird erstellt und auf dem CDN gespeichert."]
        if VeoSyncMode.isQueue { job.status = "queued" }
        try await job.save(on: req.db)
        if !VeoSyncMode.isQueue {
            do { try VeoSyncRunner.start(job: job, app: req.application) }
            catch {
                job.status = "failed"; job.log.append("✗ Worker konnte nicht gestartet werden.")
                try await job.save(on: req.db)
            }
        }
        return try await matchVeoStatus(req: req)
    }

    func startMatchVeoSync(req: Request) async throws -> MatchVeoStatus {
        let matchID = try req.parameters.require("id", as: UUID.self)
        guard try await Match.find(matchID, on: req.db) != nil else { throw Abort(.notFound, reason: "Spiel nicht gefunden.") }
        if let running = try await VeoSyncJob.query(on: req.db).filter(\.$matchID == matchID).filter(\.$status ~~ ["running", "queued"]).first(),
           let updated = running.updatedAt ?? running.createdAt, Date().timeIntervalSince(updated) < 1800 {
            throw Abort(.conflict, reason: "Für dieses Spiel läuft bereits ein Veo-Import.")
        }
        let body = req.body.data?.readableBytes == 0 || req.body.data == nil ? StartVeoSyncRequest() : try req.content.decode(StartVeoSyncRequest.self)
        // Accept a full link (…/matches/<slug>/) or the bare slug.
        var slug: String? = nil
        if let text = body.veoUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            if let range = text.range(of: #"/matches/[^/?#]+"#, options: .regularExpression) {
                slug = String(text[range].dropFirst("/matches/".count))
            } else {
                slug = text
            }
        }
        let shots = body.shotsOnly == true
        if shots {
            guard let rec = try await VeoRecording.query(on: req.db).filter(\.$matchID == matchID).first(),
                  let rid = rec.id, try await MatchClip.query(on: req.db).filter(\.$veoRecordingID == rid).first() != nil || rec.status == .completed else {
                throw Abort(.conflict, reason: "Bitte zuerst die Tore importieren.")
            }
            slug = rec.veoSlug
        }
        let job = VeoSyncJob(matchID: matchID, veoSlug: slug, withVideo: shots || (body.withVideo ?? true), kind: shots ? "shots" : nil)
        if VeoSyncMode.isQueue {
            job.status = "queued"
            job.log = ["In Warteschlange – der Veo-Worker übernimmt in Kürze…"]
            try await job.save(on: req.db)
            return try await matchVeoStatus(req: req)
        }
        try await job.save(on: req.db)
        do {
            try VeoSyncRunner.start(job: job, app: req.application)
        } catch {
            job.status = "failed"; job.log = ["✗ \(error)"]
            try await job.save(on: req.db)
        }
        return try await matchVeoStatus(req: req)
    }
}
