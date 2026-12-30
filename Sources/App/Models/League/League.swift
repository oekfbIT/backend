//
//  File.swift
//  
//
//  Created by Alon Yakoby on 23.04.24.

import Foundation
import Fluent
import Vapor

struct Hero: Codable {
    let title: String?
    let subtitle: String?
    let content: String?
    let image: String?
    let href: String?
}

struct SliderData: Codable {
    var id: UUID?
    let image: String
    let title: String
    let description: String
    let newsID: UUID?
}

// POST BODY
struct NewSlideData: Content {
    let image: String
    let title: String
    let description: String
    let newsID: UUID?
}

struct HomepageData: Codable {
    let wochenbericht: String
    let youtubeLink: String?
    var sliderdata: [SliderData]
}

enum LeagueCategory: String, Codable {
    case major
    case challenger
}

// Provisional homepage defaults, overridden in Pulse for each league.
struct LeaguePlacesMigration: Migration {
    func prepare(on database: Database) -> EventLoopFuture<Void> {
        database.schema(League.schema)
            .field("promotion_places", .int)
            .field("relegation_places", .int)
            .update()
            .flatMap {
                League.query(on: database)
                    .filter(\.$promotionPlaces == nil)
                    .set(\.$promotionPlaces, to: 3)
                    .update()
            }
            .flatMap {
                League.query(on: database)
                    .filter(\.$relegationPlaces == nil)
                    .set(\.$relegationPlaces, to: 2)
                    .update()
            }
    }

    func revert(on database: Database) -> EventLoopFuture<Void> {
        database.schema(League.schema)
            .deleteField("promotion_places")
            .deleteField("relegation_places")
            .update()
    }
}

extension League {
    func configurePlaces(up: Int?, down: Int?, size: Int) throws {
        let u = up ?? promotionPlaces ?? 3
        let d = down ?? relegationPlaces ?? 2
        guard u >= 0, d >= 0, u <= size, d <= size - u else {
            throw Abort(.badRequest, reason: "Auf- und Abstiegsplätze müssen in die Liga passen und dürfen sich nicht überschneiden.")
        }
        promotionPlaces = u
        relegationPlaces = d
    }
}

// MARK: - League Model Extension

extension League {
    /// Checks all slides in `homepagedata` and assigns a new UUID to any slide that is missing an id.
    func ensureSliderIDs() {
        guard var homepage = self.homepagedata else { return }
        homepage.sliderdata = homepage.sliderdata.map { slider in
            var mutableSlider = slider
            if mutableSlider.id == nil {
                mutableSlider.id = UUID()
            }
            return mutableSlider
        }
        self.homepagedata = homepage
    }
}


final class League: Model, Content, Codable {
    static let schema = "leagues"

    @ID(custom: FieldKeys.id) var id: UUID?
    @OptionalField(key: FieldKeys.state) var state: Bundesland?

    @OptionalField(key: "promotion_places") var promotionPlaces: Int?
    @OptionalField(key: "relegation_places") var relegationPlaces: Int?

    @OptionalField(key: FieldKeys.code) var code: String?
    @OptionalField(key: FieldKeys.logo) var logo: String?
    
    @OptionalField(key: FieldKeys.homepageData) var homepagedata: HomepageData?
    
    @OptionalField(key: FieldKeys.hourly) var hourly: Double?
    @OptionalField(key: FieldKeys.youtube) var youtube: String?
    @OptionalField(key: FieldKeys.teamcount) var teamcount: Int?
    @OptionalField(key: FieldKeys.visibility) var visibility: Bool?
    @OptionalField(key: FieldKeys.category) var category: LeagueCategory?
    @Field(key: FieldKeys.name) var name: String
    @Children(for: \.$league) var teams: [Team]
    @Children(for: \.$league) var seasons: [Season]

    @OptionalField(key: "nameLower")
    var nameLower: String?

    struct FieldKeys {
        static var id: FieldKey { "id" }
        static var state: FieldKey { "state" }
        static var hourly: FieldKey { "hourly" }
        static var teamcount: FieldKey { "teamcount" }
        static var code: FieldKey { "code" }
        static var logo: FieldKey { "logo" }
        static var name: FieldKey { "name" }
        static var homepageData: FieldKey { "homepageData" }
        static var youtube: FieldKey { "youtube" }
        static var visibility: FieldKey { "visibility" }
        static var category: FieldKey { "category" }
    }

    init() {}

    init(id: UUID? = nil, state: Bundesland?, teamcount: Int?, code: String, name: String, logo: String? = nil, wochenbericht: String? = nil, homepagedata: HomepageData? = nil, youtube: String? = nil, visibility: Bool?, category: LeagueCategory? = .major) {
        self.id = id
        self.state = state
        self.code = code
        self.name = name
        self.logo = logo
        self.teamcount = teamcount ?? 14
        self.homepagedata = homepagedata
        self.youtube = youtube
        self.visibility = visibility
        self.category = category
        self.nameLower = name.lowercased()

    }
}

extension League: Mergeable {
    func merge(from other: League) -> League {
        var merged = self
        merged.id = other.id
        merged.state = other.state
        merged.hourly = other.hourly
        merged.code = other.code
        merged.logo = other.logo
        merged.name = other.name
        merged.teamcount = other.teamcount
        merged.homepagedata = other.homepagedata
        merged.youtube = other.youtube
        merged.visibility = other.visibility
        merged.category = other.category
        return merged
    }
}


// League Migration
extension LeagueMigration: Migration {
    func prepare(on database: Database) -> EventLoopFuture<Void> {
        database.schema(League.schema)
            .field(League.FieldKeys.id, .uuid, .identifier(auto: true))
            .field(League.FieldKeys.state, .string, .required)
            .field(League.FieldKeys.code, .string)
            .field(League.FieldKeys.logo, .string)
            .field(League.FieldKeys.hourly, .double)
            .field(League.FieldKeys.teamcount, .int)
            .field(League.FieldKeys.visibility, .bool)
            .field(League.FieldKeys.category, .string)
            .field(League.FieldKeys.homepageData, .json)
            .field(League.FieldKeys.youtube, .string)
            .create()
    }

    func revert(on database: Database) -> EventLoopFuture<Void> {
        database.schema(League.schema).delete()
    }
}

extension LeagueAddLogoMigration: Migration {
    func prepare(on database: Database) -> EventLoopFuture<Void> {
        database.schema(League.schema)
            .field(League.FieldKeys.logo, .string)
            .update()
    }

    func revert(on database: Database) -> EventLoopFuture<Void> {
        database.schema(League.schema)
            .deleteField(League.FieldKeys.logo)
            .update()
    }
}

struct LeagueAddCategoryMigration: Migration {
    func prepare(on database: Database) -> EventLoopFuture<Void> {
        database.schema(League.schema)
            .field(League.FieldKeys.category, .string)
            .update()
    }

    func revert(on database: Database) -> EventLoopFuture<Void> {
        database.schema(League.schema)
            .deleteField(League.FieldKeys.category)
            .update()
    }
}

extension League {
    func createSeason(
        db: Database,
        seasonName: String,
        numberOfRounds: Int,
        switchBool: Bool
    ) -> EventLoopFuture<Void> {
        guard let leagueID = self.id else {
            return db.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "League ID is required"))
        }

        // optional: basic validation
        let trimmedName = seasonName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            return db.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "Season name is required"))
        }

        let season = Season(name: trimmedName, details: 0, primary: false)
        season.$league.id = leagueID

        return season.save(on: db).flatMap {
            self.$teams.query(on: db).all().flatMap { teams in
                guard teams.count > 1 else {
                    return db.eventLoop.makeFailedFuture(
                        Abort(.badRequest, reason: "League must have more than one team")
                    )
                }

                var matches: [Match] = []
                let isOddTeamCount = teams.count % 2 != 0
                var teamsCopy = teams

                if isOddTeamCount {
                    let byeTeam = Team(
                        id: UUID(),
                        sid: "",
                        userId: nil,
                        leagueId: nil,
                        leagueCode: nil,
                        points: 0,
                        coverimg: "",
                        logo: "",
                        teamName: "Bye",
                        foundationYear: "",
                        membershipSince: "",
                        averageAge: "",
                        coach: nil,
                        captain: "",
                        trikot: Trikot(home: "", away: ""),
                        balance: 0.0,
                        referCode: "",
                        usremail: "",
                        usrpass: "",
                        usrtel: ""
                    )
                    teamsCopy.append(byeTeam)
                }

                var gameDay = 1
                let totalGameDays = (teamsCopy.count - 1) * numberOfRounds

                for _ in 0..<numberOfRounds {
                    var homeAwaySwitch = switchBool

                    for roundIndex in 0..<(teamsCopy.count - 1) {
                        for matchIndex in 0..<(teamsCopy.count / 2) {
                            let homeTeamIndex = (roundIndex + matchIndex) % (teamsCopy.count - 1)
                            var awayTeamIndex =
                                (teamsCopy.count - 1 - matchIndex + roundIndex) % (teamsCopy.count - 1)

                            if matchIndex == 0 {
                                awayTeamIndex = teamsCopy.count - 1
                            }

                            var homeTeam = teamsCopy[homeTeamIndex]
                            var awayTeam = teamsCopy[awayTeamIndex]

                            if homeTeam.teamName == "Bye" || awayTeam.teamName == "Bye" {
                                continue
                            }

                            if homeAwaySwitch {
                                swap(&homeTeam, &awayTeam)
                            }

                            guard let homeID = homeTeam.id, let awayID = awayTeam.id else {
                                return db.eventLoop.makeFailedFuture(
                                    Abort(.badRequest, reason: "All teams must have an ID")
                                )
                            }

                            let match = Match(
                                details: MatchDetails(
                                    gameday: gameDay,
                                    date: nil,
                                    stadium: nil,
                                    location: "Nicht Zugeordnet"
                                ),
                                homeTeamId: homeID,
                                awayTeamId: awayID,
                                homeBlanket: Blankett(
                                    name: homeTeam.teamName,
                                    dress: homeTeam.trikot.home,
                                    logo: homeTeam.logo,
                                    players: [],
                                    coach: homeTeam.coach
                                ),
                                awayBlanket: Blankett(
                                    name: awayTeam.teamName,
                                    dress: awayTeam.trikot.away,
                                    logo: awayTeam.logo,
                                    players: [],
                                    coach: awayTeam.coach
                                ),
                                score: Score(home: 0, away: 0),
                                status: .pending
                            )

                            match.$season.id = season.id!
                            matches.append(match)
                        }

                        gameDay += 1
                        if gameDay > totalGameDays {
                            gameDay = 1
                        }
                    }

                    homeAwaySwitch.toggle()
                }

                return matches.create(on: db).transform(to: ())
            }
        }
    }
}


extension League {
    func addMatchesToSeason(
        db: Database,
        season: Season,
        numberOfRounds: Int,
        switchBool: Bool
    ) -> EventLoopFuture<Void> {
        guard let leagueID = self.id else {
            return db.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "League ID is required"))
        }
        guard let seasonID = season.id else {
            return db.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "Season ID is required"))
        }
        guard season.$league.id == leagueID else {
            return db.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "Season does not belong to the provided league"))
        }

        // Start gameday after existing matches in this season
        let existingCountFuture = Match.query(on: db)
            .filter(\.$season.$id == seasonID)
            .count()

        return existingCountFuture.flatMap { existingCount in
            let startingGameday = existingCount + 1

            return self.$teams.query(on: db).all().flatMap { teams in
                guard teams.count > 1 else {
                    return db.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "League must have more than one team"))
                }

                var matches: [Match] = []
                let isOddTeamCount = teams.count % 2 != 0
                var teamsCopy = teams

                if isOddTeamCount {
                    let byeTeam = Team(
                        id: UUID(),
                        sid: "",
                        userId: nil,
                        leagueId: nil,
                        leagueCode: nil,
                        points: 0,
                        coverimg: "",
                        logo: "",
                        teamName: "Bye",
                        foundationYear: "",
                        membershipSince: "",
                        averageAge: "",
                        coach: nil,
                        captain: "",
                        trikot: Trikot(home: "", away: ""),
                        balance: 0.0,
                        referCode: "",
                        usremail: "",
                        usrpass: "",
                        usrtel: ""
                    )
                    teamsCopy.append(byeTeam)
                }

                var gameDay = startingGameday

                // Keep a single home/away switch baseline across all generated matches
                var homeAwaySwitch = switchBool

                for round in 0..<numberOfRounds {
                    for roundIndex in 0..<(teamsCopy.count - 1) {
                        for matchIndex in 0..<(teamsCopy.count / 2) {
                            let homeTeamIndex = (roundIndex + matchIndex) % (teamsCopy.count - 1)
                            var awayTeamIndex = (teamsCopy.count - 1 - matchIndex + roundIndex) % (teamsCopy.count - 1)

                            if matchIndex == 0 {
                                awayTeamIndex = teamsCopy.count - 1
                            }

                            var homeTeam = teamsCopy[homeTeamIndex]
                            var awayTeam = teamsCopy[awayTeamIndex]

                            if homeTeam.teamName == "Bye" || awayTeam.teamName == "Bye" {
                                continue
                            }

                            if homeAwaySwitch {
                                swap(&homeTeam, &awayTeam)
                            }

                            guard let homeID = homeTeam.id, let awayID = awayTeam.id else {
                                return db.eventLoop.makeFailedFuture(Abort(.badRequest, reason: "All teams must have an ID"))
                            }

                            let match = Match(
                                details: MatchDetails(
                                    gameday: gameDay,
                                    date: nil,
                                    stadium: nil,
                                    location: "Nicht Zugeordnet"
                                ),
                                homeTeamId: homeID,
                                awayTeamId: awayID,
                                homeBlanket: Blankett(
                                    name: homeTeam.teamName,
                                    dress: homeTeam.trikot.home,
                                    logo: homeTeam.logo,
                                    players: [],
                                    coach: homeTeam.coach
                                ),
                                awayBlanket: Blankett(
                                    name: awayTeam.teamName,
                                    dress: awayTeam.trikot.away,
                                    logo: awayTeam.logo,
                                    players: [],
                                    coach: awayTeam.coach
                                ),
                                score: Score(home: 0, away: 0),
                                status: .pending
                            )

                            match.$season.id = seasonID
                            matches.append(match)
                            gameDay += 1
                        }
                    }
                    // Flip home/away after each full round
                    homeAwaySwitch.toggle()
                }

                return matches.create(on: db).transform(to: ())
            }
        }
    }
}

extension League {
    func toAppLeague(
        teams: [AppModels.AppTeamOverview] = [],
        table: [TableItem] = []
    ) throws -> AppModels.AppLeague {
        AppModels.AppLeague(
            id: try requireID(),
            code: code ?? "",
            hourly: String(hourly ?? 0),
            state: state ?? .wien,
            visibility: visibility ?? false,
            name: name,
            count: teamcount ?? 0,
            teams: teams,
            table: table
        )
    }

    func toAppLeagueOverview() throws -> AppModels.AppLeagueOverview {
        AppModels.AppLeagueOverview(
            id: try requireID(),
            name: name,
            code: code ?? "",
            state: state ?? .wien,
            logo: logo,
            category: category
        )
    }
}
