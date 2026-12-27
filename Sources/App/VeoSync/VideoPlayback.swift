import Crypto
import FluentMongoDriver
import MongoKitten
import Vapor

// Stored on the media itself. Never included in the public video DTOs.
struct PlaybackCounters: Codable {
    var viewCount: Int?
    var uniqueViewers: Int?
    var repeatPlays: Int?
    var anonymousPlays: Int?
    var homepage: Int?
    var pulse: Int?
    var app: Int?
}

struct AdminVideoPlayback: Content {
    let id: UUID
    let kind: String
    let label: String
    let viewCount: Int
    let uniqueViewers: Int
    let repeatPlays: Int
    let anonymousPlays: Int
    let homepage: Int
    let pulse: Int
    let app: Int

    init(_ id: UUID, _ kind: VideoPlayback.Kind, _ label: String, _ counters: PlaybackCounters?) {
        self.id = id
        self.kind = kind.rawValue
        self.label = label
        viewCount = counters?.viewCount ?? 0
        uniqueViewers = counters?.uniqueViewers ?? 0
        repeatPlays = counters?.repeatPlays ?? 0
        anonymousPlays = counters?.anonymousPlays ?? 0
        homepage = counters?.homepage ?? 0
        pulse = counters?.pulse ?? 0
        app = counters?.app ?? 0
    }
}

enum VideoPlayback {
    enum Source: String { case homepage, pulse, app }
    enum Kind: String { case clip, recording, summary, match, detail }
    enum Audience: String { case uniqueViewers, repeatPlays, anonymousPlays }
    struct Input: Content { let viewerId: UUID? }
    struct MatchCounters: Decodable {
        let summaryPlayback: PlaybackCounters?
        let matchPlayback: PlaybackCounters?
    }

    static func viewerKey(kind: Kind, id: UUID, viewer: UUID) -> String {
        SHA256.hash(data: Data("\(kind.rawValue):\(id):\(viewer)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func increments(prefix: String, source: Source, audience: Audience) -> Document {
        ["\(prefix).viewCount": 1, "\(prefix).\(source.rawValue)": 1, "\(prefix).\(audience.rawValue)": 1]
    }

    static func record(_ req: Request, source: Source) async throws -> HTTPStatus {
        guard let kind = req.parameters.get("kind").flatMap(Kind.init(rawValue:)), kind != .detail else { throw Abort(.badRequest) }
        let id = try req.parameters.require("videoId", as: UUID.self)
        return try await increment(req, kind: kind, id: id, source: source)
    }

    static func openMatch(_ req: Request, source: Source) async throws -> HTTPStatus {
        let id = try req.parameters.require("matchId", as: UUID.self)
        return try await increment(req, kind: .detail, id: id, source: source)
    }

    @Sendable static func matchViews(_ req: Request) async throws -> AdminVideoPlayback {
        struct Row: Decodable { let detailViews: PlaybackCounters? }
        let id = try req.parameters.require("id", as: UUID.self)
        guard let db = req.db as? MongoDatabaseRepresentable,
              let key = try BSONEncoder().encodePrimitive(id) else { throw Abort(.serviceUnavailable) }
        guard let row = try await db.raw[Match.schema].find(["_id": key])
            .project(["detailViews": 1]).decode(Row.self).firstResult().get() else { throw Abort(.notFound) }
        return .init(id, .detail, "Spielaufrufe", row.detailViews)
    }

    private static func increment(_ req: Request, kind: Kind, id: UUID, source: Source) async throws -> HTTPStatus {
        let input = try req.content.decode(Input.self)
        guard let db = req.db as? MongoDatabaseRepresentable,
              let key = try BSONEncoder().encodePrimitive(id) else { throw Abort(.serviceUnavailable) }

        let schema: String
        let prefix: String
        var filter: Document = ["_id": key]
        switch kind {
        case .detail:
            schema = Match.schema
            prefix = "detailViews"
        case .clip:
            schema = MatchClip.schema
            prefix = "playback"
        case .recording:
            schema = VeoRecording.schema
            prefix = "playback"
            filter["video_url"] = ["$gt": ""] as Document
        case .summary:
            schema = Match.schema
            prefix = "summaryPlayback"
            filter["highlight_summary_video_url"] = ["$gt": ""] as Document
        case .match:
            schema = Match.schema
            prefix = "matchPlayback"
            filter["details.videoURL"] = ["$gt": ""] as Document
        }
        let videos = db.raw[schema]
        var audience = Audience.anonymousPlays
        if let viewer = input.viewerId {
            // Validate before allocating a viewer row. A single atomic upsert
            // distinguishes concurrent first plays from subsequent plays.
            guard try await videos.find(filter).project(["_id": 1]).firstResult().get() != nil else { throw Abort(.notFound) }
            let receipt = viewerKey(kind: kind, id: id, viewer: viewer)
            let result = try await db.raw["video_viewers"].upsert(["$inc": ["plays": 1] as Document],
                where: ["_id": receipt]).get()
            guard result.ok == 1, result.writeConcernError == nil, (result.writeErrors ?? []).isEmpty else { throw result }
            audience = result.upserted?.isEmpty == false ? .uniqueViewers : .repeatPlays
        }
        let result = try await videos.updateOne(where: filter, to: [
            "$inc": increments(prefix: prefix, source: source, audience: audience)
        ]).get()
        guard result.ok == 1, result.writeConcernError == nil, (result.writeErrors ?? []).isEmpty else { throw result }
        guard result.updatedCount == 1 else { throw Abort(.notFound) }
        return .noContent
    }

    static func breakdown(_ req: Request, match: Match?, recording: VeoRecording?, clips: [MatchClip]) async throws -> [AdminVideoPlayback] {
        var rows: [AdminVideoPlayback] = []
        if let recording, let id = recording.id, recording.videoURL != nil {
            rows.append(.init(id, .recording, "Ganzes Spiel", recording.playback))
        }
        if let match, let id = match.id, match.highlightSummaryVideoURL != nil || match.details.videoURL != nil,
           let db = req.db as? MongoDatabaseRepresentable, let key = try BSONEncoder().encodePrimitive(id) {
            let counts = try await db.raw[Match.schema].find(["_id": key])
                .project(["summaryPlayback": 1, "matchPlayback": 1]).decode(MatchCounters.self).firstResult().get()
            if match.highlightSummaryVideoURL != nil { rows.append(.init(id, .summary, "Zusammenfassung", counts?.summaryPlayback)) }
            if match.details.videoURL != nil { rows.append(.init(id, .match, "Spielvideo", counts?.matchPlayback)) }
        }
        for clip in clips {
            guard let id = clip.id else { continue }
            let time = clip.minute.map { "\($0)′" } ?? String(format: "%d:%02d", Int(clip.eventSecond) / 60, Int(clip.eventSecond) % 60)
            rows.append(.init(id, .clip, "\(time) · \(clip.type) · \(clip.playerName ?? clip.team?.rawValue ?? "–")", clip.playback))
        }
        return rows
    }
}
