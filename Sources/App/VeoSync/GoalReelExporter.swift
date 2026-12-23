import Foundation
import Fluent
import Vapor

struct GoalReelRequest: Content {
    enum Layout: String, Codable { case wide, fill }
    let layout: Layout?
    let language: String?
    let asynchronous: Bool?
    let cropPosition: Int?
}

struct GoalReelMetadata: Encodable {
    struct TeamInfo: Encodable {
        let name: String
        let logo: String?
    }

    let clipURL: String?
    let recordingURL: String?
    let startSecond: Double
    let duration: Double
    let goalOffset: Double?
    let scoreBefore: Score?
    let scoreAfter: Score
    let scoreIsFinal: Bool
    let home: TeamInfo
    let away: TeamInfo
    let playerName: String?
    let playerImage: String?
    let teamName: String?
    let minute: Int?
    let ownGoal: Bool
    let layout: GoalReelRequest.Layout
    let cropPosition: Int
    let language: String

    /// Use a known immediately preceding score when possible. A normal goal adds exactly one.
    static func scoreBefore(after: Score, previous: Score?, side: MatchAssignment?, ownGoal: Bool) -> Score? {
        if let previous, previous.home >= 0, previous.away >= 0,
           (after.home == previous.home + 1 && after.away == previous.away ||
            after.away == previous.away + 1 && after.home == previous.home) {
            return previous
        }
        if after.home + after.away == 1, after.home >= 0, after.away >= 0 {
            return Score(home: 0, away: 0)
        }
        guard !ownGoal else { return nil }
        switch side {
        case .home where after.home > 0: return Score(home: after.home - 1, away: after.away)
        case .away where after.away > 0: return Score(home: after.home, away: after.away - 1)
        default: return nil
        }
    }
}

struct MatchHighlightsReelMetadata: Encodable {
    let clips: [GoalReelMetadata]
}

enum GoalReelExporter {
    private static let queue = DispatchQueue(label: "goal-reel-export", qos: .userInitiated)
    private static let capacity = DispatchSemaphore(value: 1)

    static func render(_ metadata: GoalReelMetadata, logger: Logger) async throws -> Data {
        guard reserveSlot() else {
            throw Abort(.serviceUnavailable, reason: "Reel rendering is busy. Please try again shortly.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                defer { capacity.signal() }
                do {
                    continuation.resume(returning: try renderFile(metadata))
                } catch {
                    logger.warning("Goal reel rendering failed: \((error as? AbortError)?.reason ?? String(describing: type(of: error)))")
                    continuation.resume(throwing: Abort(.serviceUnavailable, reason: "The reel could not be rendered. Please try again."))
                }
            }
        }
    }

    private enum Job {
        case running
        case ready(Data, Date)
        case failed(Date)
    }
    private static let jobsLock = NSLock()
    private static var jobs: [String: Job] = [:]

    enum PollStatus {
        case pending
        case ready(Data)
    }

    static func existingJob(key: String) throws -> PollStatus? {
        jobsLock.lock()
        defer { jobsLock.unlock() }
        switch jobs[key] {
        case .running: return .pending
        case .ready(let data, let expiry) where expiry > Date(): return .ready(data)
        case .failed(let expiry) where expiry > Date():
            jobs.removeValue(forKey: key)
            throw Abort(.serviceUnavailable, reason: "The reel could not be rendered. Please try again.")
        default:
            jobs.removeValue(forKey: key)
            return nil
        }
    }

    // Polling keeps each HTTP request short, even on a busy render host.
    static func poll<Metadata: Encodable>(_ metadata: Metadata, key: String, timeout: Double = 180, logger: Logger) throws -> Data? {
        jobsLock.lock()
        defer { jobsLock.unlock() }
        let now = Date()
        jobs = jobs.filter { _, job in
            switch job {
            case .running: return true
            case .ready(_, let expiry), .failed(let expiry): return expiry > now
            }
        }
        switch jobs[key] {
        case .running: return nil
        case .ready(let data, _): return data
        case .failed:
            jobs.removeValue(forKey: key)
            throw Abort(.serviceUnavailable, reason: "The reel could not be rendered. Please try again.")
        case nil: break
        }
        guard reserveSlot() else { return nil }
        // Bound memory use by evicting old results before starting another job.
        if jobs.count >= 2 { jobs.removeAll() }
        jobs[key] = .running
        queue.async {
            let result: Job
            do {
                result = .ready(try renderFile(metadata, timeout: timeout), Date().addingTimeInterval(300))
            } catch {
                logger.warning("Goal reel rendering failed: \((error as? AbortError)?.reason ?? String(describing: type(of: error)))")
                result = .failed(Date().addingTimeInterval(60))
            }
            jobsLock.lock()
            jobs[key] = result
            capacity.signal()
            jobsLock.unlock()
        }
        return nil
    }

    private static func reserveSlot() -> Bool {
        capacity.wait(timeout: .now()) == .success
    }

    private static func renderFile<Metadata: Encodable>(_ metadata: Metadata, timeout: Double = 180) throws -> Data {
        guard let script = Bundle.module.url(forResource: "render_reel", withExtension: "py", subdirectory: "Reel") else {
            throw Abort(.internalServerError)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("metadata.json")
        let output = folder.appendingPathComponent("goal.mp4")
        try JSONEncoder().encode(metadata).write(to: input)

        let process = Process()
        let python = Environment.get("PLAYER_BACKGROUND_PYTHON") ?? "/usr/bin/python3"
        // Keep normal API traffic responsive on the shared single-CPU service.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nice")
        process.arguments = ["-n", "10", python, script.path, input.path, output.path]
        process.standardOutput = FileHandle.nullDevice
        let diagnostics = folder.appendingPathComponent("stderr")
        try Data().write(to: diagnostics)
        let errorHandle = try FileHandle(forWritingTo: diagnostics)
        defer { try? errorHandle.close() }
        process.standardError = errorHandle
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            process.waitUntilExit()
            throw Abort(.gatewayTimeout)
        }
        guard process.terminationStatus == 0 else {
            let lines = (try? String(contentsOf: diagnostics, encoding: .utf8))?.split(separator: "\n")
            let failure = lines?.last.map(String.init) ?? "UnknownError"
            let safeFailure = failure.prefix(80).allSatisfy { $0.isLetter } ? String(failure.prefix(80)) : "UnknownError"
            throw Abort(.serviceUnavailable, reason: "Reel worker failed: \(safeFailure)")
        }
        let values = try output.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize, size > 0, size <= 45 * 1024 * 1024 else { throw Abort(.unprocessableEntity) }
        return try Data(contentsOf: output)
    }
}

extension ClientController {
    func exportGoalReel(req: Request) async throws -> Response {
        let matchID = try req.parameters.require("matchId", as: UUID.self)
        let clipID = try req.parameters.require("clipId", as: UUID.self)
        let options = try req.query.decode(GoalReelRequest.self)
        guard let clip = try await MatchClip.find(clipID, on: req.db), clip.matchID == matchID, clip.type == "goal",
              let match = try await Match.query(on: req.db).filter(\.$id == matchID).with(\.$homeTeam).with(\.$awayTeam).first(),
              let metadata = try await Self.goalReelMetadata(clip: clip, match: match, options: options, req: req) else {
            throw Abort(.notFound)
        }
        let bytes: Data
        if options.asynchronous == true {
            let key = "\(matchID)-\(clipID)-\(metadata.layout.rawValue)-\(metadata.cropPosition)-\(metadata.language)"
            guard let result = try GoalReelExporter.poll(metadata, key: key, logger: req.logger) else { return Self.reelPending() }
            bytes = result
        } else {
            bytes = try await GoalReelExporter.render(metadata, logger: req.logger)
        }
        return Self.reelResponse(bytes, filename: "oekfb-goal.mp4")
    }

    static func goalReelMetadata(clip: MatchClip, match: Match, options: GoalReelRequest, req: Request) async throws -> GoalReelMetadata? {
        let matchID = try match.requireID()
        let cropPosition = options.layout == .fill ? min(100, max(0, options.cropPosition ?? 50)) : 50
        let recording: VeoRecording?
        if let recordingID = clip.veoRecordingID {
            recording = try await VeoRecording.find(recordingID, on: req.db)
        } else {
            recording = try await VeoRecording.query(on: req.db).filter(\.$matchID == matchID).first()
        }
        let clipURL = clip.videoURL.flatMap { $0.isEmpty ? nil : $0 }
        let recordingURL = recording?.videoURL.flatMap { $0.isEmpty ? nil : $0 }
        let duration = clip.endSecond - clip.startSecond
        guard clipURL != nil || (recordingURL != nil && duration > 0) else { return nil }

        let linkedEvent = recording.flatMap { VeoClipSync.event(for: clip, in: $0.events) }
        let side = clip.team ?? linkedEvent?.team
        let playerID = clip.playerID ?? linkedEvent?.playerId
        let homeRoster = match.homeBlanket?.players ?? []
        let awayRoster = match.awayBlanket?.players ?? []
        let roster = side == .home ? homeRoster : side == .away ? awayRoster : []
        let player = playerID.flatMap { id in (homeRoster + awayRoster).first { $0.id == id } }
            ?? clip.jerseyNumber.flatMap { number in roster.first { $0.number == number } }
        let playerSide: MatchAssignment? = player.map { member in
            homeRoster.contains { $0.id == member.id } ? .home : .away
        } ?? side
        let home = GoalReelMetadata.TeamInfo(name: match.homeBlanket?.name ?? match.homeTeam.teamName,
                                            logo: match.homeBlanket?.logo ?? match.homeTeam.logo)
        let away = GoalReelMetadata.TeamInfo(name: match.awayBlanket?.name ?? match.awayTeam.teamName,
                                            logo: match.awayBlanket?.logo ?? match.awayTeam.logo)
        let score = clip.scoreAfter ?? linkedEvent?.scoreAfter
        let ownGoal = clip.ownGoal ?? linkedEvent?.ownGoal ?? false
        let previousGoals = try await MatchClip.query(on: req.db).filter(\.$matchID == matchID)
            .filter(\.$type == "goal").filter(\.$eventSecond < clip.eventSecond)
            .sort(\.$eventSecond, .descending).limit(5).all()
        let previousScore = previousGoals.compactMap(\.scoreAfter).first
        let before = score.flatMap { GoalReelMetadata.scoreBefore(after: $0, previous: previousScore, side: side, ownGoal: ownGoal) }
        let minute = clip.minute ?? linkedEvent?.refereeMinute ?? linkedEvent?.minute ?? recording.flatMap {
            VeoEventLinker.minute(of: linkedEvent ?? VeoEvent(type: "goal", videoSecond: clip.eventSecond), starts: VeoEventLinker.periodStarts($0))
        }
        let offset = clip.eventSecond - clip.startSecond
        return GoalReelMetadata(clipURL: clipURL, recordingURL: recordingURL, startSecond: max(0, clip.startSecond),
                                        duration: duration, goalOffset: offset.isFinite ? offset : nil,
                                        scoreBefore: before, scoreAfter: score ?? match.score, scoreIsFinal: score == nil,
                                        home: home, away: away, playerName: player?.name ?? clip.playerName ?? linkedEvent?.playerName,
                                        playerImage: player?.image, teamName: playerSide == .home ? home.name : playerSide == .away ? away.name : nil,
                                        minute: minute, ownGoal: ownGoal, layout: options.layout ?? .wide, cropPosition: cropPosition,
                                        language: options.language == "en" ? "en" : "de")
    }

    static func reelPending() -> Response {
        var headers = HTTPHeaders()
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        headers.replaceOrAdd(name: "Retry-After", value: "3")
        return Response(status: .accepted, headers: headers)
    }

    static func reelResponse(_ bytes: Data, filename: String) -> Response {
        var headers = HTTPHeaders()
        headers.replaceOrAdd(name: .contentType, value: "video/mp4")
        headers.replaceOrAdd(name: .contentDisposition, value: "attachment; filename=\(filename)")
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return Response(status: .ok, headers: headers, body: .init(data: bytes))
    }
}


extension VeoSyncController {
    func renderSummaryJob(req: Request) async throws -> Response {
        let jobID = try req.parameters.require("jobId", as: UUID.self)
        guard let job = try await VeoSyncJob.find(jobID, on: req.db), job.kind == "summary", job.status == "running" else {
            throw Abort(.notFound)
        }
        let key = "summary-job-\(jobID)"
        if let status = try GoalReelExporter.existingJob(key: key) {
            switch status {
            case .pending: return ClientController.reelPending()
            case .ready(let bytes): return ClientController.reelResponse(bytes, filename: "oekfb-match-highlights.mp4")
            }
        }
        guard let match = try await Match.query(on: req.db).filter(\.$id == job.matchID).with(\.$homeTeam).with(\.$awayTeam).first() else { throw Abort(.notFound) }
        let options = GoalReelRequest(layout: .wide, language: "de", asynchronous: true, cropPosition: 50)
        let clips = try await MatchClip.query(on: req.db).filter(\.$matchID == job.matchID).filter(\.$type == "goal").sort(\.$eventSecond).all()
        var goals: [GoalReelMetadata] = []
        for clip in clips {
            if let metadata = try await ClientController.goalReelMetadata(clip: clip, match: match, options: options, req: req) { goals.append(metadata) }
        }
        guard !goals.isEmpty else { throw Abort(.notFound) }
        let timeout = Double(max(300, goals.count * 95))
        guard let bytes = try GoalReelExporter.poll(MatchHighlightsReelMetadata(clips: goals), key: key, timeout: timeout, logger: req.logger) else { return ClientController.reelPending() }
        return ClientController.reelResponse(bytes, filename: "oekfb-match-highlights.mp4")
    }
}
