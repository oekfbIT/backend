import Fluent
import Vapor

enum TeamMatchAllowances {
    struct Allowance: Content {
        let used: Int
        let limit: Int
        let enabled: Bool?
    }

    struct Postponement: Content {
        let id: UUID
        let matchId: UUID
        let opponent: String
        let outgoing: Bool
        let open: Bool
        let approved: Bool?
        let created: Date?
    }

    struct Cancellation: Content {
        let matchId: UUID
        let opponent: String
        let date: Date?
        let season: String?
        let byTeam: Bool?
    }

    struct Summary: Content {
        let postponement: Allowance
        let cancellation: Allowance
        let postponements: [Postponement]
        let cancellations: [Cancellation]
    }

    static func register(_ routes: RoutesBuilder) {
        routes.grouped(ExcludePlayerAccounts())
            .get("team-match-allowances", ":teamId", use: read)
    }

    @Sendable static func read(_ req: Request) async throws -> Summary {
        let id = try req.parameters.require("teamId", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(id, req: req)
        async let settings = TransferSettings.query(on: req.db).first()
        async let requests = PostponeRequestController.requests(for: id, on: req.db)
        async let matches = Match.query(on: req.db)
            .filter(\.$status == .cancelled)
            .group(.or) { query in
                query.filter(\.$homeTeam.$id == id).filter(\.$awayTeam.$id == id)
            }
            .with(\.$homeTeam).with(\.$awayTeam).with(\.$season).all()
        let (flags, history, cancelledMatches) = try await (settings, requests, matches)

        let postponements = try history.map { request in
            let outgoing = request.requester.id == id
            let opponent = outgoing ? request.requestee : request.requester
            return Postponement(id: try request.requireID(), matchId: request.$match.id,
                opponent: opponent.teamName, outgoing: outgoing, open: request.status,
                approved: request.response, created: request.created)
        }
        let cancellations = try cancelledMatches.sorted { ($0.details.date ?? .distantPast) > ($1.details.date ?? .distantPast) }.map { match in
            let home = match.$homeTeam.id == id
            let ownCancellation = match.cancellationWinner.map { $0 == (home ? "away" : "home") }
            return Cancellation(matchId: try match.requireID(), opponent: (home ? match.awayTeam : match.homeTeam).teamName,
                date: match.details.date, season: match.season?.name, byTeam: ownCancellation)
        }
        return Summary(
            postponement: Allowance(used: team.postponed ?? 0, limit: 2, enabled: flags.map { $0.isPostponePossible ?? $0.isCancelPossible }),
            cancellation: Allowance(used: team.cancelled ?? 0, limit: FeeKey.cancellationTiers.count, enabled: flags?.isCancelPossible),
            postponements: postponements, cancellations: cancellations)
    }
}
