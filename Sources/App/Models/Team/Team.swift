//
//
//  Copyright © 2023.
//  Alon Yakobichvili
//  All rights reserved.
//
   
import Foundation
import Fluent
import Vapor

struct Trainer: Content, Codable {
    var name: String
    var email: String?
    var image: String?
    var nationality: String?
}

final class Team: Model, Content {
    static let schema = "teams"

    @ID(custom: FieldKeys.id) var id: UUID?
    @ID(custom: FieldKeys.sid) var sid: String?
    @OptionalParent(key: FieldKeys.userId) var user: User?
    @OptionalParent(key: FieldKeys.leagueId) var league: League?
    @OptionalField(key: FieldKeys.leagueCode) var leagueCode: String?

    @Field(key: FieldKeys.points) var points: Int
    @OptionalField(key: FieldKeys.hiddenpoints) var hiddenpoints: Double?

    @Field(key: FieldKeys.logo) var logo: String
    @OptionalField(key: FieldKeys.coverimg) var coverimg: String?
    @Field(key: FieldKeys.teamName) var teamName: String
    @OptionalField(key: FieldKeys.shortName) var shortName: String?
    @OptionalField(key: FieldKeys.foundationYear) var foundationYear: String?
    @OptionalField(key: FieldKeys.membershipSince) var membershipSince: String?
    @Field(key: FieldKeys.averageAge) var averageAge: String
    @OptionalField(key: FieldKeys.coach) var coach: Trainer?
    @OptionalField(key: FieldKeys.altCoach) var altCoach: Trainer?
    @OptionalField(key: FieldKeys.president) var president: Trainer?
    @OptionalField(key: FieldKeys.captain) var captain: String?
    @Field(key: FieldKeys.trikot) var trikot: Trikot
    @OptionalField(key: FieldKeys.balance) var balance: Double?
    // Snapshot used to apply existing balance edits as atomic deltas. Not part of JSON/BSON.
    var loadedBalance: Double?
    var hasLoadedBalance = false

    func output(from output: DatabaseOutput) throws {
        for property in properties.compactMap({ $0 as? AnyDatabaseProperty }) {
            try property.output(from: output)
        }
        if output.contains(FieldKeys.balance) || !hasLoadedBalance {
            loadedBalance = balance
            hasLoadedBalance = true
        }
    }
    @OptionalField(key: FieldKeys.referCode) var referCode: String?
    @OptionalField(key: FieldKeys.cancelled) var cancelled: Int?
    @OptionalField(key: FieldKeys.postponed) var postponed: Int?
    @OptionalField(key: FieldKeys.overdraft) var overdraft: Bool?
    @OptionalField(key: FieldKeys.overdraftDate) var overdraftDate: Date?
    // Hidden Values
    @OptionalField(key: FieldKeys.usrpass) var usrpass: String?
    @OptionalField(key: FieldKeys.usremail) var usremail: String?
    @OptionalField(key: FieldKeys.usrtel) var usrtel: String?
    @OptionalField(key: FieldKeys.kaution) var kaution: Double?

    @Children(for: \.$team) var rechnungen: [Rechnung]
    @Children(for: \.$team) var players: [Player]
    
    @OptionalField(key: "teamNameLower")
    var teamNameLower: String?

    struct FieldKeys {
        static var id: FieldKey { "id" }
        static var sid: FieldKey { "sid" }
        static var userId: FieldKey { "user" }
        static var points: FieldKey { "points" }
        static var hiddenpoints: FieldKey { "hiddenpoints" }
        static var logo: FieldKey { "logo" }
        static var cancelled: FieldKey { "cancelled" }
        static var postponed: FieldKey { "postponed" }
        static var coverimg: FieldKey { "coverimg" }
        static var leagueId: FieldKey { "league" }
        static var leagueCode: FieldKey { "leagueCode" }
        static var teamName: FieldKey { "teamName" }
        static var shortName: FieldKey { "shortName" }
        static var foundationYear: FieldKey { "foundationYear" }
        static var membershipSince: FieldKey { "membershipSince" }
        static var averageAge: FieldKey { "averageAge" }
        static var coach: FieldKey { "coach" }
        static var president: FieldKey { "president" }
        static var altCoach: FieldKey { "altCoach" }
        static var captain: FieldKey { "captain" }
        static var totalMatches: FieldKey { "totalMatches" }
        static var totalGoals: FieldKey { "totalGoals" }
        static var trikot: FieldKey { "trikot" }
        static var balance: FieldKey { "balance" }
        static var referCode: FieldKey { "referCode" }
        static var usrpass: FieldKey { "usrpass" }
        static var usremail: FieldKey { "usremail" }
        static var usrtel: FieldKey { "usrtel" }
        static var kaution: FieldKey { "kaution" }
        static var overdraft: FieldKey { "overdraft" }
        static var overdraftDate: FieldKey { "overdraftDate" }
    }

    init() {}

    init(id: UUID? = nil,
         sid: String,
         userId: UUID?,
         leagueId: UUID?,
         leagueCode: String?,
         points: Int,
         hiddenpoints: Double? = nil,
         coverimg: String,
         logo: String,
         teamName: String,
         shortName: String? = nil,
         foundationYear: String?,
         membershipSince: String?,
         averageAge: String?,
         coach: Trainer?,
         altCoach: Trainer? = nil,
         captain: String? = nil,
         trikot: Trikot,
         balance: Double? = nil,
         referCode: String? = String.randomString(length: 6).uppercased(),
         overdraft: Bool? = false,
         cancelled: Int? = nil,
         postponed: Int? = nil,
         overdraftDate: Date? = nil,
         usremail: String?,
         usrpass: String?,
         usrtel: String?,
         kaution: Double? = nil) {
        self.id = id
        self.sid = sid
        self.$user.id = userId
        self.$league.id = leagueId
        self.leagueCode = leagueCode
        self.points = points
        self.hiddenpoints = hiddenpoints
        self.logo = logo
        self.coverimg = coverimg
        self.teamName = teamName
        self.shortName = shortName
        self.foundationYear = foundationYear
        self.membershipSince = membershipSince
        self.averageAge = averageAge ?? "0"
        self.coach = coach
        self.altCoach = altCoach
        self.captain = captain
        self.trikot = trikot
        self.balance = balance
        self.referCode = referCode
        self.cancelled = cancelled
        self.postponed = postponed
        self.overdraft = overdraft
        self.overdraftDate = overdraftDate
        self.usrpass = usrpass
        self.usremail = usremail
        self.usrtel = usrtel
        self.kaution = kaution
        self.teamNameLower = teamName.lowercased()

    }
    
    struct Public: Codable, Content {
        var id: UUID?
        var sid: String?
        var logo: String?
        var league: UUID?
        var teamName: String
        var shortName: String?
        var foundationYear: String?
        var membershipSince: String?
        var averageAge: String?
        var referCode: String
        var trikot: Trikot?
        var players: [Player.Public]
    }

    func asPublic() -> Public {
        return Public(
            id: self.id,
            sid: self.sid,
            logo: self.logo,
            league: self.$league.id,
            teamName: self.teamName,
            shortName: self.shortName ?? "",
            foundationYear: self.foundationYear,
            membershipSince: self.membershipSince,
            averageAge: self.averageAge,
            referCode: self.referCode ?? String.randomString(length: 6),
            trikot: self.trikot,
            players: self.players.map { $0.asPublic() }
        )
    }
    
    func asPublicTeam() -> PublicTeamShort {
        PublicTeamShort(id: self.id,
                        sid: self.sid,
                        logo: self.logo,
                        points: self.points,
                        teamName: self.teamName,
                        shortName: self.shortName)
    }
}


extension Team: Mergeable {
    func merge(from other: Team) -> Team {
        var merged = self
        merged.points = other.points
        merged.hiddenpoints = other.hiddenpoints
        merged.coverimg = other.coverimg
        merged.logo = other.logo
        merged.$league.id = other.$league.id
        merged.$user.id = other.$user.id
        merged.teamName = other.teamName
        merged.shortName = other.shortName
        merged.foundationYear = other.foundationYear
        merged.membershipSince = other.membershipSince
        merged.averageAge = other.averageAge
        merged.coach = other.coach
        merged.altCoach = other.altCoach
        merged.captain = other.captain
        merged.cancelled = other.cancelled
        merged.postponed = other.postponed
        merged.trikot = other.trikot
        merged.balance = other.balance
        merged.overdraft = other.overdraft
        merged.overdraftDate = other.overdraftDate
        merged.usrpass = other.usrpass
        merged.usremail = other.usremail
        merged.usrtel = other.usrtel
        merged.kaution = other.kaution
        return merged
    }
}

// Team Migration
extension TeamMigration: Migration {
    func prepare(on database: Database) -> EventLoopFuture<Void> {
        database.schema(Team.schema)
            .field(Team.FieldKeys.id, .uuid, .identifier(auto: true))
            .field(Team.FieldKeys.userId, .uuid, .references(User.schema, User.FieldKeys.id))
            .field(Team.FieldKeys.leagueId, .uuid, .references(League.schema, League.FieldKeys.id))
            .field(Team.FieldKeys.points, .int)
            .field(Team.FieldKeys.hiddenpoints, .double)
            .field(Team.FieldKeys.logo, .string)
            .field(Team.FieldKeys.coverimg, .string)
            .field(Team.FieldKeys.teamName, .string)
            .field(Team.FieldKeys.shortName, .string)
            .field(Team.FieldKeys.foundationYear, .string)
            .field(Team.FieldKeys.membershipSince, .datetime)
            .field(Team.FieldKeys.averageAge, .string)
            .field(Team.FieldKeys.coach, .json)
            .field(Team.FieldKeys.altCoach, .json)
            .field(Team.FieldKeys.captain, .string)
            .field(Team.FieldKeys.totalMatches, .int)
            .field(Team.FieldKeys.cancelled, .int)
            .field(Team.FieldKeys.postponed, .int)
            .field(Team.FieldKeys.totalGoals, .int)
            .field(Team.FieldKeys.trikot, .json)
            .field(Team.FieldKeys.balance, .double)
            .field(Team.FieldKeys.usrpass,  .string)
            .field(Team.FieldKeys.usremail,  .string)
            .field(Team.FieldKeys.usrtel,  .string)
            .field(Team.FieldKeys.kaution, .double)
            .field(Team.FieldKeys.overdraft, .bool)
            .field(Team.FieldKeys.overdraftDate, .date)
            .create()
    }

    func revert(on database: Database) -> EventLoopFuture<Void> {
        database.schema(Team.schema).delete()
    }
}

enum TeamStatus: String, Codable {
    case active, frozen
}

struct Trikot: Codable {
    var home: String
    var away: String
}

struct Dress: Codable {
    let image: String
    let color: TrikotColor
}

extension Team {
    func asPublicTeam() -> PublicTeam {
        return PublicTeam(
            id: self.id,
            sid: self.sid,
            leagueCode: self.leagueCode,
            points: self.points,
            logo: self.logo,
            coverimg: self.coverimg,
            teamName: self.teamName,
            shortName: self.shortName,
            foundationYear: self.foundationYear,
            membershipSince: self.membershipSince,
            averageAge: self.averageAge,
            coach: self.coach?.asPublic(),
            altCoach: self.altCoach?.asPublic(),
            president: self.president?.asPublic(),
            captain: self.captain,
            trikot: self.trikot,
            stats: nil
        )
    }
}


// MARK: - Team Extensions
extension Team {
    /// Resolves the display photo without changing the team's uploaded photo.
    func resolvedCoverImage(on db: Database) -> EventLoopFuture<String?> {
        if let image = coverimg, !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return db.eventLoop.makeSucceededFuture(image)
        }
        guard let ownerID = $user.id else {
            return db.eventLoop.makeSucceededFuture(nil)
        }

        return Team.query(on: db)
            .filter(\.$user.$id == ownerID)
            .sort(\.$id)
            .field(\.$coverimg)
            .all()
            .map { teams in
                teams.lazy.compactMap(\.coverimg).first {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
            }
    }

    /// Converts Team to full AppTeam with cached stats
    func toAppTeam(
        league: AppModels.AppLeagueOverview,
        players: [AppModels.AppPlayer],
        statistics: TeamStatsPair? = nil,
        req: Request
    ) async throws -> EventLoopFuture<AppModels.AppTeam> {
        let teamID = try requireID()

        let form = try await Team.getRecentForm(
            for: self.id!,
            on: req.db,
            onlyPrimarySeason: true
        )
        let statsF = statistics.map { req.eventLoop.makeSucceededFuture([teamID: $0]) }
            ?? TeamStatisticsService.calculate(teamIDs: [teamID], on: req.db)
        return statsF.and(resolvedCoverImage(on: req.db)).map { pairs, coverImage in
                let pair = pairs[teamID] ?? TeamStatsPair(all: TeamStatisticsService.emptyStats(), season: TeamStatisticsService.emptyStats())
                return AppModels.AppTeam(
                    id: teamID,
                    sid: self.sid ?? "",
                    league: league,
                    points: pair.season.totalPoints,
                    logo: self.logo,
                    teamImage: coverImage ?? "",
                    name: self.teamName,
                    shortName: self.shortName,
                    foundation: self.foundationYear ?? "",
                    membership: self.membershipSince ?? "",
                    coach: self.coach ?? Trainer(name: "Unbekannt"),
                    altCoach: self.altCoach,
                    president: self.president,
                    captain: UUID(uuidString: self.captain ?? "") ?? UUID(),
                    trikot: self.trikot,
                    balance: self.balance,
                    cancelled: self.cancelled,
                    postponed: self.postponed,
                    players: players,
                    stats: pair.all,
                    seasonStats: pair.season,
                    form: form
                )
            }
    }

    /// Converts Team to overview AppTeamOverview with cached stats
    func toAppTeamOverview(
        league: AppModels.AppLeagueOverview,
        req: Request
    ) throws -> EventLoopFuture<AppModels.AppTeamOverview> {
        let teamID = try requireID()
        
        return TeamStatisticsService.calculate(teamIDs: [teamID], on: req.db).map { pairs in
                let pair = pairs[teamID] ?? TeamStatsPair(all: TeamStatisticsService.emptyStats(), season: TeamStatisticsService.emptyStats())
                return AppModels.AppTeamOverview(
                    id: teamID,
                    sid: self.sid ?? "",
                    league: league,
                    points: pair.season.totalPoints,
                    logo: self.logo,
                    name: self.teamName,
                    shortName: self.shortName,
                    stats: pair.all,
                    seasonStats: pair.season
                )
            }
    }
}


extension Team {
    static func getRecentForm(for teamID: UUID, on db: Database, onlyPrimarySeason: Bool = false) async throws -> [FormItem] {
        let matches = try await Match.query(on: db).group(.or) {
            $0.filter(\.$homeTeam.$id == teamID)
            $0.filter(\.$awayTeam.$id == teamID)
        }.with(\.$season).all()
        return TeamStatisticsService.recentForm(teamID: teamID, matches: matches.filter {
            !onlyPrimarySeason || $0.season?.primary == true
        })
    }
}


private var defaultFromItemBlank: FormItem {
    return FormItem(result: .D, matchID: UUID(), gameday: 1)
}

struct TeamPresidentMigration: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(Team.schema).field(Team.FieldKeys.president, .json).update()
    }

    func revert(on database: Database) async throws {
        try await database.schema(Team.schema).deleteField(Team.FieldKeys.president).update()
    }
}
