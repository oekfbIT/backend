import Vapor
import Fluent
import FluentMongoDriver
import MongoKitten

/// Private team group chat, isolated from the federation's existing conversations.
enum TeamChat {
    static let messages = "team_chat_messages"
    static let presence = "team_chat_members"
    static let files = "team_chat_files"
    static let reactions = "team_chat_reactions"
    static let votes = "team_chat_votes"
    static var enabled: Bool { Environment.get("TEAM_CHAT_ENABLED")?.lowercased() == "true" }

    struct Member {
        let team: UUID
        let user: String
        let name: String
        let image: String?
        var joinedAt: Date?
    }
    struct Share: Content {
        enum Kind: String, Codable { case news, match, player, team, league, highlight }
        let kind: Kind
        let id: String
        let detail: String?
        let image: String?

        func messageID(for member: Member) -> String {
            let item = UUID(uuidString: id)?.uuidString ?? id
            return "\(TeamChat.key(member)):share:\(kind.rawValue):\(item)"
        }

        func validate() throws {
            guard (1...128).contains(id.utf8.count),
                  id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
                  (detail?.utf8.count ?? 0) <= 1024 else { throw Abort(.badRequest) }
            if let image {
                guard image.utf8.count <= 2048, let url = URL(string: image),
                      url.scheme == "https", url.host != nil, url.user == nil else { throw Abort(.badRequest) }
            }
        }
    }
    struct Entry: Content {
        let _id: String; let team: String; let sender: String; let name: String; let image: String?
        let text: String; var options: [String]?; let created: Date
        var poll: PollSettings? = nil
        var attachment: Media? = nil
        var audience: [String]? = nil
        var replyTo: String? = nil
        var appointment: Appointment? = nil
        var attendees: [String]? = nil
        var share: Share? = nil
    }
    struct Presence: Codable { let user: String; let name: String; let readAt: Date?; let typingUntil: Date?; let onlineUntil: Date? }
    struct Vote: Codable { let message: String; let user: String; let option: Int?; let choices: [Int]?
        var selections: [Int] { choices ?? option.map { [$0] } ?? [] }
    }
    struct Reaction: Codable { let message: String; let user: String }
    struct Like: Content { let liked: Bool }
    struct Quote: Content {
        let id: String; let sender: String; let name: String; let text: String
        init(_ entry: Entry) {
            id = entry._id; sender = entry.sender; name = entry.name
            text = String((entry.text.isEmpty ? entry.attachment?.name ?? "" : entry.text).prefix(240))
        }
    }
    struct MessageView: Content {
        let senderIsPlayer: Bool
        let id: String; let sender: String; let name: String; let image: String?; let text: String; let created: Date
        let options: [String]?; let counts: [Int]?; let selected: Int?; let readBy: [String]
        let attachment: Media?
        let readByEveryone: Bool
        let poll: PollSettings?
        let selections: [Int]
        let voterNames: [[String]]?
        let voters: [[Participant]]?
        let liked: Bool
        let reply: Quote?
        let appointment: Appointment?
        let attendees: [Participant]?
        let likedBy: [String]
        var share: Share? = nil
    }
    struct Snapshot: Content { let me: String; let messages: [MessageView]; let typing: [String]; let unread: Int; let hasOlder: Bool; let online: Int; let teamName: String; let teamLogo: String }
    struct Status: Content { let enabled: Bool; let unread: Int; var sent: Bool? = nil; var destination: String? = nil }
    struct Media: Content { let id: String; let name: String; let type: String; let size: Int }
    struct Upload: Content { let name: String; let type: String; let base64: String }
    struct Participant: Content { let id: String; let name: String; let image: String?; let online: Bool; let management: Bool }
    struct Details: Content { let name: String; let logo: String; let members: [Participant]; let media: [Media]; let hasMoreMedia: Bool }
    struct FileData: Content { let base64: String }
    struct PollSettings: Content {
        let multiple: Bool
        let allowOptions: Bool
        let hideNames: Bool
        let endsAt: Date?
    }
    struct Appointment: Content {
        let startsAt: Date
        let endsAt: Date
        let location: String?
        let notes: String?
        let reminderMinutes: Int?
    }
    struct ScheduledAppointment: Content {
        let id: String
        let text: String
        let created: Date
        let appointment: Appointment
    }
    struct CalendarAppointment: Content {
        let event: ScheduledAppointment
        let joined: Bool
        let attendeeCount: Int
    }
    struct AppointmentDetails: Content {
        let event: ScheduledAppointment
        let me: String
        let attendees: [Participant]
    }
    struct RSVP: Content { let attending: Bool }
    struct AddOption: Content { let text: String }
    struct Send: Content { let id: UUID; let text: String; let options: [String]?; var attachment: Upload? = nil; var poll: PollSettings? = nil; var replyTo: String? = nil; var appointment: Appointment? = nil; var share: Share? = nil }
    struct Read: Content { let message: String }
    struct Typing: Content { let typing: Bool }
    struct Ballot: Content { let option: Int; var selected: Bool? = nil }

    static func register(_ protected: RoutesBuilder) {
        protected.get("account", "sounds", use: readSounds)
        protected.post("account", "sounds", use: saveSounds)
        protected.post("team-chat", "device", use: registerPush)
        let group = protected.grouped("team-chat", ":teamId")
        group.get("status", use: status)
        group.get("roster", use: roster)
        group.get(use: snapshot)
        group.get("details", use: details)
        group.get("calendar", use: calendar)
        group.get("appointments", use: joinedAppointments)
        group.get("appointments", ":message", use: appointmentDetails)
        group.get("next-match", use: nextMatch)
        group.delete("next-match", ":id", "join", use: leaveNextMatch)
        group.post("next-match", ":id", "join", use: joinNextMatch)
        group.get("lineup-settings", use: lineupSettings)
        group.put("lineup-settings", use: updateLineupSettings)
        group.get("media", ":file", use: mediaFile)
        group.on(.POST, "messages", body: .collect(maxSize: "8mb"), use: send)
        group.post("read", use: read)
        group.post("typing", use: typing)
        group.post("poll", ":message", "vote", use: vote)
        group.post("poll", ":message", "options", use: addOption)
        group.post("messages", ":message", "like", use: like)
        group.post("messages", ":message", "rsvp", use: rsvp)
    }
    static func member(_ req: Request, requireEnabled: Bool = true, competition: Bool = false) async throws -> Member {
        let teamID = try req.parameters.require("teamId", as: UUID.self)
        let user = try req.auth.require(User.self)
        let uid = try user.requireID().uuidString
        if requireEnabled && !enabled { throw Abort(.serviceUnavailable, reason: "Teamchat ist noch nicht freigeschaltet.") }
        if user.type == .player {
            let player = try await PlayerAccounts.teamPlayer(req, teamID: teamID)
            guard !player.isFrozen, player.$team.id == teamID else { throw Abort(.forbidden) }
            if !competition { return try await sharedPlayerMember(player, teamID: teamID, userID: uid, req: req) }
            return try await playerMember(player, teamID: teamID, userID: uid, on: req.db)
        }
        guard user.type == .team, let team = try await Team.find(teamID, on: req.db), team.$user.id == user.id else { throw Abort(.forbidden) }
        let profile = competition ? team : try await ClubMembership.primary(team, on: req.db)
        return try Member(team: profile.requireID(), user: uid, name: profile.teamName, image: profile.logo)
    }
    static func sharedPlayerMember(_ player: Player, teamID: UUID, userID: String, req: Request) async throws -> Member {
        guard let entry = try await Team.find(teamID, on: req.db) else { throw Abort(.forbidden) }
        let root = try await ClubMembership.primary(entry, on: req.db)
        let primary = root.id == teamID ? player : try await PlayerAccounts.teamPlayer(req, teamID: root.requireID())
        return try await playerMember(primary, teamID: root.requireID(), userID: userID, on: req.db)
    }

    static func playerMember(_ player: Player, teamID: UUID, userID: String, on db: Database) async throws -> Member {
        let joinedAt: Date?
        if let recorded = player.teamJoinedAt {
            joinedAt = recorded
        } else {
            // Transfers completed before the player document recorded the join date.
            let transfer = try await Transfer.query(on: db)
                .filter(\.$player == player.requireID())
                .filter(\.$team == teamID)
                .filter(\.$status == .angenommen)
                .filter(\.$completedAt != nil)
                .sort(\.$completedAt, .descending)
                .first()
            joinedAt = transfer?.completedAt
        }
        return Member(team: teamID, user: userID, name: player.name, image: player.image, joinedAt: joinedAt)
    }

    struct RosterPlayer: Content {
        let id: UUID
        let name: String
        let image: String?
        let position: String
        let bank: Bool
    }

    @Sendable static func roster(_ req: Request) async throws -> [RosterPlayer] {
        let access = try await member(req, requireEnabled: false, competition: true)
        let players = try await Player.query(on: req.db)
            .filter(\.$team.$id == access.team)
            .filter(\.$frozenHistoryTargetID == nil)
            .sort(\.$name)
            .all()
        return try players.map { player in
            RosterPlayer(id: try player.requireID(), name: player.name, image: player.image,
                position: player.position, bank: player.bank == true)
        }
    }

    static func store(_ req: Request) -> DisciplineService { DisciplineService(db: req.db) }
    static func scope(_ member: Member) -> Document { ["team": member.team.uuidString] }
    static func visibleMessages(_ member: Member, id: String? = nil, sinceJoining: Bool = true) -> Document {
        var query = scope(member)
        // Missing audience marks a legacy message, created before recipient tracking.
        query["audience"] = ["$in": [member.user, Null()] as Document] as Document
        if sinceJoining, let joinedAt = member.joinedAt { query["created"] = ["$gt": joinedAt] as Document }
        if let id { query["_id"] = id }
        return query
    }
    static func key(_ member: Member) -> String { "\(member.team.uuidString):\(member.user)" }
    static func unread(_ m: Member, req: Request) async throws -> Int {
        let store = store(req)
        let row = try await store.collection(presence).findOne(["_id": key(m)]).get()
        let last = max(row?["readAt"] as? Date ?? .distantPast, m.joinedAt ?? .distantPast)
        var query = visibleMessages(m)
        query["sender"] = ["$ne": m.user] as Document
        query["created"] = ["$gt": last] as Document
        return try await store.collection(messages).count(query).get()
    }
    // Include messages posted before shares had deterministic IDs.
    static func alreadyShared(_ share: Share, by m: Member, req: Request) async throws -> Bool {
        let ids = UUID(uuidString: share.id).map { [$0.uuidString, $0.uuidString.lowercased()] } ?? [share.id]
        let filter: Document = ["team": m.team.uuidString, "sender": m.user,
            "share.kind": share.kind.rawValue, "share.id": ["$in": ids] as Document]
        return try await store(req).collection(messages).findOne(filter).get() != nil
    }
    @Sendable static func status(_ req: Request) async throws -> Status {
        let m = try await member(req, requireEnabled: false)
        if enabled, let kind = req.query[String.self, at: "kind"].flatMap(Share.Kind.init(rawValue:)),
           let id = req.query[String.self, at: "item"] {
            let share = Share(kind: kind, id: id, detail: nil, image: nil)
            try share.validate()
            return try await Status(enabled: true, unread: unread(m, req: req),
                                    sent: alreadyShared(share, by: m, req: req), destination: key(m))
        }
        return try await Status(enabled: enabled, unread: enabled ? unread(m, req: req) : 0)
    }
    @Sendable static func snapshot(_ req: Request) async throws -> Snapshot {
        let m = try await member(req)
        let store = store(req)
        try await updatePresence(m, req: req, changes: ["$set": ["onlineUntil": Date().addingTimeInterval(12)] as Document])
        var filter = visibleMessages(m)
        if let before = req.query[String.self, at: "before"], let entry = try await store.collection(messages).findOne(visibleMessages(m, id: before)).get(), let date = entry["created"] as? Date {
            filter["$or"] = [["created": ["$lt": date] as Document] as Document, ["created": date, "_id": ["$lt": before] as Document] as Document] as Document
        }
        let entries = try await store.collection(messages).find(filter, as: Entry.self).sort(["created": -1, "_id": -1]).limit(101).allResults().get()
        let page = Array(entries.prefix(100).reversed())
        let members = try await store.collection(presence).find(scope(m), as: Presence.self).allResults().get()
        let participants = try await participants(m, req: req, presenceRows: members)
        let playerIDs = Set(participants.filter { !$0.management }.map(\.id))
        let current = Set(participants.map(\.id))
        let active = members.filter { current.contains($0.user) }
        guard let team = try await Team.find(m.team, on: req.db) else { throw Abort(.notFound) }
        let ballots = try await store.collection(votes).find(["team": m.team.uuidString, "message": ["$in": page.filter { $0.options != nil }.map(\._id)] as Document], as: Vote.self).allResults().get()
        let likes = try await store.collection(reactions).find(["team": m.team.uuidString, "message": ["$in": page.map(\._id)] as Document], as: Reaction.self).allResults().get()
        let replyIDs = Set(page.compactMap(\.replyTo))
        var quotes: [String: Quote] = [:]
        if !replyIDs.isEmpty {
            var query = visibleMessages(m)
            query["_id"] = ["$in": Array(replyIDs)] as Document
            let originals = try await store.collection(messages).find(query, as: Entry.self).allResults().get()
            quotes = Dictionary(uniqueKeysWithValues: originals.map { ($0._id, Quote($0)) })
        }
        let rows = page.map { entry -> MessageView in
            let votes = ballots.filter { $0.message == entry._id }
            let recipients = Set((entry.audience ?? []).filter { $0 != entry.sender })
            let readers = Set(members.filter { ($0.readAt ?? .distantPast) >= entry.created }.map(\.user))
            let liked = Set(likes.filter { $0.message == entry._id }.map(\.user))
            // Polls created before settings were added default to visible voter names.
            let voters = entry.poll?.hideNames != true ? entry.options?.indices.map { index in
                let ids = Set(votes.filter { $0.selections.contains(index) }.map(\.user))
                return participants.filter { ids.contains($0.id) }
            } : nil
            return MessageView(senderIsPlayer: playerIDs.contains(entry.sender),
                id: entry._id, sender: entry.sender, name: entry.name, image: entry.image, text: entry.text, created: entry.created,
                options: entry.options, counts: entry.options.map { options in options.indices.map { index in votes.filter { $0.selections.contains(index) }.count } },
                selected: votes.first { $0.user == m.user }?.selections.first,
                readBy: (entry.audience == nil ? active : members).filter { $0.user != entry.sender && (entry.audience?.contains($0.user) ?? true) && ($0.readAt ?? .distantPast) >= entry.created }.map { $0.name }, attachment: entry.attachment, readByEveryone: !recipients.isEmpty && recipients.isSubset(of: readers), poll: entry.poll,
                selections: votes.first { $0.user == m.user }?.selections ?? [],
                voterNames: voters?.map { $0.map(\.name) }, voters: voters, liked: liked.contains(m.user), reply: entry.replyTo.flatMap { quotes[$0] },
                appointment: entry.appointment, attendees: entry.appointment.map { _ in
                    let attending = Set(entry.attendees ?? [])
                    return participants.filter { attending.contains($0.id) }
                }, likedBy: participants.filter { liked.contains($0.id) }.map(\.name), share: entry.share)
        }
        return try await Snapshot(me: m.user, messages: rows, typing: active.filter { $0.user != m.user && ($0.typingUntil ?? .distantPast) > Date() }.map { $0.name }, unread: unread(m, req: req), hasOlder: entries.count > 100, online: participants.filter(\.online).count, teamName: team.teamName, teamLogo: team.logo)
    }
    @Sendable static func send(_ req: Request) async throws -> HTTPStatus {
        let m = try await member(req); let input = try req.content.decode(Send.self)
        let text = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = input.options?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard (!text.isEmpty || input.attachment != nil), text.count <= 4000, options.map({ (2...8).contains($0.count) && Set($0).count == $0.count && $0.allSatisfy { (1...120).contains($0.count) } }) ?? true else { throw Abort(.badRequest) }
        let id = input.share?.messageID(for: m) ?? "\(m.team.uuidString):\(m.user):\(input.id.uuidString)"
        var entry = Entry(_id: id, team: m.team.uuidString, sender: m.user, name: m.name, image: m.image, text: text, options: options, created: Date())
        if let share = input.share {
            guard !text.isEmpty, text.count <= 300, options == nil, input.attachment == nil,
                  input.appointment == nil, input.poll == nil else { throw Abort(.badRequest) }
            try share.validate()
            if try await alreadyShared(share, by: m, req: req) { return .noContent }
            entry.share = share
        }
        if let appointment = input.appointment {
            let location = appointment.location?.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = appointment.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...120).contains(text.count), options == nil, input.poll == nil, input.attachment == nil,
                  appointment.endsAt > appointment.startsAt,
                  (location?.count ?? 0) <= 200, (notes?.count ?? 0) <= 1000,
                  appointment.reminderMinutes.map({ [15, 30, 60, 1440].contains($0) }) ?? true
            else { throw Abort(.badRequest, reason: "Ungültiger Termin.") }
            entry.appointment = Appointment(startsAt: appointment.startsAt, endsAt: appointment.endsAt,
                                            location: location, notes: notes, reminderMinutes: appointment.reminderMinutes)
        }
        var replyAuthor: String?
        if let replyTo = input.replyTo {
            guard replyTo != id, let original = try await store(req).collection(messages)
                .find(visibleMessages(m, id: replyTo), as: Entry.self).limit(1).allResults().get().first
            else { throw Abort(.notFound, reason: "Die ursprüngliche Nachricht ist nicht verfügbar.") }
            entry.replyTo = original._id
            replyAuthor = original.sender
        }
        if let poll = input.poll {
            guard options != nil, poll.endsAt.map({ $0 > Date() }) ?? true else { throw Abort(.badRequest, reason: "Ungültige Umfrageeinstellungen.") }
            entry.poll = poll
        }
        entry.audience = Array(Set(try await participants(m, req: req, presenceRows: []).map(\.id) + [m.user]))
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
        if result.upserted?.isEmpty == false {
            do { try await notify(entry, member: m, replyAuthor: replyAuthor, req: req) }
            catch { req.logger.warning("Teamchat push delivery failed") }
        }
        return .noContent
    }
    static func participants(_ m: Member, req: Request, presenceRows: [Presence]) async throws -> [Participant] {
        let roster = try await Player.query(on: req.db).filter(\.$team.$id == m.team).filter(\.$frozenHistoryTargetID == nil).all()
        let owners = try await PlayerAccounts.rosterAccounts(roster, on: req.db)
        let users = try await User.query(on: req.db).filter(\.$id ~~ Array(owners.values)).filter(\.$type == .player).all()
        let activated = Set(users.compactMap { $0.id?.uuidString })
        let online = Set(presenceRows.filter { ($0.onlineUntil ?? .distantPast) > Date() }.map(\.user))
        var result: [Participant] = []
        for player in roster {
            guard let id = player.id, let uid = owners[id]?.uuidString, activated.contains(uid) else { continue }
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
        var filter = visibleMessages(m)
        filter["attachment"] = ["$ne": Null()] as Document
        if let before = req.query[String.self, at: "before"], let entry = try await store(req).collection(messages).findOne(visibleMessages(m, id: before)).get(), let date = entry["created"] as? Date {
            filter["$or"] = [["created": ["$lt": date] as Document] as Document, ["created": date, "_id": ["$lt": before] as Document] as Document] as Document
        }
        let entries = try await store(req).collection(messages).find(filter, as: Entry.self).sort(["created": -1, "_id": -1]).limit(101).allResults().get()
        return try await Details(name: team.teamName, logo: team.logo, members: participants(m, req: req, presenceRows: rows), media: entries.prefix(100).compactMap(\.attachment), hasMoreMedia: entries.count > 100)
    }
    @Sendable static func mediaFile(_ req: Request) async throws -> FileData {
        let m = try await member(req); let id = try req.parameters.require("file")
        guard let entry = try await store(req).collection(messages).findOne(visibleMessages(m, id: id)).get(), try BSONDecoder().decode(Entry.self, from: entry).attachment != nil,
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
        guard let entry = try await store(req).collection(messages).findOne(visibleMessages(m, id: input.message)).get(), let created = entry["created"] as? Date else { throw Abort(.notFound) }
        try await updatePresence(m, req: req, changes: ["$max": ["readAt": created] as Document]); return .noContent
    }
    @Sendable static func typing(_ req: Request) async throws -> HTTPStatus {
        let m = try await member(req); let input = try req.content.decode(Typing.self)
        try await updatePresence(m, req: req, changes: ["$set": ["typingUntil": input.typing ? Date().addingTimeInterval(6) : Date()] as Document]); return .noContent
    }
    @Sendable static func vote(_ req: Request) async throws -> HTTPStatus {
        let m = try await member(req); let input = try req.content.decode(Ballot.self); let id = try req.parameters.require("message")
        guard let raw = try await store(req).collection(messages).findOne(visibleMessages(m, id: id)).get() else { throw Abort(.notFound) }
        let entry = try BSONDecoder().decode(Entry.self, from: raw)
        guard entry.options?.indices.contains(input.option) == true else { throw Abort(.badRequest) }
        try requireOpenPoll(entry)
        let filter: Document = ["_id": "\(id):\(m.user)"]
        let fields: Document = ["team": m.team.uuidString, "message": id, "user": m.user]
        let update: Document
        if entry.poll?.multiple == true {
            if input.selected == false {
                update = ["$pull": ["choices": input.option] as Document, "$setOnInsert": fields]
            } else {
                update = ["$addToSet": ["choices": input.option] as Document, "$setOnInsert": fields]
            }
        } else {
            let choices = input.selected == false ? [] : [input.option]
            update = ["$set": ["choices": choices] as Document, "$unset": ["option": 1] as Document, "$setOnInsert": fields]
        }
        let result = try await store(req).collection(votes).upsert(update, where: filter).get()
        try MongoCommentaryStore.check(result)
        return .noContent
    }
    @Sendable static func calendar(_ req: Request) async throws -> [CalendarAppointment] {
        let member = try await member(req)
        var filter = visibleMessages(member, sinceJoining: false)
        filter["appointment.startsAt"] = ["$exists": true] as Document
        let entries = try await store(req).collection(messages).find(filter, as: Entry.self)
            .sort(["appointment.startsAt": 1, "_id": 1]).allResults().get()
        return entries.compactMap { entry in
            guard let appointment = entry.appointment else { return nil }
            let attendees = entry.attendees ?? []
            return CalendarAppointment(
                event: ScheduledAppointment(id: entry._id, text: entry.text, created: entry.created, appointment: appointment),
                joined: attendees.contains(member.user), attendeeCount: attendees.count
            )
        }
    }

    @Sendable static func joinedAppointments(_ req: Request) async throws -> [ScheduledAppointment] {
        let member = try await member(req)
        var filter = visibleMessages(member, sinceJoining: false)
        filter["attendees"] = member.user
        filter["appointment.startsAt"] = ["$exists": true] as Document
        let entries = try await store(req).collection(messages).find(filter, as: Entry.self)
            .sort(["appointment.startsAt": 1, "_id": 1]).allResults().get()
        return entries.compactMap { entry in
            entry.appointment.map { ScheduledAppointment(id: entry._id, text: entry.text, created: entry.created, appointment: $0) }
        }
    }

    @Sendable static func appointmentDetails(_ req: Request) async throws -> AppointmentDetails {
        let member = try await member(req)
        let id = try req.parameters.require("message")
        guard let entry = try await store(req).collection(messages).findOne(visibleMessages(member, id: id, sinceJoining: false), as: Entry.self).get(),
              let appointment = entry.appointment else { throw Abort(.notFound) }
        let attending = Set(entry.attendees ?? [])
        let attendees = try await participants(member, req: req, presenceRows: []).filter { attending.contains($0.id) }
        return AppointmentDetails(event: ScheduledAppointment(id: id, text: entry.text, created: entry.created, appointment: appointment),
                                  me: member.user, attendees: attendees)
    }

    @Sendable static func rsvp(_ req: Request) async throws -> HTTPStatus {
        let member = try await member(req)
        let id = try req.parameters.require("message")
        let input = try req.content.decode(RSVP.self)
        var filter = visibleMessages(member, id: id, sinceJoining: false)
        filter["appointment.endsAt"] = ["$gt": Date()] as Document
        let update: Document = [input.attending ? "$addToSet" : "$pull": ["attendees": member.user] as Document]
        guard try await store(req).set(messages, where: filter, changes: update) else {
            throw Abort(.notFound, reason: "Dieser Termin ist nicht verfügbar oder bereits beendet.")
        }
        return .noContent
    }
    @Sendable static func like(_ req: Request) async throws -> HTTPStatus {
        let m = try await member(req)
        let id = try req.parameters.require("message")
        let input = try req.content.decode(Like.self)
        guard try await store(req).collection(messages).findOne(visibleMessages(m, id: id)).get() != nil else { throw Abort(.notFound) }
        let collection = try store(req).collection(reactions)
        let filter: Document = ["_id": "\(id):\(m.user)"]
        if input.liked {
            let reply = try await collection.upsert(["$setOnInsert": ["team": m.team.uuidString, "message": id, "user": m.user] as Document], where: filter).get()
            try MongoCommentaryStore.check(reply)
        } else {
            _ = try await collection.deleteOne(where: filter).get()
        }
        return .noContent
    }
    static func requireOpenPoll(_ entry: Entry) throws {
        if let end = entry.poll?.endsAt, end <= Date() { throw Abort(.conflict, reason: "Diese Umfrage ist beendet.") }
    }
    @Sendable static func addOption(_ req: Request) async throws -> HTTPStatus {
        let m = try await member(req)
        let id = try req.parameters.require("message")
        let text = try req.content.decode(AddOption.self).text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...120).contains(text.count) else { throw Abort(.badRequest) }
        var filter = visibleMessages(m, id: id)
        guard let raw = try await store(req).collection(messages).findOne(filter).get() else { throw Abort(.notFound) }
        let entry = try BSONDecoder().decode(Entry.self, from: raw)
        guard entry.poll?.allowOptions == true else { throw Abort(.forbidden) }
        try requireOpenPoll(entry)
        filter["options.7"] = ["$exists": false] as Document
        filter["options"] = ["$ne": text] as Document
        guard try await store(req).set(messages, where: filter, changes: ["$push": ["options": text] as Document]) else {
            throw Abort(.conflict, reason: "Option bereits vorhanden oder die Umfrage ist voll.")
        }
        return .noContent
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
