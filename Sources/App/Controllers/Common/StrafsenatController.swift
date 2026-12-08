//
//
//  Copyright © 2023.
//  Alon Yakobichvili
//  All rights reserved.
//
  

import Vapor
import Fluent

final class StrafsenatController: RouteCollection {
    let repository: StandardControllerRepository<Strafsenat>

    init(path: String) {
        self.repository = StandardControllerRepository<Strafsenat>(path: path)
    }

    func setupRoutes(on app: RoutesBuilder) throws {
        let route = app.grouped(PathComponent(stringLiteral: repository.path))
        
        route.post(use: repository.create)
        route.post("batch", use: repository.createBatch)

        route.get(use: index)
        route.get(":id", use: repository.getbyID)
        route.delete(":id") { req async throws -> HTTPStatus in
            try await self.requireLegacy(req)
            return try await self.repository.deleteID(req: req).get()
        }

        route.patch(":id") { req async throws -> Strafsenat in
            try await self.requireLegacy(req)
            return try await self.repository.updateID(req: req).get()
        }
        route.patch("batch") { req async throws -> [Strafsenat] in
            for item in try req.content.decode([Strafsenat].self) {
                try await self.requireLegacy(req, id: item.requireID())
            }
            return try await self.repository.updateBatch(req: req).get()
        }
        
        // Add the close and open routes???
        route.patch(":id","close", use: close)
        route.patch(":id","open", use: open)
    }
   
    struct TeamInfo: Content {
        let id: UUID
        let teamName: String
        let image: String
    }

    struct StrafsenatResponse: Content {
        let id: UUID?
        let text: String?
        let matchID: UUID
        let refID: UUID
        let offen: Bool
        let created: Date?
        let matchDate: Date?
        let gameday: Int
        let leagueName: String?
        let hometeam: TeamInfo
        let awayteam: TeamInfo
    }

    func index(req: Request) async throws -> [StrafsenatResponse] {
        let cases = try await Strafsenat.query(on: req.db).sort(\.$created, .descending).all()
        guard !cases.isEmpty else { return [] }
        let matches = try await Match.query(on: req.db)
            .filter(\.$id ~~ Array(Set(cases.map { $0.$match.id })))
            .with(\.$homeTeam).with(\.$awayTeam)
            .with(\.$season) { $0.with(\.$league) }
            .all()
        let byID = Dictionary(uniqueKeysWithValues: matches.compactMap { match in
            match.id.map { ($0, match) }
        })
        return cases.compactMap { item in
            guard let match = byID[item.$match.id],
                  let home = match.$homeTeam.value, let away = match.$awayTeam.value else { return nil }
            return StrafsenatResponse(
                id: item.id, text: item.text, matchID: item.$match.id, refID: item.refID,
                offen: item.offen, created: item.created, matchDate: match.details.date,
                gameday: match.details.gameday, leagueName: match.season?.league?.name,
                hometeam: TeamInfo(id: match.$homeTeam.id, teamName: home.teamName, image: home.logo),
                awayteam: TeamInfo(id: match.$awayTeam.id, teamName: away.teamName, image: away.logo)
            )
        }
    }

    private func requireLegacy(_ req: Request, id: UUID? = nil) async throws {
        let id = try id ?? req.parameters.require("id", as: UUID.self)
        guard try await DisciplineService(db: req.db).review(id) == nil else {
            throw Abort(.conflict, reason: "Dieser Fall wird über Einzelentscheidungen verwaltet.")
        }
    }

    func close(req: Request) async throws -> HTTPStatus {
        try await setLegacyStatus(req, open: false)
    }

    func open(req: Request) async throws -> HTTPStatus {
        try await setLegacyStatus(req, open: true)
    }

    private func setLegacyStatus(_ req: Request, open: Bool) async throws -> HTTPStatus {
        try await requireLegacy(req)
        let id = try req.parameters.require("id", as: UUID.self)
        guard let record = try await Strafsenat.find(id, on: req.db) else { throw Abort(.notFound) }
        record.offen = open
        try await record.update(on: req.db)
        return .ok
    }

    func boot(routes: RoutesBuilder) throws {
        try setupRoutes(on: routes)
    }
}
