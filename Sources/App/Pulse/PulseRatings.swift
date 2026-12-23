import Fluent
import MongoKitten
import Vapor

struct PulseRating: Content {
    static let collection = "pulse_referee_ratings"
    let id: String
    let matchId: UUID
    let match: String
    let teamId: UUID
    let team: String
    let refereeId: UUID
    let referee: String
    let stars: Int
    let comment: String
    let at: Date

    enum CodingKeys: String, CodingKey {
        case id = "_id", matchId, match, teamId, team, refereeId, referee, stars, comment, at
    }
}

extension PulseCommunityController {
    struct RatingInput: Content { let stars: Int; let comment: String? }
    struct OwnRating: Content { let matchId: UUID; let stars: Int; let comment: String }
    struct RatingSummary: Content { let avg: Double?; let count: Int }

    func ownRatings(req: Request) async throws -> [OwnRating] {
        let id = try req.parameters.require("teamId", as: UUID.self)
        try await ApplicationAccess.requireTeam(id, req: req)
        let records = try await PulseStore(db: req.db).collection(PulseRating.collection)
            .find(["teamId": id.uuidString], as: PulseRating.self).sort(["at": -1]).allResults().get()
        return records.map { .init(matchId: $0.matchId, stars: $0.stars, comment: $0.comment) }
    }

    func rate(req: Request) async throws -> HTTPStatus {
        let teamID = try req.parameters.require("teamId", as: UUID.self)
        let team = try await requireOwnedTeam(teamID, req: req)
        let id = try req.parameters.require("matchId", as: UUID.self)
        let input = try req.content.decode(RatingInput.self)
        guard (1...5).contains(input.stars), (input.comment?.count ?? 0) <= 600 else { throw Abort(.badRequest, reason: "Bitte 1 bis 5 Sterne und maximal 600 Zeichen eingeben.") }
        guard let match = try await Match.find(id, on: req.db) else { throw Abort(.notFound) }
        guard [match.$homeTeam.id, match.$awayTeam.id].contains(teamID) else { throw Abort(.forbidden) }
        guard [.completed, .submitted, .done].contains(match.status) else { throw Abort(.conflict, reason: "Bewerten geht erst nach dem Spiel.") }
        guard let refID = match.$referee.id, let referee = try await Referee.find(refID, on: req.db) else {
            throw Abort(.conflict, reason: "Diesem Spiel ist kein Schiedsrichter zugeordnet.")
        }
        let home = try await match.$homeTeam.get(on: req.db)
        let away = try await match.$awayTeam.get(on: req.db)
        let key = PulseStore.key(id.uuidString, teamID.uuidString)
        let rating = PulseRating(id: key, matchId: id,
            match: "\(home.teamName) \(match.score.displayText) \(away.teamName)", teamId: teamID, team: team.teamName,
            refereeId: refID, referee: referee.name ?? "", stars: input.stars,
            comment: (input.comment ?? "").trimmingCharacters(in: .whitespacesAndNewlines), at: Date())
        try await PulseStore(db: req.db).save(rating, collection: PulseRating.collection, id: key)
        return .ok
    }

    func refereeRatings(req: Request) async throws -> RatingSummary {
        let user = try req.auth.require(User.self)
        guard user.type == .referee else { throw Abort(.forbidden) }
        guard let referee = try await Referee.query(on: req.db)
            .filter(Referee.FieldKeys.userId, .equal, user.requireID()).first(), let id = referee.id else { throw Abort(.notFound) }
        let rows = try await PulseStore(db: req.db).collection(PulseRating.collection).find(["refereeId": id.uuidString], as: PulseRating.self).allResults().get()
        let avg = rows.isEmpty ? nil : (Double(rows.reduce(0) { $0 + $1.stars }) * 10 / Double(rows.count)).rounded() / 10
        return .init(avg: avg, count: rows.count)
    }

    func adminRatings(req: Request) async throws -> [PulseRating] {
        try await PulseStore(db: req.db).collection(PulseRating.collection).find([:], as: PulseRating.self).sort(["at": -1]).allResults().get()
    }
}
