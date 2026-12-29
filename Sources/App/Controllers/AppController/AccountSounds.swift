import Vapor
import Fluent
import MongoKitten

enum PushSound {
    case legacy, muted, goal, whistle

    static func select(muted: Bool, supported: Bool, reason: String?) -> PushSound {
        if muted { return .muted }
        guard supported else { return .legacy }
        return reason == "goal" ? .goal : .whistle
    }

    func payload(_ data: [String: String]) -> [String: String] {
        var copy = data
        copy["appSound"] = self == .goal ? "goal" : self == .whistle ? "whistle" : nil
        return copy
    }

    var file: String? {
        switch self {
        case .legacy: return "default"
        case .muted: return nil
        case .goal: return "goal.wav"
        case .whistle: return "whistle.wav"
        }
    }

    var channel: String? {
        switch self {
        case .legacy: return nil
        case .muted: return "silent_v1"
        case .goal: return "goal_v1"
        case .whistle: return "whistle_v1"
        }
    }
}

extension TeamChat {
    struct SoundPreference: Content { let enabled: Bool }
    private static let preferences = "account_sounds"

    @Sendable static func readSounds(_ req: Request) async throws -> SoundPreference {
        let id = try req.auth.require(User.self).requireID().uuidString
        return try await loadPreference(id, req: req)
    }

    static func loadPreference(_ id: String, req: Request) async throws -> SoundPreference {
        return try await store(req).collection(preferences)
            .findOne(["_id": id], as: SoundPreference.self).get() ?? SoundPreference(enabled: true)
    }

    @Sendable static func saveSounds(_ req: Request) async throws -> SoundPreference {
        let id = try req.auth.require(User.self).requireID().uuidString
        return try await storePreference(id, req: req)
    }

    static func storePreference(_ id: String, req: Request) async throws -> SoundPreference {
        let input = try req.content.decode(SoundPreference.self)
        let result = try await store(req).collection(preferences)
            .upsert(["$set": ["enabled": input.enabled] as Document], where: ["_id": id]).get()
        try MongoCommentaryStore.check(result)
        return input
    }

    private struct Binding: Decodable {
        let token: String
        let _id: String
        let session: UUID
        let user: String
        let customSounds: Bool?
    }
    private struct FollowBinding: Decodable {
        let expo_token: String
        let owner: String
        let customSounds: Bool?
    }
    private struct Muted: Decodable { let _id: String }

    static func pushSounds(_ tokens: [String], data: [String: String], req: Request) async throws -> [String: PushSound] {
        let player = data["player"] == "true" || data["type"]?.hasPrefix("player.") == true
        let ids = tokens.flatMap { ["player:" + $0, "team:" + $0] }
        let devices = try await store(req).collection(pushDevices)
            .find(["_id": ["$in": ids] as Document], as: Binding.self).allResults().get()
        var owners = [String: [String]]()
        var supported = Set<String>()
        if !devices.isEmpty {
            let sessions = try await Token.query(on: req.db).filter(\.$id ~~ devices.map(\.session)).all()
            let active = Set(sessions.filter(\.isValid).compactMap(\.id))
            for device in devices where active.contains(device.session) {
                if device.customSounds == true { supported.insert(device.token) }
                owners[device.token, default: []].append(device.user)
            }
        }
        // Follows can be installation-owned even on a signed-in phone. Respect
        // either account's mute for shared alerts, and only the recipient's for chat.
        if data["type"] == "team-chat.message" || player {
            let slot = player ? "player:" : "team:"
            for item in devices where item._id.hasPrefix(slot) { owners[item.token] = [item.user] }
        }
        if data["matchId"] != nil || owners.count < tokens.count {
            let follows = try await store(req).collection(FollowPushDevice.schema)
                .find(["expo_token": ["$in": tokens] as Document], as: FollowBinding.self).allResults().get()
            for item in follows {
                if item.customSounds == true { supported.insert(item.expo_token) }
                if item.owner.hasPrefix("account:") {
                    owners[item.expo_token] = [String(item.owner.dropFirst("account:".count))]
                } else if owners[item.expo_token] == nil {
                    owners[item.expo_token] = [item.owner]
                }
            }
        }
        let users = Array(Set(owners.values.flatMap { $0 }))
        let rows = try await store(req).collection(preferences)
            .find(["_id": ["$in": users] as Document, "enabled": false], as: Muted.self).allResults().get()
        let muted = Set(rows.map(\._id))
        return Dictionary(uniqueKeysWithValues: tokens.map { token in
            let silent = !muted.isDisjoint(with: owners[token] ?? [])
            return (token, PushSound.select(muted: silent, supported: supported.contains(token), reason: data["reason"]))
        })
    }
}
