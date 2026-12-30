import Vapor
import Fluent
import MongoKitten

struct TickerEvent: Content, Equatable {
    let eventID, playerID, assistID: String
    let minute, half, home, away: Int
    let type, player, team, number, assist: String
    let image, logo: String?
    let ownGoal, homeCredit: Bool

    static func timeline(_ match: Match, events: [MatchEvent]) -> [Self] {
        let assists = Dictionary(grouping: events.filter { $0.type == .assist }, by: { $0.goalEventId })
        var home = 0, away = 0
        return events.filter { [.goal, .redCard, .yellowRedCard].contains($0.type) }
            .sorted { ($0.halfNumber, $0.minute, $0.tickerRecordedAt ?? .distantPast) <
                      ($1.halfNumber, $1.minute, $1.tickerRecordedAt ?? .distantPast) }
            .compactMap { event in
                guard let id = event.id, let side = TeamStatisticsService.scoringAssignment(for: event, in: match) else { return nil }
                let goal = event.type == .goal, own = goal && event.ownGoal == true
                let credit = side == .home
                if goal { if credit { home += 1 } else { away += 1 } }
                let sheet = credit != own ? match.homeBlanket : match.awayBlanket
                let player = sheet?.players.first { $0.id == event.$player.id }
                let assist = goal && !own ? assists[id]?.first : nil
                return Self(eventID: id.uuidString, playerID: event.$player.id?.uuidString ?? "",
                    assistID: assist?.$player.id?.uuidString ?? "", minute: event.minute, half: event.halfNumber,
                    home: home, away: away, type: event.type.rawValue, player: player?.name ?? event.name ?? "",
                    team: sheet?.name ?? (credit != own ? "Heimteam" : "Gastteam"),
                    number: player.map { String($0.number) } ?? event.number ?? "",
                    assist: assist?.name ?? "", image: player?.image ?? event.image, logo: sheet?.logo,
                    ownGoal: own, homeCredit: credit)
            }
    }

    func options(previous: [Self]) -> [String] {
        let score = "\(home):\(away)"
        let who = player.isEmpty ? team : player
        if type != "goal" {
            let card = type == "redCard" ? "Rot" : "Gelb-Rot"
            if player.isEmpty { return ["\(card) bei \(team)! Es bleibt beim \(score)."] }
            return ["\(card) für \(who). Beim Stand von \(score) ist die Partie für \(who) vorbei.",
                    "Platzverweis bei \(team)! \(who) sieht \(card)."]
        }
        let margin = homeCredit ? home - away : away - home
        if ownGoal {
            return ["Eigentor bei \(team)! Damit steht es \(score).",
                    "\(score) – ausgerechnet ein Eigentor verändert den Spielstand."]
        }
        let goals = previous.filter { $0.type == "goal" && !$0.ownGoal }
        let count = goals.filter { $0.playerID == playerID }.count + 1
        var lines = [String]()
        if !playerID.isEmpty && !player.isEmpty && count > 1 {
            lines.append(count == 2 ? "Doppelpack! \(who) trifft zum \(score)." :
                "\(who) zum \(count). Mal! Der neue Spielstand lautet \(score).")
            if count == 3 { lines.append("Dreierpack für \(who)! Jetzt steht es \(score).") }
        }
        if !assist.isEmpty {
            let pair = goals.filter { $0.playerID == playerID && $0.assistID == assistID }.count + 1
            if !playerID.isEmpty && !assistID.isEmpty && pair > 1 {
                lines.append("Schon zum \(pair). Mal legt \(assist) für \(who) auf! \(score).")
            }
            lines.append("Vorlage von \(assist), Tor von \(who) – \(score)!")
        }
        if home + away == 1 {
            lines += ["\(who) erzielt das erste Tor – \(score)!", "Der erste Treffer gehört \(team)! \(who) erzielt das \(score)."]
        } else if margin == 0 {
            lines.append("Alles wieder offen! \(who) gleicht zum \(score) aus.")
            if previous.contains(where: { (homeCredit ? $0.away - $0.home : $0.home - $0.away) >= 2 }) {
                lines.append("Der Rückstand ist aufgeholt! \(who) stellt auf \(score).")
            }
        } else if margin == 1 {
            lines.append(half == 2 && minute >= 45 ? "Was für ein Zeitpunkt! \(who) bringt \(team) kurz vor Schluss in Führung – \(score)!" : "Jetzt führt \(team)! \(who) trifft zum \(score).")
        } else if margin == -1 {
            lines.append("Nur noch ein Tor fehlt zum Ausgleich! \(who) verkürzt auf \(score).")
        } else {
            lines += ["\(who) \(margin > 0 ? "erhöht" : "verkürzt") auf \(score).", "Treffer für \(team)! \(who) stellt auf \(score)."]
        }
        return lines
    }
}

struct TickerLine: Content {
    let event: TickerEvent
    let text: String
}

enum LiveTicker {
    static let collection = "live_ticker"
    static var enabled: Bool { Environment.get("LIVE_TICKER_ENABLED") != "false" }
    struct Feed: Codable {
        let _id: String
        let revision: String
        let lines: [TickerLine]?
        let pregame: [String]?
    }

    static func enqueue(_ id: UUID, on db: Database) async {
        guard enabled else { return }
        do {
            try await MongoCommentaryStore(database: db).update(collection, query: ["_id": id.uuidString],
                changes: ["$set": ["revision": UUID().uuidString, "due": Date().addingTimeInterval(7)] as Document], upsert: true)
        } catch { db.logger.error("Ticker scheduling failed for \(id)") }
    }

    static func valid(_ lines: [TickerLine], _ events: [TickerEvent]) -> [TickerLine] {
        zip(lines, events).prefix { $0.event == $1 }.map { $0.0 }
    }

    static func read(req: Request) async throws -> [TickerLine] {
        guard enabled, let id = req.parameters.get("id", as: UUID.self),
              let feed = try await MongoCommentaryStore(database: req.db).collection(collection)
                .findOne(["_id": id.uuidString], as: Feed.self).get(),
              let match = try await Match.find(id, on: req.db), match.status != .pending else { return [] }
        let events = try await MatchEvent.query(on: req.db).filter(\.$match.$id == id).all()
        return valid(feed.lines ?? [], TickerEvent.timeline(match, events: events)).reversed()
    }
}
