import Fluent
import MongoKitten
import Vapor

/// Capture before merge, because Match.merge mutates the original model.
struct FixtureNotice {
    let details: MatchDetails
    let referee: UUID?
    let status: GameStatus

    init(_ match: Match) {
        details = match.details
        referee = match.$referee.id
        status = match.status
    }

    static func change(from before: MatchDetails, to after: MatchDetails) -> String? {
        let time = before.date != after.date
        let venue = before.stadium != after.stadium || before.location != after.location
        if time && venue { return "Spielzeit und Spielort geändert" }
        if time { return "Spielzeit geändert" }
        return venue ? "Spielort geändert" : nil
    }

    func saved(_ match: Match, req: Request) async {
        if status != match.status && [.cancelled, .abbgebrochen].contains(match.status) {
            await Self.announce(match, title: match.status == .cancelled ? "Spiel abgesagt" : "Spiel abgebrochen", req: req)
            return
        }
        guard status == .pending, match.status == .pending,
              (match.details.date ?? details.date ?? .distantPast) >= Date() else { return }
        let title = Self.change(from: details, to: match.details)
        if let title { await Self.announce(match, title: title, req: req) }
        if referee != match.$referee.id {
            await Self.refereeEmail(referee, match: match, title: "Spieleinteilung aufgehoben", req: req)
            if title == nil {
                await Self.refereeEmail(match.$referee.id, match: match, title: "Neue Spieleinteilung", req: req)
            }
        }
    }

    static func refereeEmail(_ referee: UUID?, match: Match, title: String, req: Request) async {
        guard let referee, let id = match.id else { return }
        do {
            guard let ref = try await Referee.find(referee, on: req.db),
                  let user = try await ref.$user.get(on: req.db), user.type == .referee else { return }
            _ = await NotificationStream.record([NotificationStream.account(try user.requireID())], title: title,
                body: "\(match.details.gameday). Spieltag · \(EmailController().formatDate(match.details.date))",
                data: ["type": "match.assignment", "path": "/match/\(id)"], req: req)
            await AccountNotice.email(user.email, title: title,
                body: "\(title) · \(match.details.gameday). Spieltag · \(EmailController().formatDate(match.details.date))",
                action: "https://oekfb.eu/#/match/\(id)", req: req)
        } catch { req.logger.warning("Referee notification lookup failed") }
    }

    static func announce(_ match: Match, title: String, req: Request, sendMail: Bool = true) async {
        guard let id = match.id else { return }
        let teams = [match.$homeTeam.id, match.$awayTeam.id]
        let home = try? await Team.find(teams[0], on: req.db)
        let away = try? await Team.find(teams[1], on: req.db)
        let fixture = "\(home?.teamName ?? "Heimteam") – \(away?.teamName ?? "Gastteam")"
        let time = match.details.date.map { EmailController().formatDate($0) } ?? "Termin offen"
        let body = "\(fixture) · \(time)"
        let lineup = (match.homeBlanket?.players ?? []).map(\.id) + (match.awayBlanket?.players ?? []).map(\.id)
        var followers = Set<String>()
        do {
            let league = try await match.$season.get(on: req.db)?.$league.id
            followers.formUnion(try await MatchPushNotifier.followerIDs(matchId: id, teamIds: teams,
                leagueId: league, playerIds: lineup, on: req.db))
        } catch { req.logger.warning("Fixture follow lookup failed") }
        var owners = Set([home?.$user.id, away?.$user.id].compactMap { $0 })
        if !lineup.isEmpty {
            do {
                let current = try await Player.query(on: req.db).filter(\.$id ~~ lineup)
                    .filter(\.$team.$id ~~ teams).filter(\.$frozenHistoryTargetID == nil).all()
                owners.formUnion(try await PlayerAccounts.rosterAccounts(current, on: req.db).values)
            } catch { req.logger.warning("Fixture lineup lookup failed") }
        }
        var recipients = Set<String>()
        do { recipients = try await NotificationStream.recipients(owners, followers: followers, title: title, body: body,
            data: ["type": "follow.match.updated", "matchId": id.uuidString, "path": "/match/\(id)"], req: req) }
        catch { req.logger.warning("Fixture device lookup failed") }
        await AccountNotice.push(recipients, title: title, body: body,
            data: ["type": "follow.match.updated", "matchId": id.uuidString, "path": "/match/\(id)"], req: req)
        guard sendMail else { return }
        var sent = Set<String>()
        for team in teams {
            if let manager = await AccountNotice.team(team, req: req), sent.insert(manager.email.lowercased()).inserted {
                await AccountNotice.email(manager.email, title: title, body: "\(title)\n\(body)",
                    action: "https://oekfb.eu/#/match/\(id)", req: req)
            }
        }
        await refereeEmail(match.$referee.id, match: match, title: title, req: req)
    }
}
