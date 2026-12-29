import Fluent
import MongoKitten
import Vapor

enum ContentNotice {
    // A worker retry or a second publisher must not fan out the same alert twice.
    static func claim(_ key: String, req: Request) async throws -> Bool {
        let reply = try await DisciplineService(db: req.db).collection("content_push_receipts")
            .upsert(["$setOnInsert": ["created": Date()] as Document], where: ["_id": key]).get()
        try MongoCommentaryStore.check(reply)
        return reply.upserted?.isEmpty == false
    }

    struct Tag: Hashable {
        let key: String
        let player: UUID
        let team: UUID?
    }

    static func tags(_ clips: [MatchClip], match: Match) -> Set<Tag> {
        var result = Set<Tag>()
        for clip in clips {
            guard let recording = clip.veoRecordingID, clip.matchID == match.id,
                  let url = clip.videoURL, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let event = clip.veoEventID ?? "\(clip.type):\(clip.eventSecond)"
            for case let player? in [clip.playerID, clip.assistPlayerID] {
                let side: MatchAssignment?
                if match.homeBlanket?.players.contains(where: { $0.id == player }) == true { side = .home }
                else if match.awayBlanket?.players.contains(where: { $0.id == player }) == true { side = .away }
                else { side = clip.ownGoal == true ? nil : clip.team }
                let team = side.map { $0 == .home ? match.$homeTeam.id : match.$awayTeam.id }
                let key = "clip:\(recording):\(clip.matchID):\(player):\(event)"
                result.insert(Tag(key: key, player: player, team: team))
            }
        }
        return result
    }

    static func highlights(_ clips: [MatchClip], match: Match, req: Request) async {
        do {
            guard let id = match.id, let recording = clips.first?.veoRecordingID,
                  clips.contains(where: { $0.matchID == id && !($0.videoURL ?? "").isEmpty }),
                  try await VeoVisibilityStore(database: req.db).read().showVeoOnApp else { return }
            let league = try await Season.find(match.$season.id, on: req.db)?.$league.id
            if let league, try await League.find(league, on: req.db)?.visibility != true { return }
            let teams = [match.$homeTeam.id, match.$awayTeam.id]
            let lineup = (match.homeBlanket?.players ?? []) + (match.awayBlanket?.players ?? [])
            let players = Set(lineup.map(\.id)).union(tags(clips, match: match).map(\.player))
            var owners = Set<UUID>()
            for player in players {
                if let user = await AccountNotice.player(player, req: req)?.id { owners.insert(user) }
            }
            for team in teams {
                if let user = await AccountNotice.team(team, req: req)?.id { owners.insert(user) }
            }
            let followers = try await MatchPushNotifier.followerIDs(matchId: id, teamIds: teams,
                leagueId: league, playerIds: [], on: req.db)
            let batch = clips.contains { $0.type == "goal" } ? "goals" : "shots"
            guard !owners.isEmpty || !followers.isEmpty, try await claim("highlights:\(recording):\(id):\(batch)", req: req) else { return }
            let fixture = [match.homeBlanket?.name, match.awayBlanket?.name].compactMap { $0 }.joined(separator: " – ")
            let tokens = try await NotificationStream.recipients(owners, followers: followers, title: "Neue Highlights",
                body: fixture.isEmpty ? "Neue Spiel-Highlights sind verfügbar." : "\(fixture) · Neue Highlights sind verfügbar.",
                data: ["type": "match.highlights", "matchId": id.uuidString, "path": "/match/\(id)?tab=highlights"], req: req)
            await AccountNotice.push(tokens, title: "Neue Highlights", body: fixture.isEmpty ? "Neue Spiel-Highlights sind verfügbar." : "\(fixture) · Neue Highlights sind verfügbar.",
                data: ["type": "match.highlights", "matchId": id.uuidString, "path": "/match/\(id)?tab=highlights"], req: req)
        } catch { req.logger.warning("Highlight notification failed: \(error)") }
    }

    static func article(_ article: CommentaryArticle, app: Application) async {
        let context = article.context
        guard article.content.status == .published, !context.historical else { return }
        let req = Request(application: app, on: app.eventLoopGroup.next())
        do {
            guard let league = try await Season.find(context.seasonID, on: req.db)?.$league.id else { return }
            if let id = context.matchID, context.kind == .matchPreview {
                guard let match = try await Match.find(id, on: req.db), match.status == .pending else { return }
                await publication(key: "preview:\(id)", league: league, match: match, title: "Neue Spielvorschau",
                    body: article.content.title, data: ["type": "match.preview", "path": "/match/\(id)"], req: req)
            } else if let news = article.publishedNewsID, context.kind == .gameDaySummary {
                await publication(key: "report:\(news)", league: league, title: "Neuer Spieltagsbericht",
                    body: article.content.title, data: ["type": "news.open", "newsId": news.uuidString, "path": "/news/\(news)"], req: req)
            }
        } catch { req.logger.warning("Article notification failed: \(error)") }
    }

    static func publication(key: String, league: UUID, match: Match? = nil, title: String,
                            body: String, data: [String: String], req: Request) async {
        do {
            guard try await League.find(league, on: req.db)?.visibility == true,
                  try await claim(key, req: req) else { return }
            let sides = match.map { [$0.$homeTeam.id, $0.$awayTeam.id] } ?? []
            let teams = try await Team.query(on: req.db).group(.or) { group in
                group.filter(\.$league.$id == league)
                if !sides.isEmpty { group.filter(\.$id ~~ sides) }
            }.all()
            let ids = teams.compactMap(\.id)
            var owners = Set<UUID>()
            let followers = try await MatchPushNotifier.followerIDs(matchId: match?.id,
                teamIds: match == nil ? ids : sides, leagueId: league, playerIds: [], on: req.db)
            if !ids.isEmpty {
                let roster = try await Player.query(on: req.db).filter(\.$team.$id ~~ ids)
                    .filter(\.$frozenHistoryTargetID == nil).all()
                let players = Array(try await PlayerAccounts.rosterAccounts(roster, on: req.db).values)
                let managers = teams.compactMap { $0.$user.id }
                let users = try await User.query(on: req.db).group(.or) { group in
                    group.group(.and) { $0.filter(\.$type == .player).filter(\.$id ~~ players) }
                    group.group(.and) { $0.filter(\.$type == .team).filter(\.$id ~~ managers) }
                }.all(\.$id)
                owners.formUnion(users.compactMap { $0 })
            }
            let tokens = try await NotificationStream.recipients(owners, followers: followers, title: title, body: body, data: data, req: req)
            await AccountNotice.push(tokens, title: title, body: body, data: data, req: req)
        } catch { req.logger.warning("Publication notification failed: \(error)") }
    }
}
