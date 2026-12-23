import Vapor
import Fluent
import FluentMongoDriver
import MongoKitten

/// Private team group chat, isolated from the federation's existing conversations.
enum TeamChat {
    static let messages = "team_chat_messages"
    static let presence = "team_chat_members"
    static let files = "team_chat_files"
    static let votes = "team_chat_votes"
    static var enabled: Bool { Environment.get("TEAM_CHAT_ENABLED")?.lowercased() == "true" }

    struct Member { let team: UUID; let user: String; let name: String; let image: String? }
    struct Entry: Content {
        let _id: String; let team: String; let sender: String; let name: String; let image: String?
        let text: String; let options: [String]?; let created: Date
        var attachment: Media? = nil
    }
    struct Presence: Codable { let user: String; let name: String; let readAt: Date?; let typingUntil: Date?; let onlineUntil: Date? }
    struct Vote: Codable { let message: String; let user: String; let option: Int }
    struct MessageView: Content {
        let id: String; let sender: String; let name: String; let image: String?; let text: String; let created: Date
        let options: [String]?; let counts: [Int]?; let selected: Int?; let readBy: [String]
        let attachment: Media?
    }
    struct Snapshot: Content { let me: String; let messages: [MessageView]; let typing: [String]; let unread: Int; let hasOlder: Bool; let online: Int; let teamName: String; let teamLogo: String }
    struct Status: Content { let enabled: Bool; let unread: Int }
    struct Media: Content { let id: String; let name: String; let type: String; let size: Int }
    struct Upload: Content { let name: String; let type: String; let base64: String }
    struct Participant: Content { let id: String; let name: String; let image: String?; let online: Bool; let management: Bool }
    struct Details: Content { let name: String; let logo: String; let members: [Participant]; let media: [Media]; let hasMoreMedia: Bool }
    struct FileData: Content { let base64: String }
    struct Send: Content { let id: UUID; let text: String; let options: [String]?; var attachment: Upload? = nil }
    struct Read: Content { let message: String }
    struct Typing: Content { let typing: Bool }
    struct Ballot: Content { let option: Int }

    static func register(_ protected: RoutesBuilder) {
        let group = protected.grouped("team-chat", ":teamId")
        group.get("status", use: status)
        group.get(use: snapshot)
        group.get("details", use: details)
        group.get("media", ":file", use: mediaFile)
        group.on(.POST, "messages", body: .collect(maxSize: "8mb"), use: send)
        group.post("read", use: read)
        group.post("typing", use: typing)
        group.post("poll", ":message", "vote", use: vote)
    }
    static func member(_ req: Request, requireEnabled: Bool = true) async throws -> Member {
        let teamID = try req.parameters.require("teamId", as: UUID.self)
        let user = try req.auth.require(User.self)
        let uid = try user.requireID().uuidString
        if requireEnabled && !enabled { throw Abort(.serviceUnavailable, reason: "Teamchat ist noch nicht freigeschaltet.") }
        if user.type == .player {
            let (_, player) = try await PlayerAccounts.owner(req)
            guard !player.isFrozen, player.$team.id == teamID else { throw Abort(.forbidden) }
            return Member(team: teamID, user: uid, name: player.name, image: player.image)
        }
        guard user.type == .team, let team = try await Team.find(teamID, on: req.db), team.$user.id == user.id else { throw Abort(.forbidden) }
        return Member(team: teamID, user: uid, name: team.teamName, image: team.logo)
    }
    static func store(_ req: Request) -> DisciplineService { DisciplineService(db: req.db) }
    static func scope(_ member: Member) -> Document { ["team": member.team.uuidString] }
    static func key(_ member: Member) -> String { "\(member.team.uuidString):\(member.user)" }
    static func unread(_ m: Member, req: Request) async throws -> Int {
        let store = store(req)
        let row = try await store.collection(presence).findOne(["_id": key(m)]).get()
        let last = row?["readAt"] as? Date ?? .distantPast
        let query: Document = ["team": m.team.uuidString, "sender": ["$ne": m.user] as Document, "created": ["$gt": last] as Document]
        return try await store.collection(messages).count(query).get()
    }
    @Sendable static func status(_ req: Request) async throws -> Status {
        let m = try await member(req, requireEnabled: false)
        return try await Status(enabled: enabled, unread: enabled ? unread(m, req: req) : 0)
    }
    @Sendable static func snapshot(_ req: Request) async throws -> Snapshot {
        let m = try await member(req)
        let store = store(req)
        try await updatePresence(m, req: req, changes: ["$set": ["onlineUntil": Date().addingTimeInterval(12)] as Document])
        var filter = scope(m)
        if let before = req.query[String.self, at: "before"], let entry = try await store.collection(messages).findOne(["_id": before, "team": m.team.uuidString]).get(), let date = entry["created"] as? Date {
            filter["$or"] = [["created": ["$lt": date] as Document] as Document, ["created": date, "_id": ["$lt": before] as Document] as Document] as Document
        }
        let entries = try await store.collection(messages).find(filter, as: Entry.self).sort(["created": -1, "_id": -1]).limit(101).allResults().get()
        let page = Array(entries.prefix(100).reversed())
        let members = try await store.collection(presence).find(scope(m), as: Presence.self).allResults().get()
        let participants = try await participants(m, req: req, presenceRows: members)
        let current = Set(participants.map(\.id))
        let active = members.filter { current.contains($0.user) }
        guard let team = try await Team.find(m.team, on: req.db) else { throw Abort(.notFound) }
        let ballots = try await store.collection(votes).find(["team": m.team.uuidString, "message": ["$in": page.filter { $0.options != nil }.map(\._id)] as Document], as: Vote.self).allResults().get()
        let rows = page.map { entry -> MessageView in
            let votes = ballots.filter { $0.message == entry._id }
            return MessageView(id: entry._id, sender: entry.sender, name: entry.name, image: entry.image, text: entry.text, created: entry.created,
                options: entry.options, counts: entry.options.map { options in options.indices.map { index in votes.filter { $0.option == index }.count } },
                selected: votes.first { $0.user == m.user }?.option,
                readBy: active.filter { $0.user != entry.sender && ($0.readAt ?? .distantPast) >= entry.created }.map { $0.name }, attachment: entry.attachment)
        }
        return try await Snapshot(me: m.user, messages: rows, typing: active.filter { $0.user != m.user && ($0.typingUntil ?? .distantPast) > Date() }.map { $0.name }, unread: unread(m, req: req), hasOlder: entries.count > 100, online: participants.filter(\.online).count, teamName: team.teamName, teamLogo: team.logo)
    }
    @Sendable static func send(_ req: Request) async throws -> HTTPStatus {
        let m = try await member(req); let input = try req.content.decode(Send.self)
        let text = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = input.options?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard (!text.isEmpty || input.attachment != nil), text.count <= 4000, options.map({ (2...8).contains($0.count) && Set($0).count == $0.count && $0.allSatisfy { (1...120).contains($0.count) } }) ?? true else { throw Abort(.badRequest) }
        let id = "\(m.team.uuidString):\(m.user):\(input.id.uuidString)"
        var entry = Entry(_id: id, team: m.team.uuidString, sender: m.user, name: m.name, image: m.image, text: text, options: options, created: Date())
        if let upload = input.attachment {
            let allowed = ["image/jpeg", "image/png", "image/webp", "image/gif", "video/mp4", "video/quicktime", "application/pdf"]
            guard input.options == nil, upload.name.count <= 180, !upload.name.isEmpty, allowed.contains(upload.type),
                  let bytes = Data(base64Encoded: upload.base64), !bytes.isEmpty, bytes.count <= 5 * 1024 * 1024 else { throw Abort(.badRequest, reason: "Datei nicht unterstützt oder größer als 5 MB.") }
            entry.attachment = Media(id: id, name: upload.name, type: upload.type, size: bytes.count)
            let file = try await store(req).collection(files).upsert(["$setOnInsert": ["team": m.team.uuidString, "base64": upload.base64] as Document], where: ["_id": id]).get()
            try MongoCommentaryStore.check(file)
        }
        let result = try await store(req).collection(messages).upsert(["$setOnInsert": try BSONEncoder().encode(entry)], where: ["_id": id]).get()
        try MongoCommentaryStore.check(result)
        return .noContent
    }
    static func participants(_ m: Member, req: Request, presenceRows: [Presence]) async throws -> [Participant] {
        let roster = try await Player.query(on: req.db).filter(\.$team.$id == m.team).filter(\.$frozenHistoryTargetID == nil).all()
        let links = try await store(req).collection(PlayerAccounts.links).find(["_id": ["$in": roster.compactMap { $0.id?.uuidString }] as Document]).allResults().get()
        let users = try await User.query(on: req.db).filter(\.$id ~~ links.compactMap { ($0["userId"] as? String).flatMap(UUID.init(uuidString:)) }).filter(\.$type == .player).all()
        let activated = Set(users.compactMap { $0.id?.uuidString })
        let online = Set(presenceRows.filter { ($0.onlineUntil ?? .distantPast) > Date() }.map(\.user))
        var result: [Participant] = []
        for player in roster {
            guard let id = player.id?.uuidString, let link = links.first(where: { $0["_id"] as? String == id }), let uid = link["userId"] as? String, activated.contains(uid) else { continue }
            result.append(Participant(id: uid, name: player.name, image: player.image, online: online.contains(uid), management: false))
        }
        if let team = try await Team.find(m.team, on: req.db), let owner = team.$user.id, try await User.find(owner, on: req.db) != nil {
            result.append(Participant(id: owner.uuidString, name: team.teamName, image: team.logo, online: online.contains(owner.uuidString), management: true))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    @Sendable static func details(_ req: Request) async throws -> Details {
        let m = try await member(req)
        guard let team = try await Team.find(m.team, on: req.db) else { throw Abort(.notFound) }
        try await updatePresence(m, req: req, changes: ["$set": ["onlineUntil": Date().addingTimeInterval(12)] as Document])
        let rows = try await store(req).collection(presence).find(scope(m), as: Presence.self).allResults().get()
        var filter: Document = ["team": m.team.uuidString, "attachment": ["$ne": Null()] as Document]
        if let before = req.query[String.self, at: "before"], let entry = try await store(req).collection(messages).findOne(["_id": before, "team": m.team.uuidString]).get(), let date = entry["created"] as? Date {
            filter["$or"] = [["created": ["$lt": date] as Document] as Document, ["created": date, "_id": ["$lt": before] as Document] as Document] as Document
        }
        let entries = try await store(req).collection(messages).find(filter, as: Entry.self).sort(["created": -1, "_id": -1]).limit(101).allResults().get()
        return try await Details(name: team.teamName, logo: team.logo, members: participants(m, req: req, presenceRows: rows), media: entries.prefix(100).compactMap(\.attachment), hasMoreMedia: entries.count > 100)
    }
    @Sendable static func mediaFile(_ req: Request) async throws -> FileData {
        let m = try await member(req); let id = try req.parameters.require("file")
        guard let entry = try await store(req).collection(messages).findOne(["_id": id, "team": m.team.uuidString]).get(), try BSONDecoder().decode(Entry.self, from: entry).attachment != nil,
              let raw = try await store(req).collection(files).findOne(["_id": id, "team": m.team.uuidString]).get(), let base64 = raw["base64"] as? String else { throw Abort(.notFound) }
        return FileData(base64: base64)
    }
    static func updatePresence(_ m: Member, req: Request, changes: Document) async throws {
        var update = changes
        update["$setOnInsert"] = ["team": m.team.uuidString, "user": m.user, "name": m.name] as Document
        let result = try await store(req).collection(presence).upsert(update, where: ["_id": key(m)]).get()
        try MongoCommentaryStore.check(result)
    }
    @Sendable static func read(_ req: Request) async throws -> HTTPStatus {
        let m = try await member(req); let input = try req.content.decode(Read.self)
        guard let entry = try await store(req).collection(messages).findOne(["_id": input.message, "team": m.team.uuidString]).get(), let created = entry["created"] as? Date else { throw Abort(.notFound) }
        try await updatePresence(m, req: req, changes: ["$max": ["readAt": created] as Document]); return .noContent
    }
    @Sendable static func typing(_ req: Request) async throws -> HTTPStatus {
        let m = try await member(req); let input = try req.content.decode(Typing.self)
        try await updatePresence(m, req: req, changes: ["$set": ["typingUntil": input.typing ? Date().addingTimeInterval(6) : Date()] as Document]); return .noContent
    }
    @Sendable static func vote(_ req: Request) async throws -> HTTPStatus {
        let m = try await member(req); let input = try req.content.decode(Ballot.self); let id = try req.parameters.require("message")
        guard let raw = try await store(req).collection(messages).findOne(["_id": id, "team": m.team.uuidString]).get(), let options = try BSONDecoder().decode(Entry.self, from: raw).options, options.indices.contains(input.option) else { throw Abort(.badRequest) }
        let result = try await store(req).collection(votes).upsert(["$set": ["option": input.option] as Document, "$setOnInsert": ["team": m.team.uuidString, "message": id, "user": m.user] as Document], where: ["_id": "\(id):\(m.user)"]).get()
        try MongoCommentaryStore.check(result); return .noContent
    }
}

struct TeamChatIndexes: AsyncMigration {
    func prepare(on db: Database) async throws {
        let store = DisciplineService(db: db)
        try await store.collection(TeamChat.messages).createIndex(named: "team_chat_date", keys: ["team": 1, "created": -1, "_id": -1]).get()
        try await store.collection(TeamChat.presence).createIndex(named: "team_chat_presence", keys: ["team": 1]).get()
        try await store.collection(TeamChat.votes).createIndex(named: "team_chat_votes", keys: ["team": 1, "message": 1]).get()
    }
    func revert(on db: Database) async throws {}
}
