import Fluent
import MongoKitten
import Vapor

enum NotificationStream {
    struct Entry: Content {
        let id: String
        let at: Double
        let title: String
        let body: String
        let data: [String: String]
    }
    struct State: Content {
        var items: [Entry]?
        var unread: [String]?
        var muted: [String]?
        var seen: Double?
    }
    struct Change: Content {
        let muted: [String]?
        let seen: Double?
    }

    static func account(_ id: UUID) -> String { "account:" + id.uuidString }

    static func category(_ type: String?) -> String {
        switch type?.components(separatedBy: ".").first {
        case "conversation", "team-chat", "fixture": return "messages"
        case "match", "follow", "postpone": return "matches"
        case "transfer", "recruiting", "squad": return "team"
        case "finance": return "finance"
        case "discipline": return "discipline"
        case "player":
            if type == "player.payment" { return "finance" }
            return type == "player.discipline" ? "discipline" : "team"
        default: return "news"
        }
    }

    static func load(_ owner: String, _ req: Request) async throws -> State {
        var state = try await DisciplineService(db: req.db).collection("notification_stream")
            .find(["_id": owner], as: State.self).limit(1).allResults().get().first ?? State()
        let view = req.query[String.self, at: "view"]
        if view == "preferences" { return State(muted: state.muted) }
        if req.auth.get(User.self)?.type == .player {
            let (_, player) = try await PlayerAccounts.owner(req)
            let id = try player.requireID().uuidString
            let messages = try await DisciplineService(db: req.db).collection("player_inbox")
                .find(["playerId": id], as: PlayerAccounts.Notice.self).sort(["sentAt": -1]).limit(100).allResults().get()
            state.items = (state.items ?? []) + messages.enumerated().map { index, message in
                Entry(id: "legacy-\(index)-\(message.sentAt.timeIntervalSince1970)", at: message.sentAt.timeIntervalSince1970,
                      title: message.title, body: message.body, data: ["path": "/(tabs)/spieler"])
            }
        }
        if view == "badge" {
            let ids = (state.items ?? []).filter { $0.at > (state.seen ?? 0) }.map(\.id)
            return State(unread: ids)
        }
        return state
    }

    static func update(_ owner: String, _ req: Request) async throws -> HTTPStatus {
        let input = try req.content.decode(Change.self)
        var changes = Document()
        if let muted = input.muted {
            guard muted.count <= 7, muted.allSatisfy({ ["all","matches","messages","team","finance","discipline","news"].contains($0) })
            else { throw Abort(.badRequest) }
            changes["$set"] = ["muted": muted] as Document
        }
        if let seen = input.seen {
            changes["$max"] = ["seen": min(seen, Date().timeIntervalSince1970)] as Document
        }
        guard input.seen != nil || input.muted != nil else { throw Abort(.badRequest) }
        try await MongoCommentaryStore(database: req.db).update("notification_stream", query: ["_id": owner], changes: changes, upsert: true)
        return .noContent
    }

    // One event ID across roles. Store before checking any device or push preference.
    static func record(_ owners: Set<String>, title: String, body: String, data: [String:String], req: Request) async -> Set<String> {
        guard !owners.isEmpty else { return [] }
        let entry = Entry(id: UUID().uuidString, at: Date().timeIntervalSince1970, title: title, body: body, data: data)
        var allowed = owners
        do {
            let item = try BSONEncoder().encode(entry)
            let push: Document = ["$each": [item], "$slice": -100]
            let store = MongoCommentaryStore(database: req.db)
            let collection = try store.collection("notification_stream")
            struct Preference: Decodable { let _id: String; let muted: [String]? }
            let rows = try await collection.find(["_id": ["$in": Array(owners)] as Document])
                .project(["muted": 1]).decode(Preference.self).allResults().get()
            let key = category(data["type"])
            for row in rows where row.muted?.contains("all") == true || row.muted?.contains(key) == true {
                allowed.remove(row._id)
            }
            let existing = rows.map(\._id)
            let changes: Document = ["$push": ["items": push] as Document]
            do {
                if !existing.isEmpty {
                    let result = try await collection.updateMany(where: ["_id": ["$in": existing] as Document], to: changes).get()
                    try MongoCommentaryStore.check(result)
                }
                let missing = owners.subtracting(existing)
                if !missing.isEmpty {
                    let docs = missing.map { ["_id": $0, "items": [item]] as Document }
                    let result = try await collection.insertMany(docs).get()
                    if result.insertCount != docs.count {
                        // A concurrent first notification or preference write may create the row.
                        for id in missing {
                            let filter: Document = ["_id": id, "items.id": entry.id]
                            guard try await collection.findOne(filter).get() == nil else { continue }
                            try await store.update("notification_stream", query: ["_id": id], changes: changes, upsert: true)
                        }
                    }
                }
            } catch { req.logger.warning("Notification history write failed") }
        } catch { req.logger.warning("Notification preference lookup failed"); return [] }
        return allowed
    }

    static func recipients(_ accounts: Set<UUID>, followers: Set<String> = [], title: String, body: String,
                           data: [String:String], req: Request) async throws -> Set<String> {
        let allowed = await record(followers.union(accounts.map(account)), title: title, body: body, data: data, req: req)
        let privateIDs = accounts.filter { allowed.contains(account($0)) }
        let tokens = try await AccountNotice.tokens(privateIDs, req: req)
        return tokens.union(try await MatchPushNotifier.deviceTokens(Array(followers.intersection(allowed)), on: req.db))
    }

    // Public broadcasts can be addressed by installation. Never infer the
    // audience for private messages from a device shared by two accounts.
    static func broadcast(_ tokens: [String], title: String, body: String, data: [String:String], req: Request) async throws -> [String] {
        let devices = try await DisciplineService(db: req.db).collection(TeamChat.pushDevices)
            .find(["token": ["$in": tokens] as Document], as: TeamChat.PushDevice.self).allResults().get()
        guard !devices.isEmpty else { return tokens }
        let sessions = try await Token.query(on: req.db).filter(\.$id ~~ devices.map(\.session)).all()
        let live = Dictionary(uniqueKeysWithValues: sessions.filter(\.isValid).compactMap { session in
            session.id.map { ($0, session.$user.id) }
        })
        let active = devices.filter { live[$0.session] == $0.user }
        let allowed = await record(Set(active.map { account($0.user) }), title: title, body: body, data: data, req: req)
        let blocked = Set(active.filter { !allowed.contains(account($0.user)) }.map(\.token))
        return tokens.filter { !blocked.contains($0) }
    }
}
