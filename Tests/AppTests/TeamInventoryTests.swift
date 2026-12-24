@testable import App
import MongoKitten
import Fluent
import FluentMongoDriver
import XCTVapor

final class TeamInventoryTests: XCTestCase {
    func testInventoryPermissionsAndMovementHistory() async throws {
        guard let port = Environment.get("SEASON_TEST_MONGO_PORT") else { throw XCTSkip("Isolated MongoDB required") }
        let app = Application(.testing)
        try app.databases.use(.mongo(connectionString: "mongodb://127.0.0.1:\(port)/oekfb_inventory_test_\(UUID())"), as: .mongo)
        defer { try? (app.db as? MongoDatabaseRepresentable)?.raw.drop().wait(); app.shutdown() }
        try await TeamInventoryIndexes().prepare(on: app.db)
        let manager = User(id: UUID(), userID: "manager", type: .team, firstName: "Team", lastName: "Owner",
                           email: "manager@test.example", passwordHash: "test")
        let user = User(id: UUID(), userID: "player", type: .player, firstName: "Player", lastName: "One",
                        email: "player@test.example", passwordHash: "test")
        try await manager.create(on: app.db)
        try await user.create(on: app.db)
        let team = Team(sid: "inventory", userId: manager.id, leagueId: UUID(), leagueCode: nil, points: 0, coverimg: "",
                        logo: "", teamName: "Inventory Team", foundationYear: nil, membershipSince: nil, averageAge: nil,
                        coach: nil, trikot: Trikot(home: "https://example.com/home.png", away: "https://example.com/away.png"),
                        usremail: nil, usrpass: nil, usrtel: nil)
        try await team.create(on: app.db)
        let teamID = try team.requireID()
        let player = Player(sid: "inventory-player", image: "https://example.com/player.jpg", team_oeid: nil, email: nil, name: "Player", number: "1",
                            birthday: "", teamID: teamID, nationality: "", position: "", eligibility: .Spielberechtigt,
                            registerDate: "", identification: nil, status: true)
        try await player.create(on: app.db)
        let playerID = try player.requireID()
        try await DisciplineService(db: app.db).insertOnce(PlayerAccounts.links, id: playerID,
                                                          fields: ["userId": try user.requireID().uuidString])
        let req = Request(application: app, on: app.eventLoopGroup.next())
        req.parameters.set("teamId", to: teamID.uuidString)
        req.auth.login(manager)
        let photo = Data([0xff, 0xd8, 0xff, 0xd9]).base64EncodedString()
        let input = TeamInventory.Create(id: UUID(), name: "Heimtrikot", category: .homeJersey, quantity: 2, photo: photo)
        try req.content.encode(input)
        _ = try await TeamInventory.create(req)
        let listing = try await TeamInventory.list(req)
        let item = try XCTUnwrap(listing.items.first)
        XCTAssertEqual(item.jerseyImage, team.trikot.home)
        XCTAssertTrue(item.hasPhoto)
        req.parameters.set("item", to: item.id)
        let storedPhoto = try await TeamInventory.photo(req)
        XCTAssertEqual(storedPhoto.base64, photo)

        req.auth.login(user)
        try req.content.encode(TeamInventory.Move(id: UUID(), action: .take, quantity: 1, holder: playerID.uuidString))
        do { _ = try await TeamInventory.move(req); XCTFail("Players may not supply a target holder") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        try req.content.encode(TeamInventory.Move(id: UUID(), action: .take, quantity: 1, holder: nil))
        _ = try await TeamInventory.move(req)
        _ = try await TeamInventory.move(req)
        let taken = try await TeamInventory.list(req)
        XCTAssertEqual(taken.items.first?.available, 1)
        XCTAssertEqual(taken.items.first?.holders.first?.quantity, 1)

        XCTAssertEqual(taken.items.first?.holders.first?.image, "https://example.com/player.jpg")
        try req.content.encode(TeamInventory.Move(id: UUID(), action: .wash, quantity: 1, holder: nil))
        do { _ = try await TeamInventory.move(req); XCTFail("Laundry movements are retired") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .badRequest) }
        let stock = DisciplineService(db: app.db)
        let seeded = try await stock.set(TeamInventory.collection, where: ["_id": item.id],
                                         changes: ["$set": ["available": 0, "washing": 1] as Document])
        XCTAssertTrue(seeded)
        let normalized = try await TeamInventory.list(req)
        XCTAssertEqual(normalized.items.first?.available, 1)
        XCTAssertEqual(normalized.items.first?.washing, 0)
        try req.content.encode(TeamInventory.Move(id: UUID(), action: .putBack, quantity: 1, holder: nil))
        _ = try await TeamInventory.move(req)

        req.auth.login(manager)
        try req.content.encode(TeamInventory.Move(id: UUID(), action: .take, quantity: 1, holder: playerID.uuidString))
        _ = try await TeamInventory.move(req)
        try req.content.encode(TeamInventory.Move(id: UUID(), action: .putBack, quantity: 1, holder: playerID.uuidString))
        _ = try await TeamInventory.move(req)
        let events = try await TeamInventory.history(req)
        XCTAssertEqual(events.count, 5)
        XCTAssertEqual(events.first?.actor, "Inventory Team")
        XCTAssertEqual(events.first?.holder, "Player")

        let batch = TeamInventory.Batch(items: [.init(id: UUID(), name: "Trikot 4"), .init(id: UUID(), name: "Trikot 7")],
                                        category: .awayJersey, photo: nil)
        try req.content.encode(batch)
        _ = try await TeamInventory.createBatch(req)
        _ = try await TeamInventory.createBatch(req)
        let created = try await TeamInventory.list(req).items.filter { $0.category == .awayJersey }
        XCTAssertEqual(created.map(\.name), ["Trikot 4", "Trikot 7"])
        XCTAssertTrue(created.allSatisfy { $0.available == 1 })
        req.auth.login(user)
        do { _ = try await TeamInventory.createBatch(req); XCTFail("Players may not create batches") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
        req.auth.login(user)
        player.$team.id = nil
        try await player.update(on: app.db)
        do { _ = try await TeamInventory.list(req); XCTFail("A former player may not access team inventory") }
        catch let abort as Abort { XCTAssertEqual(abort.status, .forbidden) }
    }
}
