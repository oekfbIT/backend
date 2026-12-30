import Fluent
import MongoKitten
import Vapor

enum Recruiting {
    static let profiles = "team_recruiting_profiles"
    static let applications = "team_recruiting_applications"

    struct Profile: Content {
        var open: Bool
        var description: String?
        var requirements: String?
        var costs: String?
    }
    struct Club: Content {
        let id: String
        let name: String
        let logo: String
        let coverimg: String
        let profile: Profile
        let leagueID: UUID?
        let leagueName: String?
    }
    struct Apply: Content { let note: String? }
    struct Application: Content {
        let _id: String
        let team: String
        let player: String
        let playerName: String
        let playerImage: String?
        let origin: String?
        let departure: String?
        let note: String?
        let created: Date
        var status: String
        var transfer: String?
    }
    struct ApplicationView: Content {
        let id: String
        let player: String
        let playerName: String
        let playerImage: String?
        let note: String?
        let created: Date
        let status: String
    }
    struct Settings: Content {
        let profile: Profile
        let transferOpen: Bool
        let transfersEnabled: Bool
        let applications: [ApplicationView]
    }
    struct PlayerApplication: Content {
        let id: String
        let team: String
        let teamName: String
        let status: String
        let created: Date
    }
    struct Market: Content {
        let clubs: [Club]
        let applications: [PlayerApplication]
        let applicationsEnabled: Bool
        let transferable: Bool
        let transferOpen: Bool
        let currentTeam: String?
    }

    static func register(_ protected: RoutesBuilder) {
        let team = protected.grouped("team-recruiting", ":teamId")
        team.get(use: settings)
        team.put(use: save)
        team.post("applications", ":id", "accept", use: accept)
        team.post("applications", ":id", "decline", use: decline)
        let player = protected.grouped("player-account", "recruiting")
        player.get(use: market)
        player.post(":teamId", "apply", use: apply)
        player.post("applications", ":id", "cancel", use: cancel)
    }

    static func profile(_ id: String, on db: Database) async throws -> Profile {
        try await DisciplineService(db: db).collection(profiles).findOne(["_id": id], as: Profile.self).get()
            ?? Profile(open: false)
    }

    static func text(_ value: String?, max: Int) throws -> String? {
        let cleaned = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (cleaned?.count ?? 0) <= max else { throw Abort(.badRequest, reason: "Maximal \(max) Zeichen pro Feld.") }
        return cleaned?.isEmpty == false ? cleaned : nil
    }

    @Sendable static func settings(_ req: Request) async throws -> Settings {
        let team = try await ApplicationAccess.requireTeam(req.parameters.require("teamId", as: UUID.self), req: req)
        let id = try team.requireID().uuidString
        let rows = try await DisciplineService(db: req.db).collection(applications).find(["team": id], as: Application.self)
            .sort(["created": -1]).limit(100).allResults().get()
        let open = try await SeasonTransfers.isOpen(on: req.db)
        return try await Settings(profile: profile(id, on: req.db), transferOpen: open,
            transfersEnabled: open, applications: rows.map {
                ApplicationView(id: $0._id, player: $0.player, playerName: $0.playerName, playerImage: $0.playerImage,
                                note: $0.note, created: $0.created, status: $0.status)
            })
    }

    @Sendable static func save(_ req: Request) async throws -> Profile {
        let team = try await ApplicationAccess.requireTeam(req.parameters.require("teamId", as: UUID.self), req: req)
        let input = try req.content.decode(Profile.self)
        let profile = try Profile(open: input.open, description: text(input.description, max: 1500),
                                  requirements: text(input.requirements, max: 1500), costs: text(input.costs, max: 500))
        let encoded = try BSONEncoder().encode(profile)
        let result = try await DisciplineService(db: req.db).collection(profiles).upsert(
            ["$set": ["open": profile.open, "description": encoded["description"] ?? Null(),
                      "requirements": encoded["requirements"] ?? Null(), "costs": encoded["costs"] ?? Null()] as Document],
            where: ["_id": try team.requireID().uuidString]).get()
        try MongoCommentaryStore.check(result)
        return profile
    }

    @Sendable static func market(_ req: Request) async throws -> Market {
        let (_, player) = try await PlayerAccounts.owner(req)
        guard !player.isFrozen else { throw Abort(.forbidden) }
        let store = DisciplineService(db: req.db)
        let candidates = try await store.collection(profiles).find().allResults().get()
        let teams = try await Team.query(on: req.db).with(\.$league).sort(\.$teamName).all()
        let byID = Dictionary(uniqueKeysWithValues: candidates.compactMap { row in (row["_id"] as? String).map { ($0, row) } })
        // Match resolvedCoverImage without querying once per market entry.
        var ownerPhotos: [UUID: (id: String, url: String)] = [:]
        for team in teams {
            guard let owner = team.$user.id, let id = team.id?.uuidString,
                  let photo = team.coverimg?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !photo.isEmpty else { continue }
            if let current = ownerPhotos[owner], current.id <= id { continue }
            ownerPhotos[owner] = (id, photo)
        }
        let clubs = try teams.map { team -> Club in
            let id = try team.requireID().uuidString
            let profile = try byID[id].map { try BSONDecoder().decode(Profile.self, from: $0) } ?? Profile(open: false)
            let photo = team.coverimg?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cover = photo.isEmpty ? team.$user.id.flatMap { ownerPhotos[$0]?.url } ?? "" : photo
            return Club(id: id, name: team.teamName, logo: team.logo, coverimg: cover, profile: profile,
                        leagueID: team.$league.id, leagueName: team.league?.name)
        }
        let history = try await store.collection(applications).find(["player": try player.requireID().uuidString], as: Application.self)
            .sort(["created": -1]).allResults().get()
        let names = Dictionary(uniqueKeysWithValues: clubs.map { ($0.id, $0.name) })
        let records = history.map { row in
            PlayerApplication(id: row._id, team: row.team, teamName: names[row.team] ?? "Mannschaft", status: row.status, created: row.created)
        }
        let open = try await SeasonTransfers.isOpen(on: req.db)
        let transferable = open ? try await SeasonTransfers.profileStatus(for: player, windowOpen: true, on: req.db).transferable : false
        return Market(clubs: clubs, applications: records,
                      applicationsEnabled: transferable,
                      transferable: transferable, transferOpen: open, currentTeam: player.$team.id?.uuidString)
    }

    @Sendable static func apply(_ req: Request) async throws -> HTTPStatus {
        let (_, owner) = try await PlayerAccounts.owner(req)
        let playerID = try owner.requireID()
        let target = try req.parameters.require("teamId", as: UUID.self)
        let note = try text(req.content.decode(Apply.self).note, max: 1000)
        let created: Application? = try await req.db.transaction { db in
            guard let player = try await Player.find(playerID, on: db), !player.isFrozen,
                  player.$team.id != target, player.$team.id != nil || player.lastDepartureID != nil || player.poolRegistration == true else {
                throw Abort(.forbidden, reason: "Für dieses Spielerprofil ist keine Bewerbung möglich.")
            }
            let store = DisciplineService(db: db)
            if try await store.collection(applications).findOne([
                "player": playerID.uuidString, "team": target.uuidString, "status": "pending"
            ]).get() != nil { return nil }
            guard try await SeasonTransfers.isOpen(on: db) else {
                throw Abort(.forbidden, reason: "Das Transferfenster ist geschlossen.")
            }
            guard try await SeasonTransfers.profileStatus(for: player, windowOpen: true, on: db).transferable else {
                throw Abort(.forbidden, reason: "Du bist derzeit nicht transferierbar.")
            }
            guard try await Team.find(target, on: db) != nil, try await profile(target.uuidString, on: db).open else {
                throw Abort(.conflict, reason: "Dieses Team nimmt derzeit keine Bewerbungen an.")
            }
            // Serialize applications with other submissions and membership changes.
            player.membershipRevision = UUID()
            try await player.update(on: db)
            let row = Application(_id: UUID().uuidString, team: target.uuidString, player: playerID.uuidString,
                playerName: player.name, playerImage: player.image, origin: player.$team.id?.uuidString,
                departure: player.lastDepartureID?.uuidString, note: note, created: Date(), status: "pending")
            let result = try await store.collection(applications).upsert(
                ["$setOnInsert": try BSONEncoder().encode(row)], where: ["_id": row._id]).get()
            try MongoCommentaryStore.check(result)
            return row
        }
        if let created { await notifyManager(about: created, teamID: target, req: req) }
        return .noContent
    }

    static func notifyManager(about application: Application, teamID: UUID, req: Request) async {
        await AccountNotice.send(AccountNotice.team(teamID, req: req), title: "Neue Bewerbung",
            body: "\(application.playerName) möchte bei euch mitspielen.", type: "recruiting.application",
            path: "/management/transfer/applications?teamId=\(teamID)", fields: ["teamId": teamID.uuidString],
            mail: true, req: req)
    }

    @Sendable static func cancel(_ req: Request) async throws -> HTTPStatus {
        let (_, player) = try await PlayerAccounts.owner(req)
        let id = try req.parameters.require("id", as: UUID.self)
        let store = DisciplineService(db: req.db)
        let ownerFilter: Document = ["_id": id.uuidString, "player": try player.requireID().uuidString]
        var pendingFilter = ownerFilter
        pendingFilter["status"] = "pending"
        if try await store.set(applications, where: pendingFilter,
            changes: ["$set": ["status": "cancelled"] as Document]) { return .noContent }
        guard let row = try await store.collection(applications).findOne(ownerFilter, as: Application.self).get() else {
            throw Abort(.notFound)
        }
        guard row.status == "cancelled" else {
            throw Abort(.conflict, reason: "Diese Bewerbung ist nicht mehr offen.")
        }
        return .noContent
    }

    static func expirePending(for playerID: UUID, on db: Database) async throws {
        let collection = try DisciplineService(db: db).collection(applications)
        let result = try await collection.updateMany(
            where: ["player": playerID.uuidString, "status": "pending"],
            to: ["$set": ["status": "expired"] as Document]
        ).get()
        try MongoCommentaryStore.check(result)
    }

    @Sendable static func accept(_ req: Request) async throws -> HTTPStatus {
        let teamID = try req.parameters.require("teamId", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(teamID, req: req)
        let id = try req.parameters.require("id")
        let accepted: Transfer? = try await req.db.transaction { db in
            let store = DisciplineService(db: db)
            let filter: Document = ["_id": id, "team": teamID.uuidString]
            guard let application = try await store.collection(applications).findOne(filter, as: Application.self).get() else {
                throw Abort(.notFound)
            }
            if application.status == "accepted" { return nil }
            guard application.status == "pending", let playerID = UUID(uuidString: application.player),
                  let player = try await Player.find(playerID, on: db), player.$team.id?.uuidString == application.origin,
                  player.lastDepartureID?.uuidString == application.departure else {
                throw Abort(.conflict, reason: "Die Bewerbung ist nicht mehr aktuell.")
            }
            let transfer = try await SeasonTransfers.completeApplication(playerID: playerID, teamID: teamID, req: req, on: db)
            var pendingFilter = filter
            pendingFilter["status"] = "pending"
            guard try await store.set(applications, where: pendingFilter, changes: ["$set": [
                "status": "accepted", "transfer": try transfer.requireID().uuidString
            ] as Document]) else { throw Abort(.conflict) }
            try await expirePending(for: playerID, on: db)
            return transfer
        }
        if let accepted {
            await MembershipNotice.application(accepted.player, team: team, accepted: true, req: req)
            await MembershipNotice.transfer(accepted, req: req, application: true)
        }
        return .noContent
    }

    @Sendable static func decline(_ req: Request) async throws -> HTTPStatus {
        let teamID = try req.parameters.require("teamId", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(teamID, req: req)
        let id = try req.parameters.require("id")
        let store = DisciplineService(db: req.db)
        guard let application = try await store.collection(applications).findOne(
            ["_id": id, "team": teamID.uuidString], as: Application.self).get(),
              let player = UUID(uuidString: application.player),
              try await store.set(applications,
            where: ["_id": id, "team": teamID.uuidString, "status": "pending"],
            changes: ["$set": ["status": "declined"] as Document]) else { throw Abort(.conflict) }
        await MembershipNotice.application(player, team: team, accepted: false, req: req)
        return .noContent
    }
}
