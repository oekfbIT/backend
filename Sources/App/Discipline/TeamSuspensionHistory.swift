import Crypto
import Fluent
import MongoKitten
import Vapor

extension DisciplineRoutes {
    struct TeamSuspensionHistoryItem: Content {
        let id: String
        let playerId: UUID
        let playerName: String
        let playerNumber: String
        let playerImage: String?
        let source: String
        let status: PublicSuspension.Status
        let startsAt: Date?
        let endsAt: Date?
        let matchCount: Int?
        let remainingMatches: Int?
        let caseId: UUID?
        let fixtures: [PublicSuspension.Fixture]
    }

    @Sendable
    static func teamSuspensionHistory(req: Request) async throws -> [TeamSuspensionHistoryItem] {
        let teamID = try req.parameters.require("teamID", as: UUID.self)
        _ = try await ApplicationAccess.requireTeam(teamID, req: req)
        let players = try await Player.query(on: req.db).filter(\.$team.$id == teamID).all()
        let byPlayer = Dictionary(uniqueKeysWithValues: players.compactMap { player in player.id.map { ($0, player) } })
        let store = DisciplinarySuspensions(db: req.db)
        var records = try await store.rosterHistoryRecords(playerIDs: Array(byPlayer.keys))
        let recorded = Dictionary(grouping: records, by: \.playerId)
        for (id, player) in byPlayer {
            if let end = player.blockdate, !(recorded[id] ?? []).contains(where: { $0.endsAt == end }) {
                records.append(.init(id: "legacy:\(id):\(end.timeIntervalSince1970)", playerId: id,
                                     caseId: nil, source: "legacy", startsAt: nil, endsAt: end))
            } else if player.blockdate == nil && player.eligibility == .Gesperrt && player.staffBlockdate == nil && player.staffMatchSuspended != true,
                      !(recorded[id] ?? []).contains(where: { $0.startsAt == nil && $0.endsAt == nil && $0.matchCount == nil }) {
                records.append(.init(id: "legacy:\(id):undated", playerId: id,
                                     caseId: nil, source: "legacy", startsAt: nil, endsAt: nil))
            }
        }

        // Case IDs are private. Only expose links for subjects this team is allowed to see.
        let visibleCases = try await teamCases(req: req)
        let casePlayers = Dictionary(uniqueKeysWithValues: visibleCases.map { ($0.id, Set($0.subjects.map(\.playerId))) })
        let matches = try await Match.query(on: req.db)
            .group(.or) { query in
                query.filter(\.$homeTeam.$id == teamID)
                query.filter(\.$awayTeam.$id == teamID)
            }.with(\.$homeTeam).with(\.$awayTeam).all()
        let seasonIDs = Set(matches.compactMap { $0.$season.id })
        let seasons = seasonIDs.isEmpty ? [] : try await Season.query(on: req.db).filter(\.$id ~~ Array(seasonIDs)).all()
        let leagueBySeason = Dictionary(uniqueKeysWithValues: seasons.compactMap { season -> (UUID, UUID)? in
            guard let id = season.id, let league = season.$league.id else { return nil }
            return (id, league)
        })
        let matchIDs = Set(matches.compactMap(\.id))
        let now = Date()
        var result: [TeamSuspensionHistoryItem] = []
        for record in records {
            guard let player = byPlayer[record.playerId] else { continue }
            let remaining = try await store.remaining(for: record, at: now)
            let status = suspensionHistoryStatus(record, remaining: remaining, eligibility: player.eligibility, now: now, legacyNow: .viennaNow)
            let caseID = record.caseId.flatMap { casePlayers[$0]?.contains(record.playerId) == true ? $0 : nil }
            // Avoid attributing an old team's fixtures to a current member after a transfer.
            let automaticOrigin = ClientController.automaticSuspensionOrigin(record)
            let fixtureScope = record.teamId == teamID || caseID != nil || record.matchIds != nil || automaticOrigin.map(matchIDs.contains) == true
            let scopedMatches = matches.filter { match in
                guard let leagueID = record.leagueId else { return true }
                return match.$season.id.flatMap { leagueBySeason[$0] } == leagueID
            }
            let fixtures = fixtureScope ? ClientController.publicBlockedFixtures(record, matches: scopedMatches, now: now) : []
            let id = SHA256.hash(data: Data(record.id.utf8)).map { String(format: "%02x", $0) }.joined()
            result.append(.init(id: id, playerId: record.playerId, playerName: player.name, playerNumber: player.number,
                                playerImage: player.image, source: record.source, status: status,
                                startsAt: record.startsAt, endsAt: ClientController.publicSuspensionEnd(record),
                                matchCount: record.matchCount, remainingMatches: remaining, caseId: caseID,
                                fixtures: fixtures.compactMap { match in
                guard let id = match.id else { return nil }
                return .init(id: id, gameday: match.details.gameday, date: match.details.date,
                             home: match.homeBlanket?.name ?? match.homeTeam.teamName,
                             away: match.awayBlanket?.name ?? match.awayTeam.teamName)
            }))
        }
        return result.sorted { ($0.startsAt ?? $0.endsAt ?? .distantPast) > ($1.startsAt ?? $1.endsAt ?? .distantPast) }
    }

    static func suspensionHistoryStatus(_ record: SuspensionRecord, remaining: Int?, eligibility: PlayerEligibility,
                                        now: Date, legacyNow: Date) -> PublicSuspension.Status {
        let comparison = record.source == "strafsenat" ? now : legacyNow
        if remaining == 0 || (record.matchCount == nil && record.endsAt.map { $0 <= comparison } == true) { return .past }
        if record.startsAt.map({ $0 > now }) == true { return .upcoming }
        if record.source == "legacy" && record.startsAt == nil && record.endsAt == nil && record.matchCount == nil && eligibility != .Gesperrt { return .past }
        return .active
    }
}
