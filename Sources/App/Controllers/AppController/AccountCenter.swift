import Vapor
import Fluent
import MongoKitten

enum AccountCenter {
    struct Person: Content {
        let name: String
        let image: String?
        let sid: String?
        let staff: [String]
    }
    struct Profile: Content {
        let email: String
        let verified: Bool
        let phone: String?
        let name: String
        let profiles: [Person]
    }
    struct Message: Content {
        let text: String
        let sent: Date
        let admin: Bool
    }
    struct Input: Content { let text: String }
    static let messages = "account_support_messages"

    static func register(_ group: RoutesBuilder, player: Bool) {
        let center = group.grouped("center")
        center.get { req async throws -> Profile in
            let user = try owner(req, player)
            let profiles: [Person]
            if player {
                let p = try await PlayerAccounts.owner(req).1
                let club = try await p.$team.get(on: req.db)
                profiles = [Person(name: p.name, image: p.image, sid: p.sid, staff: [club?.teamName].compactMap { $0 })]
            } else {
                profiles = try await Team.query(on: req.db).filter(\.$user.$id == user.requireID()).all().map { team in
                    let staff = [("Obmann", team.president), ("Trainer", team.coach), ("Co-Trainer", team.altCoach)]
                    return Person(name: team.teamName, image: team.logo, sid: team.sid,
                        staff: staff.compactMap { role, person in
                            guard let name = person?.name, !name.isEmpty else { return nil }
                            return role + " · " + name
                        })
                }
            }
            return Profile(email: user.email, verified: user.verified == true, phone: user.tel,
                name: (user.firstName + " " + user.lastName).trimmingCharacters(in: .whitespaces), profiles: profiles)
        }
        center.get("support") { req async throws -> [Message] in
            let id = try owner(req, player).requireID()
            let rows = try await DisciplineService(db: req.db).collection(messages)
                .find(["owner": id.uuidString], as: Message.self).sort(["sent": -1]).limit(100).allResults().get()
            return Array(rows.reversed())
        }
        center.post("support") { req async throws -> HTTPStatus in
            let id = try owner(req, player).requireID()
            let text = try req.content.decode(Input.self).text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 2000 else { throw Abort(.badRequest) }
            try await DisciplineService(db: req.db).insertOnce(messages, id: UUID(), fields: [
                "owner": id.uuidString, "text": text, "sent": Date(), "admin": false, "role": player ? "player" : "team"
            ])
            return .created
        }
        center.post("code") { req async throws -> HTTPStatus in
            try await AccountOTP.handle(req, player: player, confirm: false)
        }
        center.post("confirm") { req async throws -> HTTPStatus in
            try await AccountOTP.handle(req, player: player, confirm: true)
        }
    }

    static func owner(_ req: Request, _ player: Bool) throws -> User {
        let user = try req.auth.require(User.self)
        guard user.type == (player ? .player : .team) else { throw Abort(.forbidden) }
        return user
    }
}
