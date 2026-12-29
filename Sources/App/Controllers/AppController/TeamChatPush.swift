import Vapor
import Fluent
import MongoKitten

extension TeamChat {
    static let pushDevices = "team_chat_push_devices"
    struct PushDeviceInput: Content { let token: String; let customSounds: Bool? }
    struct PushDevice: Decodable { let token: String; let user: UUID; let session: UUID }

    @Sendable static func registerPush(_ req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        guard user.type == .player || user.type == .team, let bearer = req.headers.bearerAuthorization,
              let session = try await Token.query(on: req.db).filter(\.$value == bearer.token).first() else { throw Abort(.forbidden) }
        if user.type == .player { _ = try await PlayerAccounts.owner(req) }
        let input = try req.content.decode(PushDeviceInput.self)
        let token = input.token
        guard token.count < 150, token.last == "]", token.hasPrefix("ExponentPushToken[") || token.hasPrefix("ExpoPushToken[") else { throw Abort(.badRequest) }
        try await bind(token, customSounds: input.customSounds == true, user: user, session: session, req: req)
        return .noContent
    }

    // A separate player login can coexist with one primary (team or office)
    // session. Changing the primary login replaces its old binding atomically.
    private static func bindingID(user: User, token: String) -> String {
        (user.type == .player ? "player:" : "team:") + token
    }

    static func bind(_ token: String, customSounds: Bool, user: User, session: Token, req: Request) async throws {
        guard session.isValid, session.$user.id == user.id else { throw Abort(.forbidden) }
        let result = try await store(req).collection(pushDevices).upsert(["$set": [
            "user": try user.requireID().uuidString, "session": try session.requireID().uuidString, "token": token, "customSounds": customSounds
        ] as Document], where: ["_id": bindingID(user: user, token: token)]).get()
        try MongoCommentaryStore.check(result)
    }

    static func removeTeamPush(_ token: String, req: Request) async throws {
        let user = try req.auth.require(User.self)
        let uid = try user.requireID().uuidString
        _ = try await store(req).collection(pushDevices).deleteOne(where: ["_id": bindingID(user: user, token: token), "user": uid]).get()
    }

    static func notify(_ message: Entry, member: Member, replyAuthor: String?, req: Request) async throws {
        let roster = try await participants(member, req: req, presenceRows: [])
        let recipients = roster.filter { $0.id != member.user && (message.audience?.contains($0.id) ?? false) }
        guard !recipients.isEmpty else { return }
        let ids = recipients.map(\.id) + [member.user]
        let devices = try await store(req).collection(pushDevices).find(["user": ["$in": ids] as Document], as: PushDevice.self).allResults().get()
        let sessions = devices.isEmpty ? [] : try await Token.query(on: req.db).filter(\.$id ~~ Array(Set(devices.map(\.session)))).all()
        let valid = Dictionary(uniqueKeysWithValues: sessions.filter(\.isValid).compactMap { session in session.id.map { ($0, session.$user.id) } })
        let active = devices.filter { valid[$0.session] == $0.user }
        var notified = Set(active.filter { $0.user.uuidString == member.user }.map(\.token))
        let replyRecipients = recipients.filter { $0.id == replyAuthor }
        let otherRecipients = recipients.filter { $0.id != replyAuthor }
        for (group, body) in [
            (replyRecipients, "\(message.name) hat auf deine Nachricht geantwortet."),
            (otherRecipients, "Neue Nachricht von \(message.name)")
        ] {
            for management in [false, true] {
                let users = Set(group.filter { $0.management == management }.map(\.id))
                let data = ["type": "team-chat.message", "path": "/team-chat/\(member.team)?player=\(!management)",
                            "teamId": member.team.uuidString, "player": management ? "false" : "true"]
                let allowed = await NotificationStream.record(Set(users.map { "account:" + $0 }),
                    title: "Teamchat", body: body, data: data, req: req)
                let tokens = active.filter { allowed.contains(NotificationStream.account($0.user)) && notified.insert($0.token).inserted }.map(\.token)
                guard !tokens.isEmpty else { continue }
                _ = try await ExpoPushService.send(to: tokens, title: "Teamchat", body: body, data: data, req: req)
            }
        }
    }
}
