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
        var image: String? = nil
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

    struct Batch: Content {
        struct NamedItem: Content { let id: UUID; let name: String }
        let items: [NamedItem]
        let category: Category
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
        inventory.on(.POST, "items", "batch", body: .collect(maxSize: "750kb"), use: createBatch)
        inventory.get("items", ":item", "photo", use: photo)
        inventory.post("items", ":item", "move", use: move)
    }

    static func access(_ req: Request) async throws -> Access {
        let id = try req.parameters.require("teamId", as: UUID.self)
        let user = try req.auth.require(User.self)
        if user.type == .player {
            let player = try await PlayerAccounts.teamPlayer(req, teamID: id)
            guard !player.isFrozen, player.$team.id == id, let team = try await Team.find(id, on: req.db) else { throw Abort(.forbidden) }
            let root = try await ClubMembership.primary(team, on: req.db)
            let holder = root.id == id ? player : try await PlayerAccounts.teamPlayer(req, teamID: root.requireID())
            return try Access(team: root, person: Holder(id: holder.requireID().uuidString, name: holder.name, quantity: 0), manager: false)
        }
        guard user.type == .team, let team = try await Team.find(id, on: req.db), team.$user.id == user.id else { throw Abort(.forbidden) }
        let root = try await ClubMembership.primary(team, on: req.db)
        return try Access(team: root, person: Holder(id: user.requireID().uuidString, name: root.teamName, quantity: 0), manager: true)
    }

    static func documentStore(_ req: Request) -> DisciplineService { DisciplineService(db: req.db) }

    static func items(_ access: Access, _ req: Request) async throws -> [Item] {
        let team = try access.team.requireID().uuidString
        return try await documentStore(req).collection(collection).find(["team": team]).project(["photo": 0]).decode(Item.self).allResults().get()
    }

    @Sendable static func list(_ req: Request) async throws -> Snapshot {
        let access = try await access(req)
        let rows = try await items(access, req).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let players = try await Player.query(on: req.db)
            .filter(\.$team.$id == access.team.requireID()).filter(\.$frozenHistoryTargetID == nil).sort(\.$name).all()
        let roster = try players.map { try Holder(id: $0.requireID().uuidString, name: $0.name, quantity: 0, image: $0.image) }
        let byID = Dictionary(uniqueKeysWithValues: roster.map { ($0.id, $0) })
        return Snapshot(me: access.person.id, manager: access.manager, players: access.manager ? roster : [], items: rows.map { row in
            let kit = row.category == .homeJersey ? access.team.trikot.home : row.category == .awayJersey ? access.team.trikot.away : ""
            return ItemView(id: row._id, name: row.name, category: row.category, hasPhoto: row.hasPhoto,
                            jerseyImage: kit.isEmpty ? nil : kit, available: row.available + row.washing, washing: 0,
                            holders: row.holders.map { holder in
            var holder = holder
            holder.image = byID[holder.id]?.image
            return holder
        })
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
        try validatePhoto(input.photo)
        try await save(input, name: validatedName(input.name), access: access, req: req)
        return .noContent
    }

    @Sendable static func createBatch(_ req: Request) async throws -> HTTPStatus {
        let access = try await access(req)
        guard access.manager else { throw Abort(.forbidden) }
        let batch = try req.content.decode(Batch.self)
        guard (2...20).contains(batch.items.count), Set(batch.items.map(\.id)).count == batch.items.count
        else { throw Abort(.badRequest, reason: "Bitte gib 2 bis 20 einzelne Artikel an.") }
        try validatePhoto(batch.photo)
        let names = try batch.items.map { try validatedName($0.name) }
        guard Set(names.map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }).count == names.count
        else { throw Abort(.badRequest, reason: "Bitte gib jedem Artikel einen eindeutigen Namen.") }
        for (row, name) in zip(batch.items, names) {
            let item = Create(id: row.id, name: name, category: batch.category, quantity: 1, photo: batch.photo)
            try await save(item, name: name, access: access, req: req)
        }
        return .noContent
    }

    static func validatedName(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...100).contains(name.count) else { throw Abort(.badRequest, reason: "Artikelname ungültig.") }
        return name
    }

    static func validatePhoto(_ photo: String?) throws {
        if let photo {
            guard let data = Data(base64Encoded: photo), data.count <= 512 * 1024,
                  data.starts(with: [0xff, 0xd8, 0xff]) else { throw Abort(.badRequest, reason: "Das Foto muss ein JPEG bis 512 KB sein.") }
        }
    }

    static func save(_ input: Create, name: String, access: Access, req: Request) async throws {
        guard (1...999).contains(input.quantity) else { throw Abort(.badRequest, reason: "Menge ungültig.") }
        let team = try access.team.requireID().uuidString
        let item = Item(_id: "\(team):\(input.id)", team: team, name: name, category: input.category, photo: input.photo, hasPhoto: input.photo != nil,
                        available: input.quantity, washing: 0, holders: [],
                        history: [Movement(id: input.id, item: name, action: .created, quantity: input.quantity,
                                           actor: access.person.name, holder: nil, date: Date())], revision: 0)
        let result = try await documentStore(req).collection(collection).upsert(
            ["$setOnInsert": try BSONEncoder().encode(item)], where: ["_id": item._id, "team": team]).get()
        try MongoCommentaryStore.check(result)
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
        guard (1...999).contains(input.quantity), ![.created, .wash, .washBack].contains(input.action) else { throw Abort(.badRequest) }
        guard input.holder == nil || access.manager else { throw Abort(.forbidden) }
        guard input.action != .restock || access.manager else { throw Abort(.forbidden) }

        let store = documentStore(req)
        let filter: Document = ["_id": id, "team": team]
        for _ in 0..<5 {
            guard let row = try await store.collection(collection).findOne(filter).get() else { throw Abort(.notFound) }
            var item = try BSONDecoder().decode(Item.self, from: row)
            if item.history.contains(where: { $0.id == input.id }) { return .noContent }
            let revision = item.revision
            // Retired wash state counts as available stock.
            item.available += item.washing
            item.washing = 0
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
            case .putBack, .consume:
                guard let index, item.holders[index].quantity >= quantity else { throw Abort(.conflict, reason: "Nicht genug zugeteilt.") }
                holderName = item.holders[index].name
                item.holders[index].quantity -= quantity
                if item.holders[index].quantity == 0 { item.holders.remove(at: index) }
                if input.action == .putBack { item.available += quantity }
            case .restock:
                guard item.available + item.holders.reduce(0, { $0 + $1.quantity }) + quantity <= 999
                else { throw Abort(.conflict, reason: "Maximal 999 Einheiten pro Artikel.") }
                item.available += quantity
            case .created, .wash, .washBack:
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
