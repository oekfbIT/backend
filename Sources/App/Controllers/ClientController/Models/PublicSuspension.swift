import Vapor

/// The public schedule is deliberately limited to player/team display data and
/// fixtures. Private disciplinary case decisions, replies and evidence stay in
/// the authenticated endpoints.
struct PublicSuspension: Content {
    enum Status: String, Codable {
        case active, upcoming, past
    }

    struct Fixture: Content {
        let id: UUID
        let gameday: Int
        let date: Date?
        let home: String
        let away: String
    }

    let id: String
    let playerId: UUID
    let playerName: String
    let playerImage: String?
    let teamId: UUID
    let teamName: String
    let teamImage: String?
    let status: Status
    let startsAt: Date?
    let endsAt: Date?
    let matchCount: Int?
    let remainingMatches: Int?
    let fixtures: [Fixture]
}
