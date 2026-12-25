import Fluent
import MongoKitten
import Vapor

struct PulseTip: Codable {
    static let collection = "pulse_predictions"
    let id: String
    let matchId: UUID
    let deviceKey: String
    let nick: String
    let league: String
    let seasonId: UUID?
    let hs: Int
    let awayGoals: Int
    let kickoff: Date
    let home: String
    let away: String
    let homeLogo: String
    let awayLogo: String
    let updatedAt: Date
    var notified: Bool
    var legacyHome: Int? = nil
    var legacyAway: Int? = nil
    var legacyPoints: Int? = nil
    var legacyVoid: Bool? = nil
    var anonymous: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case id = "_id", matchId, deviceKey, nick, league, seasonId, hs, awayGoals, kickoff, home, away, homeLogo, awayLogo, updatedAt, notified, legacyHome, legacyAway, legacyPoints, legacyVoid, anonymous
    }
}

extension PulseCommunityController {
    struct TipRequest: Content {
        let route: String
        let matchId: UUID?
        let device: String?
        let nick: String?
        let hs: Int?
        let `as`: Int?
        let league: String?
        let period: String?
    }
    struct LegacyTip: Content {
        let matchId: UUID
        let device: String
        let nick: String
        let league: String?
        let hs: Int
        let `as`: Int
        let kickoff: Date
        let home: String?
        let away: String?
        let homeLogo: String?
        let awayLogo: String?
        let rhs: Int?
        let ras: Int?
        let points: Int?
        let notified: Bool?
        let void: Bool?
        let updatedAt: Date?
    }
    struct TipPublic: Content {
        let matchId: UUID; let league: String; let hs: Int; let `as`: Int; let nick: String; let kickoff: Date
        let home: String; let away: String; let homeLogo: String; let awayLogo: String
        let rhs: Int?; let ras: Int?; let points: Int?; let void: Bool
    }
    struct TipMine: Content { let hs: Int; let `as`: Int; let nick: String; let points: Int?; let void: Bool }
    struct TipAverage: Content { let hs: Double?; let `as`: Double? }
    struct TipStats: Content { let n: Int; let home: Int; let away: Int; let draw: Int; let avg: TipAverage; let mine: TipMine? }
    struct LeaderboardEntry: Content { let rank: Int; let nick: String; let points: Int; let tips: Int; let exact: Int; let me: Bool }
    struct Leaderboard: Content { let rows: [LeaderboardEntry]; let me: LeaderboardEntry?; let players: Int }
    struct Participant {
        let key: String; var nick: String; var updatedAt: Date; var points = 0; var tips = 0; var exact = 0
    }

    static func predictionPoints(_ h: Int, _ a: Int, _ rh: Int, _ ra: Int) -> Int {
        if h == rh && a == ra { return 4 }
        if h - a == rh - ra { return 3 }
        if (h - a).signum() == (rh - ra).signum() { return 2 }
        return 0
    }
    static func deviceKey(_ device: String?) throws -> String {
        guard let device, device.range(of: #"^[A-Za-z0-9-]{16,64}$"#, options: .regularExpression) != nil else { throw Abort(.badRequest, reason: "Ungültige Gerätekennung.") }
        return PulseStore.key(device)
    }
    static func validateTip(hs: Int, away: Int, nick: String) throws -> String {
        let sanitized = nick.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[<>"'`&\\\p{Cc}]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (0...20).contains(hs), (0...20).contains(away), (2...20).contains(sanitized.count) else { throw Abort(.badRequest, reason: "Tore 0–20 und Spitzname 2–20 Zeichen.") }
        return sanitized
    }

    func publicMatch(_ id: UUID, req: Request) async throws -> (Match, Season, League) {
        guard let match = try await Match.find(id, on: req.db), let sid = match.$season.id,
              let season = try await Season.find(sid, on: req.db), let lid = season.$league.id,
              let league = try await League.find(lid, on: req.db), league.visibility == true else { throw Abort(.notFound) }
        return (match, season, league)
    }

    static func tipIsOpen(_ match: Match, kickoff: Date?, now: Date) -> Bool {
        match.status == .pending && (kickoff.map { $0 > now } ?? false)
    }

    static func officialTipScore(_ match: Match) -> Score? {
        [.completed, .submitted, .done].contains(match.status) ? match.score : nil
    }

    static func tipIsVoid(_ match: Match) -> Bool {
        match.status == .cancelled || match.status == .abbgebrochen
    }
    private func tipRecord(req: Request, input: TipRequest) async throws -> TipPublic {
        guard let id = input.matchId, let h = input.hs, let a = input.as, let nick = input.nick else { throw Abort(.badRequest) }
        let key = try Self.deviceKey(input.device)
        let name = try Self.validateTip(hs: h, away: a, nick: nick)
        let (match, season, league) = try await publicMatch(id, req: req)
        guard let kickoff = PulseStore.kickoff(match.details.date), Self.tipIsOpen(match, kickoff: kickoff, now: Date()) else { throw Abort(.conflict, reason: "Die Tippfrist ist abgelaufen.") }
        let home = try await match.$homeTeam.get(on: req.db)
        let away = try await match.$awayTeam.get(on: req.db)
        let recordID = PulseStore.key(id.uuidString, key)
        let row = PulseTip(id: recordID, matchId: id, deviceKey: key, nick: name, league: league.code ?? "", seasonId: season.id, hs: h, awayGoals: a, kickoff: kickoff,
            home: home.teamName, away: away.teamName, homeLogo: home.logo, awayLogo: away.logo, updatedAt: Date(), notified: false)
        // Catch a start/status change while loading related records. The score is validated against the official match on every read.
        guard let latest = try await Match.find(id, on: req.db),
              Self.tipIsOpen(latest, kickoff: PulseStore.kickoff(latest.details.date), now: Date()) else {
            throw Abort(.conflict, reason: "Die Tippfrist ist abgelaufen.")
        }
        try await PulseStore(db: req.db).save(row, collection: PulseTip.collection, id: recordID)
        return Self.project(row, match: latest)
    }

    static func project(_ tip: PulseTip, match: Match?) -> TipPublic {
        let score = match.flatMap(officialTipScore)
        let h = match == nil ? tip.legacyHome : score?.home
        let a = match == nil ? tip.legacyAway : score?.away
        let void = match?.status == .cancelled || (match == nil && (tip.legacyVoid ?? (tip.legacyPoints == nil)))
        let points = void ? nil : h.flatMap { rh in a.map { predictionPoints(tip.hs, tip.awayGoals, rh, $0) } } ?? (match == nil ? tip.legacyPoints : nil)
        return .init(matchId: tip.matchId, league: tip.league, hs: tip.hs, as: tip.awayGoals, nick: tip.nick,
            kickoff: PulseStore.kickoff(match?.details.date) ?? tip.kickoff, home: tip.home, away: tip.away, homeLogo: tip.homeLogo, awayLogo: tip.awayLogo, rhs: h, ras: a, points: points, void: void)
    }
    private func projections(_ tips: [PulseTip], req: Request) async throws -> [TipPublic] {
        let ids = Array(Set(tips.map(\.matchId)))
        var matches: [UUID: Match] = [:]
        for start in stride(from: 0, to: ids.count, by: 300) {
            let list = Array(ids[start..<min(start + 300, ids.count)])
            for match in try await Match.query(on: req.db).filter(\.$id ~~ list).all() {
                if let id = match.id { matches[id] = match }
            }
        }
        return tips.map { Self.project($0, match: matches[$0.matchId]) }
    }
    func tips(req: Request) async throws -> Response {
        let input = try req.content.decode(TipRequest.self)
        let store = PulseStore(db: req.db)
        let collection = try store.collection(PulseTip.collection)
        switch input.route {
        case "tip": return try await tipRecord(req: req, input: input).encodeResponse(for: req)
        case "mine", "notify":
            let key = try Self.deviceKey(input.device)
            var filter: Document = ["deviceKey": key]
            if input.route == "notify" { filter["notified"] = false }
            let records = try await collection.find(filter, as: PulseTip.self).sort(["kickoff": -1]).limit(300).allResults().get()
            let results = try await projections(records, req: req)
            if input.route == "mine" { return try await results.encodeResponse(for: req) }
            // Legacy browser notification delivery claims only the caller's own device results.
            var claimed: [TipPublic] = []
            for (record, result) in zip(records, results) where result.points != nil || result.void {
                let update = try await collection.findOneAndUpdate(where: ["_id": record.id, "notified": false], to: ["$set": ["notified": true] as Document]).execute().get()
                guard update.ok == 1 else { throw update }
                if update.value != nil, !result.void, result.kickoff > Date().addingTimeInterval(-3 * 86400) { claimed.append(result) }
            }
            return try await claimed.encodeResponse(for: req)
        case "matchStats":
            guard let id = input.matchId else { throw Abort(.badRequest) }
            let (match, _, _) = try await publicMatch(id, req: req)
            let rows = try await collection.find(["matchId": id.uuidString], as: PulseTip.self).allResults().get()
            let projected = rows.map { Self.project($0, match: match) }
            let valid = projected.filter { !$0.void }
            let n = valid.count
            func percentage(_ count: Int) -> Int { n == 0 ? 0 : Int((Double(count) * 100 / Double(n)).rounded()) }
            let home = percentage(valid.filter { $0.hs > $0.as }.count), away = percentage(valid.filter { $0.hs < $0.as }.count)
            let draw = n == 0 ? 0 : max(0, 100-home-away)
            let key = try? Self.deviceKey(input.device)
            let mine = zip(rows, projected).first { $0.0.deviceKey == key }.map { TipMine(hs: $0.1.hs, as: $0.1.as, nick: $0.1.nick, points: $0.1.points, void: $0.1.void) }
            func mean(_ vals: [Int]) -> Double? { vals.isEmpty ? nil : (Double(vals.reduce(0,+)) * 10 / Double(vals.count)).rounded() / 10 }
            return try await TipStats(n: n, home: home, away: away, draw: draw, avg: .init(hs: mean(valid.map(\.hs)), as: mean(valid.map(\.as))), mine: mine).encodeResponse(for: req)
        case "leaderboard": return try await leaderboard(input: input, req: req).encodeResponse(for: req)
        default: throw Abort(.badRequest)
        }
    }
    private func leaderboard(input: TipRequest, req: Request) async throws -> Leaderboard {
        var filter: Document = ["anonymous": ["$ne": true] as Document]
        if let league = input.league, !league.isEmpty { filter["league"] = league }
        let rows = try await PulseStore(db: req.db).collection(PulseTip.collection).find(filter, as: PulseTip.self).allResults().get()
        let projected = try await projections(rows, req: req)
        let activeSeasons = Set(try await Season.query(on: req.db).filter(\.$primary == true).all().compactMap(\.id))
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        var participants: [String: Participant] = [:]
        for (row, result) in zip(rows, projected) {
            guard let points = result.points, !result.void else { continue }
            if input.period == "week" && result.kickoff < cutoff { continue }
            if input.period != "week", let sid = row.seasonId, !activeSeasons.contains(sid) { continue }
            var person = participants[row.deviceKey] ?? .init(key: row.deviceKey, nick: row.nick, updatedAt: row.updatedAt)
            if row.updatedAt > person.updatedAt { person.nick = row.nick; person.updatedAt = row.updatedAt }
            person.points += points; person.tips += 1; person.exact += points == 4 ? 1 : 0
            participants[row.deviceKey] = person
        }
        let sorted = participants.values.sorted {
            if $0.points != $1.points { return $0.points > $1.points }
            if $0.exact != $1.exact { return $0.exact > $1.exact }
            if $0.tips != $1.tips { return $0.tips < $1.tips }
            return ($0.nick, $0.key) < ($1.nick, $1.key)
        }
        let current = try? Self.deviceKey(input.device)
        var rank = 0, lastScore: (Int, Int)? = nil
        let list = sorted.enumerated().map { index, person -> LeaderboardEntry in
            if lastScore?.0 != person.points || lastScore?.1 != person.exact { rank = index+1; lastScore = (person.points, person.exact) }
            return .init(rank: rank, nick: person.nick, points: person.points, tips: person.tips, exact: person.exact, me: person.key == current)
        }
        return .init(rows: Array(list.prefix(50)), me: list.first(where: \.me), players: list.count)
    }
    func importTips(req: Request) async throws -> ImportReceipt {
        let rows = try req.content.decode([LegacyTip].self)
        guard rows.count <= 500 else { throw Abort(.badRequest) }
        let store = PulseStore(db: req.db)
        for old in rows {
            let key = try Self.deviceKey(old.device)
            let nick = try Self.validateTip(hs: old.hs, away: old.as, nick: old.nick)
            let match = try await Match.find(old.matchId, on: req.db)
            let id = PulseStore.key(old.matchId.uuidString, key)
            var tip = PulseTip(id: id, matchId: old.matchId, deviceKey: key, nick: nick, league: old.league ?? "", seasonId: match?.$season.id,
                hs: old.hs, awayGoals: old.as, kickoff: old.kickoff, home: old.home ?? "", away: old.away ?? "", homeLogo: old.homeLogo ?? "", awayLogo: old.awayLogo ?? "", updatedAt: old.updatedAt ?? old.kickoff, notified: old.notified ?? false)
            tip.legacyHome = old.rhs; tip.legacyAway = old.ras; tip.legacyPoints = old.points; tip.legacyVoid = old.void
            try await store.save(tip, collection: PulseTip.collection, id: id, insertOnly: true)
        }
        return .init(accepted: rows.count)
    }
}
