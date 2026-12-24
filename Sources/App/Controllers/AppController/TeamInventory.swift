import Vapor
import Fluent
import MongoKitten

enum TeamInventory {
    static let collection = "team_inventory"

    enum Category: String, Content {
        case homeJersey, awayJersey, equipment, supplies, other
    }

    enum Action: String, Content {
        case created, take, putBack, wash, washBack, restock, consume
    }

    struct Holder: Content {
        let id: String
        let name: String
        var quantity: Int
    }

    struct Movement: Content {
        let id: UUID
        let item: String
        let action: Action
        let quantity: Int
        let actor: String
        let holder: String?
        let date: Date
    }

    struct Item: Content {
        let _id: String
        let team: String
        let name: String
        let category: Category
        let photo: String?
        let hasPhoto: Bool
        var available: Int
        var washing: Int
        var holders: [Holder]
        var history: [Movement]
        var revision: Int
    }

    struct ItemView: Content {
        let id: String
        let name: String
        let category: Category
        let hasPhoto: Bool
        let jerseyImage: String?
        let available: Int
        let washing: Int
        let holders: [Holder]
    }

    struct Snapshot: Content {
        let me: String
        let manager: Bool
        let players: [Holder]
        let items: [ItemView]
    }

    struct Create: Content {
        let id: UUID
        let name: String
        let category: Category
        let quantity: Int
        let photo: String?
    }

    struct Move: Content {
        let id: UUID
        let action: Action
        let quantity: Int
        let holder: String?
    }

    struct Photo: Content { let base64: String }

    struct Access {
        let team: Team
        let person: Holder
        let manager: Bool
    }

    static func register(_ protected: RoutesBuilder) {
        let inventory = protected.grouped("team-inventory", ":teamId")
        inventory.get(use: list)
        inventory.get("history", use: history)
        inventory.on(.POST, "items", body: .collect(maxSize: "750kb"), use: create)
        inventory.get("items", ":item", "photo", use: photo)
        inventory.post("items", ":item", "move", use: move)
    }

    static func access(_ req: Request) async throws -> Access {
        let id = try req.parameters.require("teamId", as: UUID.self)
        let user = try req.auth.require(User.self)
        if user.type == .player {
            let (_, player) = try await PlayerAccounts.owner(req)
            guard !player.isFrozen, player.$team.id == id, let team = try await Team.find(id, on: req.db) else { throw Abort(.forbidden) }
            return try Access(team: team, person: Holder(id: player.requireID().uuidString, name: player.name, quantity: 0), manager: false)
        }
        guard user.type == .team, let team = try await Team.find(id, on: req.db), team.$user.id == user.id else { throw Abort(.forbidden) }
        return try Access(team: team, person: Holder(id: user.requireID().uuidString, name: team.teamName, quantity: 0), manager: true)
    }

    static func documentStore(_ req: Request) -> DisciplineService { DisciplineService(db: req.db) }

    static func items(_ access: Access, _ req: Request) async throws -> [Item] {
        let team = try access.team.requireID().uuidString
        return try await documentStore(req).collection(collection).find(["team": team]).project(["photo": 0]).decode(Item.self).allResults().get()
    }

    @Sendable static func list(_ req: Request) async throws -> Snapshot {
        let access = try await access(req)
        let rows = try await items(access, req).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let players = access.manager ? try await Player.query(on: req.db)
            .filter(\.$team.$id == access.team.requireID()).filter(\.$frozenHistoryTargetID == nil).sort(\.$name).all() : []
        return Snapshot(me: access.person.id, manager: access.manager, players: try players.map {
            try Holder(id: $0.requireID().uuidString, name: $0.name, quantity: 0)
        }, items: rows.map { row in
            let kit = row.category == .homeJersey ? access.team.trikot.home : row.category == .awayJersey ? access.team.trikot.away : ""
            return ItemView(id: row._id, name: row.name, category: row.category, hasPhoto: row.hasPhoto,
                            jerseyImage: kit.isEmpty ? nil : kit, available: row.available, washing: row.washing, holders: row.holders)
        })
    }

    @Sendable static func history(_ req: Request) async throws -> [Movement] {
        let access = try await access(req)
        let rows = try await items(access, req)
        return Array(rows.flatMap(\.history).sorted { $0.date > $1.date }.prefix(250))
    }

    @Sendable static func create(_ req: Request) async throws -> HTTPStatus {
        let access = try await access(req)
        guard access.manager else { throw Abort(.forbidden) }
        let input = try req.content.decode(Create.self)
        let name = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...100).contains(name.count), (1...999).contains(input.quantity) else { throw Abort(.badRequest, reason: "Name oder Menge ungültig.") }
        if let photo = input.photo {
            guard let data = Data(base64Encoded: photo), data.count <= 512 * 1024,
                  data.starts(with: [0xff, 0xd8, 0xff]) else { throw Abort(.badRequest, reason: "Das Foto muss ein JPEG bis 512 KB sein.") }
        }
        let team = try access.team.requireID().uuidString
        let item = Item(_id: "\(team):\(input.id)", team: team, name: name, category: input.category, photo: input.photo, hasPhoto: input.photo != nil,
                        available: input.quantity, washing: 0, holders: [],
                        history: [Movement(id: input.id, item: name, action: .created, quantity: input.quantity,
                                           actor: access.person.name, holder: nil, date: Date())], revision: 0)
        let result = try await documentStore(req).collection(collection).upsert(
            ["$setOnInsert": try BSONEncoder().encode(item)], where: ["_id": item._id, "team": team]).get()
        try MongoCommentaryStore.check(result)
        return .noContent
    }

    @Sendable static func photo(_ req: Request) async throws -> Photo {
        let access = try await access(req)
        let team = try access.team.requireID().uuidString
        let id = try req.parameters.require("item")
        guard let row = try await documentStore(req).collection(collection).findOne(["_id": id, "team": team]).get(),
              let photo = row["photo"] as? String else { throw Abort(.notFound) }
        return Photo(base64: photo)
    }

    @Sendable static func move(_ req: Request) async throws -> HTTPStatus {
        let access = try await access(req)
        let team = try access.team.requireID().uuidString
        let id = try req.parameters.require("item")
        let input = try req.content.decode(Move.self)
        guard (1...999).contains(input.quantity), input.action != .created else { throw Abort(.badRequest) }
        guard input.holder == nil || access.manager else { throw Abort(.forbidden) }
        guard input.action != .restock || access.manager else { throw Abort(.forbidden) }

        let store = documentStore(req)
        let filter: Document = ["_id": id, "team": team]
        for _ in 0..<5 {
            guard let row = try await store.collection(collection).findOne(filter).get() else { throw Abort(.notFound) }
            var item = try BSONDecoder().decode(Item.self, from: row)
            if item.history.contains(where: { $0.id == input.id }) { return .noContent }
            let revision = item.revision
            let holderID = input.holder ?? access.person.id
            let index = item.holders.firstIndex { $0.id == holderID }
            var holderName: String?
            let quantity = input.quantity
            switch input.action {
            case .take:
                guard item.available >= quantity else { throw Abort(.conflict, reason: "Nicht genug verfügbar.") }
                var holder = access.person
                if let target = input.holder {
                    guard let uuid = UUID(uuidString: target), let player = try await Player.find(uuid, on: req.db),
                          player.$team.id?.uuidString == team, !player.isFrozen else { throw Abort(.forbidden) }
                    holder = Holder(id: target, name: player.name, quantity: 0)
                }
                holderName = holder.name
                if let index { item.holders[index].quantity += quantity }
                else { holder.quantity = quantity; item.holders.append(holder) }
                item.available -= quantity
            case .putBack, .wash, .consume:
                guard let index, item.holders[index].quantity >= quantity else { throw Abort(.conflict, reason: "Nicht genug zugeteilt.") }
                holderName = item.holders[index].name
                item.holders[index].quantity -= quantity
                if item.holders[index].quantity == 0 { item.holders.remove(at: index) }
                if input.action == .wash { item.washing += quantity }
                if input.action == .putBack { item.available += quantity }
            case .washBack:
                guard item.washing >= quantity else { throw Abort(.conflict, reason: "Nicht genug in der Wäsche.") }
                item.washing -= quantity
                item.available += quantity
            case .restock:
                guard item.available + item.washing + item.holders.reduce(0, { $0 + $1.quantity }) + quantity <= 999
                else { throw Abort(.conflict, reason: "Maximal 999 Einheiten pro Artikel.") }
                item.available += quantity
            case .created:
                throw Abort(.badRequest)
            }
            item.history = Array((item.history + [Movement(id: input.id, item: item.name, action: input.action, quantity: quantity,
                                                           actor: access.person.name, holder: holderName, date: Date())]).suffix(250))
            item.revision += 1
            var compare = filter
            compare["revision"] = revision
            let encoded = try BSONEncoder().encode(item)
            var update: Document = ["available": item.available, "washing": item.washing, "revision": item.revision]
            update["holders"] = encoded["holders"]
            update["history"] = encoded["history"]
            if try await store.set(collection, where: compare, changes: ["$set": update]) { return .noContent }
        }
        throw Abort(.conflict, reason: "Der Bestand wurde gerade geändert. Bitte versuche es erneut.")
    }
}


struct TeamInventoryIndexes: AsyncMigration {
    func prepare(on db: Database) async throws {
        try await DisciplineService(db: db).collection(TeamInventory.collection)
            .createIndex(named: "team_inventory_team", keys: ["team": 1]).get()
    }

    func revert(on db: Database) async throws {}
}
