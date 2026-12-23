import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor

struct VeoVisibility: Content {
    let showVeoOnOldHomepage: Bool
    let showVeoOnNewDashboard: Bool
    let showVeoOnApp: Bool

    init(showVeoOnOldHomepage: Bool, showVeoOnNewDashboard: Bool, showVeoOnApp: Bool = false) {
        self.showVeoOnOldHomepage = showVeoOnOldHomepage
        self.showVeoOnNewDashboard = showVeoOnNewDashboard
        self.showVeoOnApp = showVeoOnApp
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        showVeoOnOldHomepage = try values.decode(Bool.self, forKey: .showVeoOnOldHomepage)
        showVeoOnNewDashboard = try values.decode(Bool.self, forKey: .showVeoOnNewDashboard)
        showVeoOnApp = try values.decodeIfPresent(Bool.self, forKey: .showVeoOnApp) ?? false
    }

    static let disabled = VeoVisibility(showVeoOnOldHomepage: false, showVeoOnNewDashboard: false)
}

struct VeoVisibilityUpdate: Content {
    let showVeoOnOldHomepage: Bool?
    let showVeoOnNewDashboard: Bool?
    let showVeoOnApp: Bool?
}

struct VeoVisibilityStore {
    let database: Database

    private var collection: MongoCollection {
        get throws {
            guard let mongo = database as? MongoDatabaseRepresentable else {
                throw Abort(.serviceUnavailable)
            }
            return mongo.raw["veo_visibility"]
        }
    }

    func read() async throws -> VeoVisibility {
        try await collection.findOne(["_id": "global"], as: VeoVisibility.self).get() ?? .disabled
    }

    func update(_ update: VeoVisibilityUpdate) async throws -> VeoVisibility {
        var fields = Document()
        var defaults = Document()
        if let value = update.showVeoOnOldHomepage { fields["showVeoOnOldHomepage"] = value }
        else { defaults["showVeoOnOldHomepage"] = false }
        if let value = update.showVeoOnNewDashboard { fields["showVeoOnNewDashboard"] = value }
        else { defaults["showVeoOnNewDashboard"] = false }
        if let value = update.showVeoOnApp { fields["showVeoOnApp"] = value }
        else { defaults["showVeoOnApp"] = false }
        guard !fields.isEmpty else { throw Abort(.badRequest) }
        let reply = try await collection.upsert(["$set": fields, "$setOnInsert": defaults], where: ["_id": "global"]).get()
        guard reply.ok == 1, reply.writeConcernError == nil, (reply.writeErrors ?? []).isEmpty else { throw reply }
        return try await read()
    }

    static func response(_ visibility: VeoVisibility) throws -> Response {
        let response = Response(status: .ok)
        try response.content.encode(visibility)
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return response
    }

    static func readResponse(req: Request) async throws -> Response {
        try await response(VeoVisibilityStore(database: req.db).read())
    }
}

struct VeoVisibilityMiddleware: AsyncMiddleware {
    enum Surface {
        case oldHomepage, newDashboard, app
    }
    let surface: Surface

    func respond(to req: Request, chainingTo next: AsyncResponder) async throws -> Response {
        let visibility = try await VeoVisibilityStore(database: req.db).read()
        let enabled: Bool
        switch surface {
        case .oldHomepage: enabled = visibility.showVeoOnOldHomepage
        case .newDashboard: enabled = visibility.showVeoOnNewDashboard
        case .app: enabled = visibility.showVeoOnApp
        }
        guard enabled else {
            return Response(status: .notFound, headers: ["Cache-Control": "no-store"])
        }
        let response = try await next.respond(to: req)
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return response
    }
}
