import Fluent
import MongoKitten
import Vapor

extension PulseCommunityController {
    struct AppTipRoundRequest: Content {
        let leagueId: UUID
        let gameday: Int?
        let device: UUID
    }

    struct AppTipSubmit: Content {
        let matchId: UUID
        let device: UUID
        let homeGoals: Int
        let awayGoals: Int
    }

    struct AppTipTeam: Content {
        let name: String
        let logo: String
    }

    struct AppTipSummary: Content {
        let total: Int
        let home: Int
        let draw: Int
        let away: Int
    }

    struct AppTipState: Content {
        let open: Bool
        let void: Bool
        let actual: Score?
        let mine: Score?
        let points: Int?
        let community: AppTipSummary
    }

    struct AppTipFixture: Content {
        let id: UUID
        let kickoff: Date?
        let home: AppTipTeam
        let away: AppTipTeam
        let tip: AppTipState
    }

    struct AppTipRound: Content {
        let gamedays: [Int]
        let gameday: Int?
        let matches: [AppTipFixture]
    }

    private static func appTipKey(_ device: UUID) -> String {
        PulseStore.key("app-tips", device.uuidString)
    }

    private static func appTipState(_ match: Match, kickoff: Date?, rows: [PulseTip], key: String, now: Date) -> AppTipState {
        let void = tipIsVoid(match)
        let actual = officialTipScore(match)
        let mine = rows.first(where: { $0.deviceKey == key }).map { Score(home: $0.hs, away: $0.awayGoals) }
        let points = mine.flatMap { tip in
            actual.map { predictionPoints(tip.home, tip.away, $0.home, $0.away) }
        }
        let home = rows.filter { $0.hs > $0.awayGoals }.count
        let draw = rows.filter { $0.hs == $0.awayGoals }.count
        return .init(open: tipIsOpen(match, kickoff: kickoff, now: now), void: void, actual: actual, mine: mine,
                     points: points, community: .init(total: rows.count, home: home, draw: draw, away: rows.count - home - draw))
    }

    func appTipRound(req: Request) async throws -> AppTipRound {
        let input = try req.content.decode(AppTipRoundRequest.self)
        guard let league = try await League.find(input.leagueId, on: req.db), league.visibility == true else {
            throw Abort(.notFound)
        }
        let seasons = try await Season.query(on: req.db)
            .filter(\.$league.$id == input.leagueId)
            .filter(\.$primary == true)
            .all()
        let seasonIDs = seasons.compactMap(\.id)
        guard !seasonIDs.isEmpty else { return .init(gamedays: [], gameday: nil, matches: []) }
        let matches = try await Match.query(on: req.db)
            .filter(\.$season.$id ~~ seasonIDs)
            .with(\.$homeTeam)
            .with(\.$awayTeam)
            .all()
        let schedule = matches.map { (match: $0, kickoff: PulseStore.kickoff($0.details.date)) }
            .sorted { ($0.kickoff ?? .distantFuture, $0.match.id?.uuidString ?? "") < ($1.kickoff ?? .distantFuture, $1.match.id?.uuidString ?? "") }
        let now = Date()
        let days = Set(matches.map { $0.details.gameday }).sorted()
        let next = schedule.first(where: { Self.tipIsOpen($0.match, kickoff: $0.kickoff, now: now) })?.match.details.gameday
        let latest = schedule.last(where: { $0.kickoff.map { $0 <= now } ?? false })?.match.details.gameday
        guard let day = input.gameday ?? next ?? latest ?? days.first, days.contains(day) else {
            return .init(gamedays: days, gameday: nil, matches: [])
        }
        let round = schedule.filter { $0.match.details.gameday == day }
        let ids = round.compactMap { $0.match.id?.uuidString }
        let rows = try await PulseStore(db: req.db).collection(PulseTip.collection)
            .find(["matchId": ["$in": ids] as Document], as: PulseTip.self).allResults().get()
        let byMatch = Dictionary(grouping: rows, by: \.matchId)
        let key = Self.appTipKey(input.device)
        return try .init(gamedays: days, gameday: day, matches: round.map { match, kickoff in
            let id = try match.requireID()
            return .init(id: id, kickoff: kickoff,
                         home: .init(name: match.homeTeam.teamName, logo: match.homeTeam.logo),
                         away: .init(name: match.awayTeam.teamName, logo: match.awayTeam.logo),
                         tip: Self.appTipState(match, kickoff: kickoff, rows: byMatch[id] ?? [], key: key, now: now))
        })
    }

    func submitAppTip(req: Request) async throws -> AppTipState {
        let input = try req.content.decode(AppTipSubmit.self)
        guard (0...20).contains(input.homeGoals), (0...20).contains(input.awayGoals) else {
            throw Abort(.badRequest, reason: "Tore müssen zwischen 0 und 20 liegen.")
        }
        let (match, season, league) = try await publicMatch(input.matchId, req: req)
        guard season.primary == true else { throw Abort(.notFound) }
        let store = PulseStore(db: req.db)
        let collection = try store.collection(PulseTip.collection)
        let key = Self.appTipKey(input.device)
        let id = PulseStore.key(input.matchId.uuidString, key)

        // Retries return the saved tip, including when a previous response was lost at kickoff.
        var latest = match
        if try await collection.findOne(["_id": id], as: PulseTip.self).get() == nil {
            let home = try await match.$homeTeam.get(on: req.db)
            let away = try await match.$awayTeam.get(on: req.db)
            guard let current = try await Match.find(input.matchId, on: req.db),
                  current.$season.id == season.id,
                  let kickoff = PulseStore.kickoff(current.details.date),
                  Self.tipIsOpen(current, kickoff: kickoff, now: Date()) else {
                throw Abort(.conflict, reason: "Die Tippfrist ist abgelaufen.")
            }
            latest = current
            let row = PulseTip(id: id, matchId: input.matchId, deviceKey: key, nick: "Anonym",
                               league: league.code ?? "", seasonId: season.id, hs: input.homeGoals, awayGoals: input.awayGoals,
                               kickoff: kickoff, home: home.teamName, away: away.teamName, homeLogo: home.logo, awayLogo: away.logo,
                               updatedAt: Date(), notified: true, anonymous: true)
            try await store.save(row, collection: PulseTip.collection, id: id, insertOnly: true)
        }
        let rows = try await collection.find(["matchId": input.matchId.uuidString], as: PulseTip.self).allResults().get()
        return Self.appTipState(latest, kickoff: PulseStore.kickoff(latest.details.date), rows: rows, key: key, now: Date())
    }
}
