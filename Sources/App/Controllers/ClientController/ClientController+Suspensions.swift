import Crypto
import Fluent
import Vapor

extension ClientController {
    func publicLeagueSuspensions(req: Request) async throws -> [PublicSuspension] {
        guard let leagueID = req.parameters.get("id", as: UUID.self) else { throw Abort(.badRequest) }
        guard let league = try await League.query(on: req.db)
            .filter(\.$id == leagueID).filter(\.$visibility == true)
            .with(\.$teams) { $0.with(\.$players) }.first() else {
            throw Abort(.notFound)
        }
        return try await publicSuspensions(league: league, teams: league.teams, onlyTeam: nil, on: req.db)
    }

    func publicTeamSuspensions(req: Request) async throws -> [PublicSuspension] {
        guard let teamID = req.parameters.get("id", as: UUID.self) else { throw Abort(.badRequest) }
        guard let team = try await Team.query(on: req.db).filter(\.$id == teamID)
            .with(\.$players).first() else { throw Abort(.notFound) }
        let leagues = League.query(on: req.db).filter(\.$visibility == true)
        let league: League?
        if let leagueID = team.$league.id {
            league = try await leagues.filter(\.$id == leagueID).first()
        } else if let code = team.leagueCode {
            league = try await leagues.group(.or) { query in
                query.filter(\.$code == code)
                query.filter(\.$name == code)
            }.first()
        } else {
            league = nil
        }
        guard let league else { throw Abort(.notFound) }
        return try await publicSuspensions(league: league, teams: [team], onlyTeam: teamID, on: req.db)
    }

    private func publicSuspensions(league: League, teams: [Team], onlyTeam: UUID?, on db: Database) async throws -> [PublicSuspension] {
        let leagueID = try league.requireID()
        let store = DisciplinarySuspensions(db: db)
        let currentPlayers = teams.flatMap(\.players)
        let currentIDs = Set(currentPlayers.compactMap(\.id))
        let now = Date()
        let legacyNow = Date.viennaNow
        let seasons = try await Season.query(on: db).filter(\.$league.$id == leagueID).all().compactMap(\.id)
        let matches: [Match]
        if seasons.isEmpty {
            matches = []
        } else {
            matches = try await Match.query(on: db)
                .filter(\.$season.$id ~~ seasons)
                .with(\.$homeTeam).with(\.$awayTeam).all()
        }
        let byMatch = Dictionary(uniqueKeysWithValues: matches.compactMap { match in match.id.map { ($0, match) } })
        var byTeam: [UUID: Team] = [:]
        for team in teams + matches.flatMap({ [$0.homeTeam, $0.awayTeam] }) {
            if let id = team.id { byTeam[id] = team }
        }
        let cases = byMatch.isEmpty ? [] : try await Strafsenat.query(on: db)
            .filter(\.$match.$id ~~ Array(byMatch.keys)).all()
        let caseMatches = Dictionary(uniqueKeysWithValues: cases.compactMap { item in
            item.id.map { ($0, item.$match.id) }
        })
        let records = try await store.publicHistoryRecords(leagueID: leagueID, playerIDs: Array(currentIDs),
                                                           caseIDs: Array(caseMatches.keys), includeFormerMembers: onlyTeam == nil)
        // Historical penalties may belong to a player who has since transferred.
        // Restrict the extra lookups to records that actually belong to this league.
        let relevantRecords = records.filter { record in
            if let scope = record.leagueId { return scope == leagueID }
            if let origin = Self.automaticSuspensionOrigin(record) { return byMatch[origin] != nil }
            if let caseID = record.caseId { return caseMatches[caseID] != nil }
            return currentIDs.contains(record.playerId)
        }
        let historicalIDs = Set(relevantRecords.map(\.playerId)).subtracting(currentIDs)
        let historicalPlayers = historicalIDs.isEmpty ? [] : try await Player.query(on: db)
            .filter(\.$id ~~ Array(historicalIDs)).all()
        let byPlayer = Dictionary(uniqueKeysWithValues: (currentPlayers + historicalPlayers).compactMap { player in
            player.id.map { ($0, player) }
        })
        let missingTeams = Set(relevantRecords.compactMap(\.teamId)).subtracting(byTeam.keys)
        if !missingTeams.isEmpty {
            for team in try await Team.query(on: db).filter(\.$id ~~ Array(missingTeams)).all() {
                if let id = team.id { byTeam[id] = team }
            }
        }
        var projected: [PublicSuspension] = []
        var effectiveRecords = relevantRecords
        // Older manual bans may still only exist as a date on the roster.
        // They are displayed, but a missing start date cannot establish fixtures.
        let recordsByPlayer = Dictionary(grouping: relevantRecords, by: \.playerId)
        for player in currentPlayers {
            guard let id = player.id, let end = player.blockdate,
                  !(recordsByPlayer[id] ?? []).contains(where: { $0.endsAt == end }) else { continue }
            effectiveRecords.append(.init(id: "legacy:\(id):\(end.timeIntervalSince1970)", playerId: id,
                                          caseId: nil, source: "legacy", startsAt: nil, endsAt: end))
        }
        for record in effectiveRecords {
            guard record.cancelledAt == nil, let player = byPlayer[record.playerId] else { continue }
            if let onlyTeam, !currentIDs.contains(record.playerId) || player.$team.id != onlyTeam { continue }
            let originID = Self.automaticSuspensionOrigin(record) ?? record.caseId.flatMap { caseMatches[$0] }
            let origin = originID.flatMap { byMatch[$0] }
            let teamID = record.teamId ?? Self.suspensionTeam(playerID: record.playerId, origin: origin, currentTeam: player.$team.id)
            guard let teamID, let team = byTeam[teamID] else { continue }
            let relevantMatches = matches.filter { $0.$homeTeam.id == teamID || $0.$awayTeam.id == teamID }
            let fixtures = Self.publicBlockedFixtures(record, matches: relevantMatches, now: now)
            let remaining = try await store.remaining(for: record, at: now)
            let comparisonDate = record.source == "strafsenat" ? now : legacyNow
            let status: PublicSuspension.Status
            if remaining == 0 || (record.matchCount == nil && record.endsAt.map { $0 <= comparisonDate } == true) {
                status = .past
            } else if record.startsAt.map({ $0 > now }) == true {
                status = .upcoming
            } else {
                status = .active
            }
            let publicID = SHA256.hash(data: Data(record.id.utf8)).map { String(format: "%02x", $0) }.joined()
            projected.append(.init(id: publicID, playerId: record.playerId, playerName: player.name,
                                   playerImage: player.image, teamId: teamID, teamName: team.teamName,
                                   teamImage: team.logo, status: status, startsAt: record.startsAt,
                                   endsAt: Self.publicSuspensionEnd(record), matchCount: record.matchCount, remainingMatches: remaining,
                                   fixtures: fixtures.compactMap { match in
                guard let id = match.id else { return nil }
                return .init(id: id, gameday: match.details.gameday, date: match.details.date,
                             home: match.homeBlanket?.name ?? match.homeTeam.teamName,
                             away: match.awayBlanket?.name ?? match.awayTeam.teamName)
            }))
        }
        return projected.sorted { lhs, rhs in
            if (lhs.status == .past) != (rhs.status == .past) { return lhs.status != .past }
            let left = lhs.startsAt ?? lhs.endsAt ?? .distantPast
            let right = rhs.startsAt ?? rhs.endsAt ?? .distantPast
            if left != right { return left > right }
            return lhs.id < rhs.id
        }
    }

    /// Automatic and legacy suspensions store their end as Vienna wall time.
    /// Disciplinary decisions already store an absolute instant.
    static func publicSuspensionEnd(_ record: SuspensionRecord) -> Date? {
        guard let end = record.endsAt, record.source != "strafsenat" else { return record.endsAt }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var vienna = Calendar(identifier: .gregorian)
        vienna.timeZone = TimeZone(identifier: "Europe/Vienna")!
        let components = utc.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: end)
        return vienna.date(from: components)
    }

    private static func automaticSuspensionOrigin(_ record: SuspensionRecord) -> UUID? {
        guard ["yellowCard", "redCard", "yellowRedCard"].contains(record.source) else { return nil }
        let parts = record.id.split(separator: ":")
        return parts.count > 1 ? UUID(uuidString: String(parts[1])) : nil
    }

    private static func suspensionTeam(playerID: UUID, origin: Match?, currentTeam: UUID?) -> UUID? {
        guard let origin else { return currentTeam }
        if origin.homeBlanket?.players.contains(where: { $0.id == playerID }) == true { return origin.$homeTeam.id }
        if origin.awayBlanket?.players.contains(where: { $0.id == playerID }) == true { return origin.$awayTeam.id }
        // A missing historical lineup is not evidence that the player belonged
        // to an unrelated team.
        if let currentTeam, currentTeam == origin.$homeTeam.id || currentTeam == origin.$awayTeam.id { return currentTeam }
        return nil
    }

    /// Selected fixtures are authoritative; legacy time/count sentences can
    /// only be mapped where their start boundary is known.
    static func publicBlockedFixtures(_ record: SuspensionRecord, matches: [Match], now: Date) -> [Match] {
        guard record.cancelledAt == nil else { return [] }
        let ordered = matches.filter { $0.id != nil && $0.status != .cancelled }.sorted { lhs, rhs in
            let left = lhs.firstHalfStartDate ?? lhs.details.date ?? .distantFuture
            let right = rhs.firstHalfStartDate ?? rhs.details.date ?? .distantFuture
            if left != right { return left < right }
            return (lhs.id?.uuidString ?? "") < (rhs.id?.uuidString ?? "")
        }
        if let selected = record.matchIds {
            let ids = Set(selected)
            return ordered.filter { $0.id.map(ids.contains) == true }
        }
        guard let start = record.startsAt else { return [] }
        let eligible = ordered.filter { match in
            guard let kickoff = match.firstHalfStartDate ?? match.details.date else { return false }
            return kickoff >= start
        }
        if let count = record.matchCount {
            let served = eligible.filter { match in
                guard [.submitted, .done].contains(match.status),
                      let end = match.secondHalfEndDate ?? match.reportSubmittedAt ?? match.details.date else { return false }
                return end <= now
            }
            let outstanding = eligible.filter { ![.submitted, .done].contains($0.status) }
            return Array((served + outstanding).prefix(max(0, count)))
        }
        guard let end = record.endsAt else { return [] }
        return eligible.filter { match in
            guard let kickoff = match.firstHalfStartDate ?? match.details.date else { return false }
            if record.source == "strafsenat" { return kickoff < end }
            let offset = TimeZone(identifier: "Europe/Vienna")?.secondsFromGMT(for: kickoff) ?? 0
            return kickoff.addingTimeInterval(TimeInterval(offset)) < end
        }
    }
}
