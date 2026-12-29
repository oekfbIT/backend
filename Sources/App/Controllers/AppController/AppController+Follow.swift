import Fluent
import Vapor

extension AppController {
    private struct FollowRequest: Content {
        let targetType: FollowTargetType
        let targetId: UUID
        let isActive: Bool
    }

    struct FollowItem: Content {
        let id: UUID
        let targetType: FollowTargetType
        let targetId: UUID
        let name: String
        let image: String?
        let homeLogo: String?
        let awayLogo: String?
        let state: String?
        let homeName: String?
        let awayName: String?
        let kickoff: Date?
        let isActive: Bool
    }

    private struct FollowList: Content {
        let items: [FollowItem]
        let accountName: String?
    }

    private struct FollowDeviceRequest: Content {
        let expoPushToken: String
        let customSounds: Bool?
    }

    func setupFollowRoutes(on route: RoutesBuilder) {
        let follow = route.grouped("follow").grouped(Token.authenticator(), ProtectedResponseMiddleware())
        follow.get("notifications") { req async throws -> NotificationStream.State in
            try await NotificationStream.load(self.followOwner(req), req)
        }
        follow.post("notifications") { req async throws -> HTTPStatus in
            try await NotificationStream.update(self.followOwner(req), req)
        }
        follow.get("sounds") { req async throws -> TeamChat.SoundPreference in
            let owner = try self.followOwner(req)
            guard owner.hasPrefix("guest:") else { throw Abort(.forbidden) }
            return try await TeamChat.loadPreference(owner, req: req)
        }
        follow.post("sounds") { req async throws -> TeamChat.SoundPreference in
            let owner = try self.followOwner(req)
            guard owner.hasPrefix("guest:") else { throw Abort(.forbidden) }
            return try await TeamChat.storePreference(owner, req: req)
        }
        follow.get(use: listFollows)
        follow.post(use: upsertFollow)
        follow.delete(":id", use: deleteFollow)
        follow.put("device", use: bindFollowDevice)
        follow.delete("device", use: unbindFollowDevice)
    }

    private func followOwner(_ req: Request) throws -> String {
        if let user = req.auth.get(User.self) {
            return "account:\(try user.requireID().uuidString)"
        }
        // Expired or invalid account credentials must never fall back to a guest list.
        guard req.headers.first(name: .authorization) == nil else { throw Abort(.unauthorized) }
        return "guest:\(try followKey("X-Follow-Guest", req: req).uuidString)"
    }

    private func followKey(_ header: String, req: Request) throws -> UUID {
        guard let value = req.headers.first(name: header), let id = UUID(uuidString: value),
              id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2 else {
            throw Abort(.unauthorized, reason: "A valid follow credential is required.")
        }
        return id
    }

    private func listFollows(req: Request) async throws -> FollowList {
        let owner = try followOwner(req)
        let rows = try await FollowSubscription.query(on: req.db)
            .filter(\.$guestId == owner)
            .filter(\.$isActive == true)
            .sort(\.$updatedAt, .descending)
            .all()
        var items: [FollowItem] = []
        for row in rows {
            guard let target = try await followTarget(row.targetType, id: row.targetId, on: req.db) else { continue }
            items.append(try followItem(row, target: target))
        }
        let accountName = req.auth.get(User.self).map { user in
            let name = "\(user.firstName) \(user.lastName)".trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? user.userID : name
        }
        return FollowList(items: items, accountName: accountName)
    }

    private func upsertFollow(req: Request) async throws -> FollowItem {
        let owner = try followOwner(req)
        let input = try req.content.decode(FollowRequest.self)
        let target = try await followTarget(input.targetType, id: input.targetId, on: req.db)
        guard !input.isActive || target != nil else {
            throw Abort(.notFound, reason: "Dieses Profil oder Spiel kann nicht mehr abonniert werden.")
        }

        let query = FollowSubscription.query(on: req.db)
            .filter(\.$guestId == owner)
            .filter(\.$targetType == input.targetType)
            .filter(\.$targetId == input.targetId)
        if let existing = try await query.first() {
            existing.isActive = input.isActive
            try await existing.update(on: req.db)
            return try followItem(existing, target: target)
        }

        let row = FollowSubscription(guestId: owner, targetType: input.targetType,
                                     targetId: input.targetId, isActive: input.isActive)
        do {
            try await row.create(on: req.db)
            return try followItem(row, target: target)
        } catch {
            // A concurrent first follow can win the unique insert.
            guard let existing = try await query.first() else { throw error }
            existing.isActive = input.isActive
            try await existing.update(on: req.db)
            return try followItem(existing, target: target)
        }
    }

    private func deleteFollow(req: Request) async throws -> HTTPStatus {
        let owner = try followOwner(req)
        let id = try req.parameters.require("id", as: UUID.self)
        if let row = try await FollowSubscription.query(on: req.db)
            .filter(\.$id == id).filter(\.$guestId == owner).first() {
            row.isActive = false
            try await row.update(on: req.db)
        }
        return .noContent
    }

    private func bindFollowDevice(req: Request) async throws -> HTTPStatus {
        let owner = try followOwner(req)
        let installation = try followKey("X-Follow-Installation", req: req)
        let input = try req.content.decode(FollowDeviceRequest.self)
        guard ExpoPushService.isExpoToken(input.expoPushToken), input.expoPushToken.utf8.count <= 256 else {
            throw Abort(.badRequest, reason: "Invalid Expo push token.")
        }
        try await FollowPushDevice.bind(installation: installation, owner: owner,
                                        token: input.expoPushToken, customSounds: input.customSounds == true, session: req.auth.get(Token.self)?.id, on: req.db)
        return .noContent
    }

    private func unbindFollowDevice(req: Request) async throws -> HTTPStatus {
        let installation = try followKey("X-Follow-Installation", req: req)
        try await FollowPushDevice.query(on: req.db).filter(\.$id == installation).delete()
        return .noContent
    }

    private struct FollowTarget {
        let name: String
        var image: String?
        var homeLogo: String?
        var awayLogo: String?
        var state: String?
        var homeName: String?
        var awayName: String?
        var kickoff: Date?
    }

    private func followItem(_ row: FollowSubscription, target: FollowTarget?) throws -> FollowItem {
        try FollowItem(id: row.requireID(), targetType: row.targetType, targetId: row.targetId,
                       name: target?.name ?? "", image: target?.image, homeLogo: target?.homeLogo,
                       awayLogo: target?.awayLogo, state: target?.state, homeName: target?.homeName,
                       awayName: target?.awayName, kickoff: target?.kickoff, isActive: row.isActive)
    }

    private func followTarget(_ type: FollowTargetType, id: UUID, on db: Database) async throws -> FollowTarget? {
        switch type {
        case .team:
            guard let team = try await Team.find(id, on: db) else { return nil }
            return FollowTarget(name: team.teamName, image: team.logo)
        case .player:
            guard let player = try await Player.find(id, on: db) else { return nil }
            return FollowTarget(name: player.name, image: player.image)
        case .league:
            guard let league = try await League.find(id, on: db) else { return nil }
            return FollowTarget(name: league.name, image: league.logo, state: league.state?.rawValue)
        case .match:
            guard let match = try await Match.query(on: db)
                .filter(\.$id == id).with(\.$homeTeam).with(\.$awayTeam).first(),
                match.acceptsMatchFollows else { return nil }
            return FollowTarget(name: "\(match.homeTeam.teamName) – \(match.awayTeam.teamName)",
                                homeLogo: match.homeTeam.logo, awayLogo: match.awayTeam.logo,
                                homeName: match.homeTeam.teamName, awayName: match.awayTeam.teamName,
                                kickoff: match.details.date)
        }
    }
}
