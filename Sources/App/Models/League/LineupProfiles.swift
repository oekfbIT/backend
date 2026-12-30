import Fluent
import Vapor

// Resolve both sides (or an entire fixture list) in one query, only for responses.
struct LineupProfiles {
    struct Profile {
        let image: String?
        let eligibility: PlayerEligibility
    }

    let byID: [UUID: Profile]

    static func load(_ players: [PlayerOverview], on db: Database) -> EventLoopFuture<LineupProfiles> {
        let ids = Set(players.map(\.id))
        guard !ids.isEmpty else { return db.eventLoop.makeSucceededFuture(Self(byID: [:])) }
        return Player.query(on: db).filter(\.$id ~~ Array(ids))
            .field(\.$id).field(\.$image).field(\.$eligibility)
            .all().map { rows in
                var profiles: [UUID: Profile] = [:]
                for row in rows {
                    if let id = row.id {
                        profiles[id] = Profile(image: row.image, eligibility: row.eligibility)
                    }
                }
                return Self(byID: profiles)
            }
    }

    func resolved(_ players: [PlayerOverview], suspended: Set<UUID> = []) -> [PlayerOverview] {
        players.map { stored in
            var player = stored
            let profile = byID[player.id]
            player.image = profile?.image
            player.eligibility = suspended.contains(player.id) ? .Gesperrt : profile?.eligibility
            return player
        }
    }

    static func refresh(_ matches: [Match], on db: Database) -> EventLoopFuture<[Match]> {
        let players = matches.flatMap { ($0.homeBlanket?.players ?? []) + ($0.awayBlanket?.players ?? []) }
        return load(players, on: db).map { profiles in
            for match in matches {
                if let home = match.homeBlanket { match.homeBlanket?.players = profiles.resolved(home.players) }
                if let away = match.awayBlanket { match.awayBlanket?.players = profiles.resolved(away.players) }
            }
            return matches
        }
    }

    static func refresh(_ match: Match, on db: Database) -> EventLoopFuture<Match> {
        refresh([match], on: db).map { _ in match }
    }
}
