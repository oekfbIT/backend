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
            if player != nil { return ["playerId": id.uuidString] }
            return ["teamId": id.uuidString, "playerId": Null()]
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
            id: player.requireID(), userId: uid, team: team, player: player, name: player.name, logo: player.image ?? ""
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
            try await PlayerDebtWallet(db: req.db).requireClear(author.id)
        }
        if try await PulseStore(db: req.db).collection("pulse_story_restrictions")
            .findOne(["_id": author.id.uuidString, "until": ["$gt": Date()] as Document]).get() != nil
        {
            throw Abort(.forbidden, reason: "Für dieses Profil besteht eine Story-Sperre.")
        }
    }

    func ownStories(req: Request) async throws -> OwnStories {
        let identity = try await author(req)
        var restriction: String?
        do { try await requirePublisher(identity, req: req) } catch let e as Abort where e.status == .forbidden {
            restriction = e.reason
        }
        var filter = identity.filter
        filter["removed"] = false
        let store = PulseStore(db: req.db)
        let rows = try await store.collection(PulseStory.collection).find(filter, as: PulseStory.self)
            .sort(["at": -1]).allResults().get()
        let views = try await dailyViews(store, ids: rows.map(\.id))
        let counts = Dictionary(grouping: views, by: \._id.story).mapValues { $0.reduce(0) { $0 + $1.count } }
        return .init(
            team: .init(id: identity.id, name: identity.name, logo: identity.logo),
            stories: rows.map { StoryPublic($0, access: "owner") }, counts: counts, restriction: restriction)
    }

    func postStory(req: Request) async throws -> StoryPublic {
        let identity = try await author(req)
        try await requirePublisher(identity, req: req)
        let input = try req.content.decode(StoryMedia.Upload.self)
        let caption = (input.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard caption.count <= 250 else { throw Abort(.badRequest, reason: "Maximal 250 Zeichen.") }
        let store = PulseStore(db: req.db)
        let id = identity.id.uuidString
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
            var filter = identity.filter
            filter["removed"] = false
            filter["expires"] = ["$gt": Date()] as Document
            guard try await store.collection(PulseStory.collection).count(filter).get() < 15 else {
                throw Abort(.tooManyRequests, reason: "Maximal 15 aktive Storys pro Profil.")
            }
            let (file, type) = try await req.application.threadPool.runIfActive(eventLoop: req.eventLoop) {
                try StoryMedia.normalize(input.media)
            }.get()
            let storyId = UUID().uuidString
            let firebase = req.application.firebaseManager
            try await firebase.authenticate().get()
            let url = try await firebase.uploadFile(file: file, to: "team_stories/\(id)/\(storyId)/\(file.filename)")
                .get()
            let current = try await author(req)
            guard current.id == identity.id, let team = current.team else { throw Abort(.forbidden) }
            try await requirePublisher(current, req: req)
            let league = try await League.find(team.$league.id, on: req.db)
            let now = Date()
            let story = try PulseStory(
                id: storyId, teamId: team.requireID(), teamName: team.teamName, teamLogo: team.logo,
                url: url, type: type, caption: caption, at: now, expires: now.addingTimeInterval(86400), removed: false,
                playerId: current.player?.id, playerName: current.player?.name, playerImage: current.player?.image,
                leagueId: team.$league.id, leagueName: league?.name, publisher: current.userId,
                mediaKey: UUID().uuidString)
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
        let player = identity.player != nil
        let id = identity.id
        let name = identity.name
        _ = req.eventLoop.makeFutureWithTask {
            do {
                let tokens = try await MatchPushNotifier.recipientTokens(
                    matchId: nil, teamIds: player ? [] : [id],
                    leagueId: nil, playerIds: player ? [id] : [], on: req.db)
                guard !tokens.isEmpty else { return }
                _ = try await ExpoPushService.send(
                    to: tokens, title: name, body: "Neue Story · Jetzt ansehen",
                    data: ["type": "story", "path": "/story/\(storyId)"], req: req)
            } catch { req.logger.warning("Story-Benachrichtigung fehlgeschlagen: \(error)") }
        }
    }
}
