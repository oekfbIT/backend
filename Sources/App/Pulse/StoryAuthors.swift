import Fluent
import MongoKitten
import Vapor

extension PulseCommunityController {
    struct Author {
        let id: UUID
        let userId: UUID
        let team: Team?
        let player: Player?
        let name: String
        let logo: String

        var filter: Document {
            if player != nil { return ["playerId": id.uuidString, "teamId": team?.id?.uuidString ?? ""] }
            return ["teamId": id.uuidString]
        }
    }

    func author(_ req: Request) async throws -> Author {
        let user = try req.auth.require(User.self)
        let uid = try user.requireID()
        if let id = req.parameters.get("teamId", as: UUID.self) {
            guard user.type == .team || user.type == .manager else { throw Abort(.forbidden) }
            let team = try await requireOwnedTeam(id, req: req)
            return Author(id: id, userId: uid, team: team, player: nil, name: team.teamName, logo: team.logo)
        }
        let (_, player) = try await PlayerAccounts.owner(req)
        let team = try await Team.find(player.$team.id, on: req.db)
        return try Author(
            id: player.requireID(), userId: uid, team: team, player: player, name: team?.teamName ?? player.name, logo: team?.logo ?? ""
        )
    }

    static func canPost(_ player: Player, now: Date = Date()) -> Bool {
        player.eligibility == .Spielberechtigt && !player.isFrozen && player.bank != true && player.$team.id != nil
            && (player.effectiveBlockdate ?? .distantPast) <= now
    }

    func requirePublisher(_ author: Author, req: Request) async throws {
        if let player = author.player {
            guard try req.auth.require(User.self).verified == true, author.team != nil, Self.canPost(player),
                try await DisciplinarySuspensions(db: req.db).active(for: [author.id]).isEmpty
            else { throw Abort(.forbidden, reason: "Nur spielberechtigte Spieler dürfen Storys veröffentlichen.") }
            guard let teamID = author.team?.id, try await PulseStore(db: req.db).collection(StoryPermission.collection)
                .findOne(["teamId": teamID.uuidString, "playerId": author.id.uuidString, "enabled": true]).get() != nil
            else { throw Abort(.forbidden, reason: "Die Teamleitung hat Team-Storys für dich nicht freigeschaltet.") }
            try await PlayerDebtWallet(db: req.db).requireClear(author.id)
        }
        if try await PulseStore(db: req.db).collection("pulse_story_restrictions")
            .findOne(["_id": ["$in": [author.id.uuidString, author.team?.id?.uuidString ?? author.id.uuidString]] as Document, "until": ["$gt": Date()] as Document]).get() != nil
        {
            throw Abort(.forbidden, reason: "Für dieses Profil besteht eine Story-Sperre.")
        }
    }

    private func tagRoster(_ teamId: UUID, req: Request) async throws -> [StoryTag] {
        let players = try await Player.query(on: req.db).filter(\.$team.$id == teamId).sort(\.$name).all()
        return try players.filter { !$0.isFrozen }.map {
            StoryTag(id: try $0.requireID(), name: $0.name, image: $0.image)
        }
    }

    func ownStories(req: Request) async throws -> OwnStories {
        let identity = try await author(req)
        var restriction: String?
        do { try await requirePublisher(identity, req: req) } catch let e as Abort where e.status == .forbidden {
            restriction = e.reason
        }
        let teamId = identity.team?.id
        if identity.player != nil && (restriction != nil || teamId == nil) {
            return .init(playerId: identity.id, team: .init(id: teamId ?? identity.id, name: identity.name, logo: identity.logo),
                         stories: [], counts: [:], restriction: restriction)
        }
        var filter: Document = ["teamId": teamId?.uuidString ?? ""]
        filter["removed"] = false
        let store = PulseStore(db: req.db)
        let rows = try await store.collection(PulseStory.collection).find(filter, as: PulseStory.self)
            .sort(["at": -1]).allResults().get()
        let views = try await dailyViews(store, ids: rows.map(\.id))
        let counts = Dictionary(grouping: views, by: \._id.story).mapValues { $0.reduce(0) { $0 + $1.count } }
        guard let teamId else { throw Abort(.forbidden) }
        let roster = try await tagRoster(teamId, req: req)
        return .init(
            playerId: identity.player?.id, team: .init(id: teamId, name: identity.name, logo: identity.logo),
            stories: rows.map { StoryPublic($0, access: "owner", manager: identity.player == nil, contributor: identity.player?.id) }, counts: counts, restriction: restriction, roster: roster)
    }

    static func requireAdminPublisher(_ user: User, team: UUID, selected: String?) throws {
        guard user.type == .admin, user.hasPermission(.contentManage) else { throw Abort(.forbidden) }
        guard selected.flatMap(UUID.init(uuidString:)) == team else {
            throw Abort(.conflict, reason: "Bitte das Team für die Story erneut auswählen.")
        }
    }

    // Publishing on behalf of a club does not grant ownership, member management or deletion.
    private func publishingAuthor(_ req: Request) async throws -> Author {
        let user = try req.auth.require(User.self)
        guard user.type == .admin else { return try await author(req) }
        guard let id = req.parameters.get("teamId", as: UUID.self) else { throw Abort(.forbidden) }
        try Self.requireAdminPublisher(user, team: id, selected: req.headers.first(name: "X-Story-Team"))
        guard let team = try await Team.find(id, on: req.db) else { throw Abort(.notFound) }
        return try Author(id: id, userId: user.requireID(), team: team, player: nil, name: team.teamName, logo: team.logo)
    }

    func postStory(req: Request) async throws -> StoryPublic {
        let identity = try await publishingAuthor(req)
        try await requirePublisher(identity, req: req)
        let input = try req.content.decode(StoryMedia.Upload.self)
        let caption = (input.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard caption.count <= 250 else { throw Abort(.badRequest, reason: "Maximal 250 Zeichen.") }
        let store = PulseStore(db: req.db)
        guard let id = identity.team?.id?.uuidString else { throw Abort(.forbidden) }
        if let expected = req.headers.first(name: "X-Story-Team"), UUID(uuidString: expected) != identity.team?.id {
            throw Abort(.conflict, reason: "Dein Team hat sich geändert.")
        }
        let uploadId = req.headers.first(name: "X-Story-Upload").flatMap { UUID(uuidString: $0) }
        let lock = try store.collection("pulse_story_locks")
        try await MongoCommentaryStore(database: req.db).update(
            "pulse_story_locks", query: ["_id": id],
            changes: ["$setOnInsert": ["until": Date.distantPast] as Document], upsert: true)
        let owner = UUID().uuidString
        let acquired = try await lock.findOneAndUpdate(
            where: ["_id": id, "until": ["$lte": Date()] as Document],
            to: ["$set": ["until": Date().addingTimeInterval(240), "owner": owner] as Document]
        ).execute().get()
        guard acquired.ok == 1, acquired.value != nil else { throw Abort(.conflict, reason: "Upload läuft bereits.") }
        func release() async {
            _ = try? await lock.updateOne(
                where: ["_id": id, "owner": owner], to: ["$set": ["until": Date.distantPast] as Document]
            ).get()
        }
        do {
            if let uploadId, let existing = try await store.collection(PulseStory.collection).findOne(
                ["teamId": id, "publisher": identity.userId.uuidString, "uploadId": uploadId.uuidString],
                as: PulseStory.self
            ).get() {
                await release()
                return StoryPublic(existing)
            }
            var filter: Document = ["teamId": id]
            filter["removed"] = false
            filter["expires"] = ["$gt": Date()] as Document
            guard try await store.collection(PulseStory.collection).count(filter).get() < 15 else {
                throw Abort(.tooManyRequests, reason: "Maximal 15 aktive Storys pro Profil.")
            }
            if let raw = input.tags, let teamId = identity.team?.id {
                _ = try await StoryTag.resolve(raw, roster: tagRoster(teamId, req: req))
            }
            let (file, type, preview) = try await req.application.threadPool.runIfActive(eventLoop: req.eventLoop) {
                try StoryMedia.normalize(input.media, crop: input.crop)
            }.get()
            let storyId = UUID().uuidString
            let firebase = req.application.firebaseManager
            try await firebase.authenticate().get()
            let url = try await firebase.uploadFile(file: file, to: "team_stories/\(id)/\(storyId)/\(file.filename)")
                .get()
            var thumbnail: String?
            if let preview {
                thumbnail = try await firebase.uploadFile(file: preview, to: "team_stories/\(id)/\(storyId)/preview.jpg").get()
            }
            let current = try await publishingAuthor(req)
            guard current.id == identity.id, let team = current.team, team.id == identity.team?.id else { throw Abort(.forbidden) }
            try await requirePublisher(current, req: req)
            let roster = input.tags == nil ? [] : try await tagRoster(team.requireID(), req: req)
            let tags = try StoryTag.resolve(input.tags, roster: roster)
            let league = try await League.find(team.$league.id, on: req.db)
            let now = Date()
            let user = try req.auth.require(User.self)
            let story = try PulseStory(
                id: storyId, teamId: team.requireID(), teamName: team.teamName, teamLogo: team.logo,
                url: url, type: type, caption: caption, at: now, expires: now.addingTimeInterval(86400), removed: false,
                playerId: current.player?.id, playerName: current.player?.name, playerImage: current.player?.image,
                leagueId: team.$league.id, leagueName: league?.name,
                uploaderName: current.player?.name ?? (user.firstName + " " + user.lastName),
                uploaderSid: current.player?.sid ?? team.sid, publisher: current.userId,
                tags: tags, thumbnail: thumbnail, uploadId: uploadId, mediaKey: UUID().uuidString)
            try await store.save(story, collection: PulseStory.collection, id: storyId, insertOnly: true)
            await release()
            notifyFollowers(current, storyId: storyId, req: req)
            return StoryPublic(story)
        } catch {
            await release()
            throw error
        }
    }

    private func notifyFollowers(_ identity: Author, storyId: String, req: Request) {
        guard let id = identity.team?.id else { return }
        let name = identity.name
        _ = req.eventLoop.makeFutureWithTask {
            do {
                let followers = try await MatchPushNotifier.followerIDs(
                    matchId: nil, teamIds: [id],
                    leagueId: nil, playerIds: [], on: req.db)
                let tokens = try await NotificationStream.recipients([], followers: followers, title: name, body: "Neue Story · Jetzt ansehen",
                    data: ["type": "story", "path": "/story/\(storyId)"], req: req)
                guard !tokens.isEmpty else { return }
                _ = try await ExpoPushService.send(
                    to: Array(tokens), title: name, body: "Neue Story · Jetzt ansehen",
                    data: ["type": "story", "path": "/story/\(storyId)"], req: req)
            } catch { req.logger.warning("Story-Benachrichtigung fehlgeschlagen: \(error)") }
        }
    }
}
