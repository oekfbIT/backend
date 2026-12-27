import Fluent
import Vapor
import MongoKitten

/// Only reviewed league entries belong to a club. A manager can run unrelated clubs.
final class ClubEntry: Model {
    static let schema = "club_entries"
    @ID(custom: .id) var id: UUID?
    @Field(key: "root") var root: UUID
    init() {}
    init(team: UUID, root: UUID) { self.id = team; self.root = root }
}

enum ClubMembership {
    static var conflict: Abort { Abort(.conflict, reason: "Bitte die Zuordnung von Verein, Mannschaften und Spielern prüfen.") }

    static func primary(_ team: Team, on db: Database) async throws -> Team {
        guard let link = try await ClubEntry.find(team.id, on: db), link.root != team.id else { return team }
        guard let root = try await Team.find(link.root, on: db), root.$user.id != nil,
              root.$user.id == team.$user.id, try await ClubEntry.find(root.id, on: db)?.root == root.id
        else { throw Abort(.conflict, reason: "Die Mannschaftsleitung stimmt nicht überein.") }
        return root
    }

    static func teams(_ id: UUID, on db: Database) async throws -> [Team] {
        guard let link = try await ClubEntry.find(id, on: db) else { return [] }
        let ids = try await ClubEntry.query(on: db).filter(\.$root == link.root).all(\.$id)
        let teams = try await Team.query(on: db).filter(\.$id ~~ ids).all()
        guard teams.count == ids.count, ids.contains(link.root) else { throw Abort(.conflict, reason: "Die Hauptmannschaft fehlt.") }
        try validate(teams)
        return teams
    }

    static func validate(_ teams: [Team]) throws {
        guard teams.count > 1, let manager = teams.first?.$user.id,
              teams.allSatisfy({ $0.$user.id == manager }),
              Set(teams.compactMap { $0.$league.id }).count == teams.count else { throw Abort(.conflict, reason: "Alle Mannschaften brauchen dieselbe Leitung und unterschiedliche Ligen.") }
    }

    /// Keep league-specific names, fixtures, balances and standings on their own records.
    static func shareProfile(_ source: Team, on db: Database) async throws {
        for team in try await teams(source.requireID(), on: db) where team.id != source.id {
            team.logo = source.logo
            team.coverimg = source.coverimg
            team.coach = source.coach
            team.altCoach = source.altCoach
            team.president = source.president
            team.foundationYear = source.foundationYear
            team.trikot = source.trikot
            try await team.update(on: db)
        }
    }

    static func create(_ player: Player, on db: Database) async throws {
        guard let id = player.$team.id, try await ClubEntry.find(id, on: db) != nil else {
            try await player.create(on: db)
            return
        }
        try await db.transaction { db async throws -> Void in
            if player.id == nil { player.id = UUID() }
            if player.playerIdentityID == nil { player.playerIdentityID = player.id }
            try await player.create(on: db)
            try await complete(player, on: db)
        }
    }

    /// The caller owns the transaction. Existing registrations, including their histories, stay intact.
    static func complete(_ player: Player, existing: [Player]? = nil, on db: Database) async throws {
        guard !player.isFrozen, let teamID = player.$team.id else { throw Abort(.conflict, reason: "Die Registrierung ist inaktiv oder ohne Mannschaft.") }
        let entries = try await teams(teamID, on: db)
        guard !entries.isEmpty else { return }
        let id = try player.requireID()
        if player.playerIdentityID == nil { player.playerIdentityID = id }
        let active: [Player]
        if let existing { active = existing }
        else { active = try await PlayerAccounts.registrations(player, on: db).filter { !$0.isFrozen } }
        let occupied = Set(active.compactMap { $0.$team.id })
        guard occupied.count == active.count, occupied.isSubset(of: Set(entries.compactMap(\.id))) else { throw Abort(.conflict, reason: "Mehrere aktive Einträge in einer Mannschaft oder in einem anderen Verein.") }
        for team in entries {
            let destination = try team.requireID()
            if occupied.contains(destination) { continue }
            let copy = Player(id: UUID(), sid: player.sid, image: player.image, team_oeid: nil,
                email: player.email, name: player.name, number: player.number, birthday: player.birthday,
                teamID: destination, nationality: player.nationality, position: player.position,
                eligibility: player.eligibility, registerDate: player.registerDate,
                identification: player.identification, status: player.status, isCaptain: false,
                bank: player.bank, blockdate: player.blockdate)
            copy.playerIdentityID = player.playerIdentityID
            copy.teamJoinedAt = player.teamJoinedAt ?? Date()
            try await copy.create(on: db)
        }
    }

    static func synchronize(_ player: Player, on db: Database, decision: Bool = false) async throws {
        guard !player.isFrozen, player.playerIdentityID != nil, let id = player.$team.id else { return }
        let ids = Set(try await teams(id, on: db).compactMap(\.id))
        guard !ids.isEmpty else { return }
        for other in try await PlayerAccounts.registrations(player, on: db) where other.id != player.id && !other.isFrozen {
            guard let teamID = other.$team.id, ids.contains(teamID) else { continue }
            other.name = player.name
            other.nameLower = player.name.lowercased()
            other.image = player.image
            other.birthday = player.birthday
            other.nationality = player.nationality
            other.identification = player.identification
            other.email = player.email
            other.position = player.position
            other.number = player.number
            other.bank = player.bank
            other.isCaptain = player.isCaptain
            if decision && other.eligibility != .Gesperrt { other.eligibility = player.eligibility }
            try await other.update(on: db)
        }
    }
}

extension AdminController {
    struct ClubSetup: Content {
        let teams: [UUID]
        let players: [[UUID]]
    }

    func configureClub(req: Request) async throws -> HTTPStatus {
        let root = try req.parameters.require("id", as: UUID.self)
        let input = try req.content.decode(ClubSetup.self)
        try await req.db.transaction { db async throws -> Void in
            try await ClubMembership.configure(root: root, input: input, on: db)
        }
        return .noContent
    }
}

extension ClubMembership {
    /// Each inner array is one reviewed person. Never infer identity from a SID.
    static func configure(root: UUID, input: AdminController.ClubSetup, on db: Database) async throws {
        let ids = input.teams
        guard ids.contains(root), Set(ids).count == ids.count else { throw Abort(.conflict, reason: "Die Hauptmannschaft muss genau einmal enthalten sein.") }
        let clubs = try await Team.query(on: db).filter(\.$id ~~ ids).all()
        guard clubs.count == ids.count, let primary = clubs.first(where: { $0.id == root }) else { throw Abort(.conflict, reason: "Eine Mannschaft wurde nicht gefunden.") }
        try validate(clubs)
        let existing = try await ClubEntry.query(on: db).group(.or) { $0.filter(\.$root == root).filter(\.$id ~~ ids) }.all()
        guard existing.allSatisfy({ $0.root == root && $0.id.map(ids.contains) == true }) else { throw Abort(.conflict, reason: "Eine Mannschaft ist bereits anders zugeordnet.") }
        let roster = try await Player.query(on: db).group(.or) { query in
            for id in ids { query.filter(\.$team.$id == id) }
        }.all().filter { !$0.isFrozen }
        let submitted = input.players.flatMap { $0 }
        guard submitted.count == roster.count, Set(submitted) == Set(roster.compactMap(\.id)) else { throw Abort(.conflict, reason: "Bitte den gesamten aktuellen Kader genau einmal angeben. Erwartet: \(roster.count), erhalten: \(submitted.count).") }
        let store = DisciplineService(db: db)
        let newTeams = ids.filter { id in !existing.contains(where: { $0.id == id }) }
        let secondary = newTeams.filter { $0 != root }.map(\.uuidString)
        // Do not silently hide independent conversations, bookings or inventory.
        if !secondary.isEmpty {
            for collection in [TeamInventory.collection, TeamChat.messages] {
                guard try await store.collection(collection).findOne(["team": ["$in": secondary] as Document]).get() == nil
                else { throw Abort(.conflict, reason: "Bitte bestehende Chats und Inventar vor der Zusammenführung prüfen.") }
            }
        }
        for id in newTeams { try await ClubEntry(team: id, root: root).create(on: db) }
        var seen = Set<UUID>()
        for group in input.players {
            let people = roster.filter { $0.id.map(group.contains) == true }
            guard let anchor = people.first(where: { $0.$team.id == root }) ?? people.first,
                  !anchor.sid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  people.allSatisfy({ $0.sid == anchor.sid }),
                  Set(people.compactMap { $0.$team.id }).count == people.count else { throw Abort(.conflict, reason: "Spielergruppe mit fehlender oder abweichender SID oder doppelter Mannschaft.") }
            let identities = Set(people.compactMap(\.playerIdentityID))
            guard identities.count <= 1, let identity = identities.first ?? anchor.id,
                  seen.insert(identity).inserted else { throw Abort(.conflict, reason: "Eine bereits verknüpfte Identität kann nicht aufgeteilt werden.") }
            for person in people {
                person.playerIdentityID = identity
                try await person.update(on: db)
            }
            let previous = try await Player.query(on: db).filter(\.$playerIdentityID == identity).all()
            guard previous.allSatisfy({ $0.sid == anchor.sid && ($0.isFrozen || $0.id.map(group.contains) == true) }) else {
                throw conflict
            }
            let keys = Array(Set((previous + people).compactMap { $0.id?.uuidString }))
            let accounts = try await store.collection(PlayerAccounts.links)
                .find(["_id": ["$in": keys] as Document]).limit(2).allResults().get()
            guard accounts.count <= 1 else { throw Abort(.conflict, reason: "Mehrere Konten für dieselbe Person.") }
            try await complete(anchor, existing: people, on: db)
        }
        try await shareProfile(primary, on: db)
    }
}

extension ClubMembership {
    static func saveProfile(_ team: Team, on db: Database) async throws {
        guard try await ClubEntry.find(team.id, on: db) != nil else {
            try await team.save(on: db)
            return
        }
        try await db.transaction { db async throws -> Void in
            try await team.save(on: db)
            try await shareProfile(team, on: db)
        }
    }

    static func savePlayer(_ player: Player, on db: Database, decision: Bool = false) async throws {
        guard player.playerIdentityID != nil, let team = player.$team.id,
              try await ClubEntry.find(team, on: db) != nil else {
            try await player.save(on: db)
            return
        }
        try await db.transaction { db async throws -> Void in
            try await player.save(on: db)
            try await synchronize(player, on: db, decision: decision)
        }
    }
}
