import Vapor
import Fluent
import MongoKitten

extension TeamChat {
    private static let settings = "team_chat_lineup_settings"

    struct LineupSettings: Content {
        let selfManaged: Bool
    }

    struct FixturePlayer: Content {
        let id: UUID
        let name: String
        let number: Int
        let image: String?
        let eligibility: PlayerEligibility?

        init(_ player: PlayerOverview) {
            id = player.id
            name = player.name
            number = player.number
            image = player.image
            eligibility = player.eligibility
        }
    }

    struct ChatFixture: Content {
        let id: UUID
        let home: PlayerAccounts.Club
        let away: PlayerAccounts.Club
        let date: Date
        let location: String?
        let stadium: UUID?
        let jersey: String?
        let homeLineup: [FixturePlayer]
        let awayLineup: [FixturePlayer]
        let fixtureSuspendedPlayerIds: [UUID]
        let viewerId: UUID?
        let joined: Bool
        let canJoin: Bool
        let restriction: String?
    }

    struct NextMatch: Content {
        let fixture: ChatFixture?
    }

    static func selfManagedLineup(_ team: UUID, req: Request) async throws -> Bool {
        let root = try await ClubEntry.find(team, on: req.db)?.root ?? team
        let row = try await store(req).collection(settings).findOne(["_id": root.uuidString]).get()
        return row?["selfManaged"] as? Bool ?? false
    }

    @Sendable static func lineupSettings(_ req: Request) async throws -> LineupSettings {
        let m = try await member(req, requireEnabled: false, competition: true)
        guard try req.auth.require(User.self).type == .team else { throw Abort(.forbidden) }
        return try await LineupSettings(selfManaged: selfManagedLineup(m.team, req: req))
    }

    @Sendable static func updateLineupSettings(_ req: Request) async throws -> LineupSettings {
        let m = try await member(req, requireEnabled: false, competition: true)
        guard try req.auth.require(User.self).type == .team else { throw Abort(.forbidden) }
        let input = try req.content.decode(LineupSettings.self)
        let root = try await ClubEntry.find(m.team, on: req.db)?.root ?? m.team
        let result = try await store(req).collection(settings)
            .upsert(["$set": ["selfManaged": input.selfManaged] as Document], where: ["_id": root.uuidString]).get()
        try MongoCommentaryStore.check(result)
        return input
    }

    @Sendable static func nextMatch(_ req: Request) async throws -> NextMatch {
        let m = try await member(req, requireEnabled: false, competition: true)
        let requestedID = req.query[UUID.self, at: "match_id"]
        guard let match = try await DisciplinarySuspensions(db: req.db).nextFixture(for: m.team),
              let date = match.details.date else { return NextMatch(fixture: nil) }
        let id = try match.requireID()
        guard requestedID == nil || requestedID == id else { return NextMatch(fixture: nil) }
        let home = try await match.$homeTeam.get(on: req.db)
        let away = try await match.$awayTeam.get(on: req.db)
        let homeLineup = match.homeBlanket?.players ?? []
        let awayLineup = match.awayBlanket?.players ?? []
        let isHome = home.id == m.team
        let ownKit = isHome ? home.trikot : away.trikot
        let opponentKit = isHome ? away.trikot : home.trikot
        let opponentDress = isHome ? match.awayBlanket?.dress : match.homeBlanket?.dress
        let ownDress = isHome ? match.homeBlanket?.dress : match.awayBlanket?.dress
        let defaultDress = isHome ? ownKit.home : ownKit.away
        var oppositeDress: String?
        if let opponentDress = opponentDress?.trimmingCharacters(in: .whitespacesAndNewlines),
           !opponentDress.isEmpty, opponentKit.home != opponentKit.away {
            if opponentDress == opponentKit.home { oppositeDress = ownKit.away }
            if opponentDress == opponentKit.away { oppositeDress = ownKit.home }
        }
        let jersey = [oppositeDress, ownDress, defaultDress]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        var viewerID: UUID?
        var joined = false
        var restriction: String?
        let isPlayer = try req.auth.require(User.self).type == .player
        if isPlayer {
            let player = try await PlayerAccounts.teamPlayer(req, teamID: m.team)
            let playerID = try player.requireID()
            viewerID = playerID
            let lineup = isHome ? homeLineup : awayLineup
            joined = lineup.contains { $0.id == playerID }
            if try await !selfManagedLineup(m.team, req: req) {
                restriction = "Die Mannschaftsleitung verwaltet die Aufstellung."
            } else if !joined {
                if lineup.count >= 12 {
                    restriction = "Die Aufstellung ist voll."
                } else {
                    do { try await PlayerAccounts.validateEntry(player, match: match, date: date, db: req.db) }
                    catch let error as Abort where error.status == .forbidden { restriction = error.reason }
                }
            }
        }
        let suspended = try await DisciplinarySuspensions(db: req.db).playersBlocked(for: id)
        let blocked = Set(suspended)
        let profiles = try await LineupProfiles.load(homeLineup + awayLineup, on: req.db).get()
        return try NextMatch(fixture: ChatFixture(id: id, home: PlayerAccounts.Club(home), away: PlayerAccounts.Club(away),
            date: date, location: match.details.location, stadium: match.details.stadium, jersey: jersey,
            homeLineup: profiles.resolved(homeLineup, suspended: blocked).map(FixturePlayer.init),
            awayLineup: profiles.resolved(awayLineup, suspended: blocked).map(FixturePlayer.init),
            fixtureSuspendedPlayerIds: suspended,
            viewerId: viewerID, joined: joined, canJoin: isPlayer && !joined && restriction == nil, restriction: restriction))
    }

    @Sendable static func leaveNextMatch(_ req: Request) async throws -> HTTPStatus {
        _ = try await member(req, requireEnabled: false, competition: true)
        return try await PlayerAccounts.edit(req, number: nil)
    }

    @Sendable static func joinNextMatch(_ req: Request) async throws -> HTTPStatus {
        _ = try await member(req, requireEnabled: false, competition: true)
        return try await PlayerAccounts.edit(req, number: nil, joinOnly: true)
    }
}
