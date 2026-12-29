import Fluent
import Vapor

enum ConversationPush {
    static func send(_ conversation: Conversation, req: Request, report: Bool = false) async {
        guard let id = conversation.id, let sender = req.auth.get(User.self),
              let senderID = sender.id, let team = conversation.$team.id else { return }
        var data = PushDataBuilder.conversation(conversationId: id.uuidString)
        if report { data["type"] = "fixture.issue" }
        if conversation.opposingTeamID == nil { data["teamId"] = team.uuidString }
        let title = report ? "Spielproblem gemeldet" : "Neue Nachricht"
        var owners = Set<UUID>()
        for teamID in [team, conversation.opposingTeamID].compactMap({ $0 }) {
            if let owner = await AccountNotice.team(teamID, req: req)?.id, owner != senderID {
                owners.insert(owner)
            }
        }
        if sender.type == .team {
            do {
                let admins = try await User.query(on: req.db).filter(\.$type == .admin).all()
                owners.formUnion(admins.filter { $0.hasPermission(.communicationsManage) }.compactMap(\.id))
            } catch { req.logger.warning("Could not resolve office recipients") }
        }
        do {
            let targets = try await NotificationStream.recipients(owners, title: title, body: "Im Posteingang gibt es eine neue Nachricht.", data: data, req: req)
            await AccountNotice.push(targets, title: title, body: "Im Posteingang gibt es eine neue Nachricht.", data: data, req: req)
        } catch { req.logger.warning("Could not load conversation devices") }
    }

    static func afterSave(_ conversation: Conversation, req: Request) -> EventLoopFuture<HTTPStatus> {
        req.eventLoop.makeFutureWithTask {
            await send(conversation, req: req)
            return .ok
        }
    }
}
