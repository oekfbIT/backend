//
//
//  Copyright © 2023.
//  Alon Yakobichvili
//  All rights reserved.
//

import Fluent
import FluentMongoDriver
import MongoKitten
import Vapor
import Leaf

func routes(_ app: Application) throws {
    // Only deliberately public, response-shaped controllers belong here. Database
    // model CRUD controllers must never be registered directly on `app` because
    // Fluent models contain private fields (emails, ID documents, balances, etc.).
    let publicRoutes: [RouteCollection] = [
        ChatbotController(),
        HomepageController(path: "client"),
        ClientController(path: "webClient"),
        CommentatorController(),
        PulseCommunityController(),
        VeoSyncController(),   // secured by its own service key (VEO_SYNC_SERVICE_KEY)
        TeamPaymentController(),
        AppController(path: "app"),
        AdminController(path: "admin"),
        LegalDocumentController(path: "legal"),
        RegistrationDocumentsController(),
        EmailActionController()
    ]

    // Legacy/root CRUD endpoints are retained for administrator compatibility,
    // but are now protected as one fail-closed group.
    let adminOnlyRoutes: [RouteCollection] = [
        EmailTemplateController(),
        UserController(path: "users"),
        TeamController(path: "teams"),
        PlayerController(path: "players"),
        LeagueController(path: "leagues"),
        SeasonController(path: "seasons"),
        StadiumController(path: "stadiums"),
        MatchController(path: "matches"),
        MatchEventController(path: "events"),
        RefereeController(path: "referees"),
        TeamRegistrationController(path: "registrations"),
        ConversationController(path: "chat"),
        NewsController(path: "news"),
        RechnungsController(path: "finanzen"),
        ScraperDetailController(),
        TransferController(path: "transfers"),
        TransferSettingsController(path: "transferSettings"),
        SponsorController(path: "sponsor"),
        PeopleEventController(path: "people-events")
    ]

    // Team postponement remains available to signed-in application users. Its
    // records are no longer anonymously enumerable.
    let authenticatedRoutes: [RouteCollection] = [
        PostponeRequestController(path: "postpone")
    ]
    
    app.get("status") { req async -> String in
        "Status Online!"
    }
    
    let protected = app.grouped(
        Token.authenticator(),
        User.guardMiddleware(),
        ProtectedResponseMiddleware()
    )
    PlayerAccounts.register(app, protected: protected)
    PlayerPool.register(app, protected)
    Recruiting.register(protected)
    TeamChat.register(protected)
    TeamInventory.register(protected)
    TeamMatchAllowances.register(protected)
    let adminOnly = protected.grouped(AdminOnlyMiddleware())
    protected.get("app", "session") { _ async -> HTTPStatus in
        .noContent
    }
    adminOnly.grouped(PermissionMiddleware(.usersDelete))
        .post("admin", "sessions", "revoke-all") { req async throws -> Response in
            guard let mongo = req.db as? MongoDatabaseRepresentable else {
                throw Abort(.serviceUnavailable)
            }
            let reply = try await mongo.raw[Token.schema].deleteAll(where: Document()).get()
            guard reply.ok == 1, reply.writeConcernError == nil, (reply.writeErrors ?? []).isEmpty else {
                throw Abort(.serviceUnavailable, reason: "Session revocation could not be confirmed.")
            }
            return Response(status: .noContent)
        }
    app.get("app", "live-ticker", ":id") { req async throws in try await LiveTicker.read(req: req) }
    HomeFeed.register(publicRoutes: app.grouped("app"),
                      adminRoutes: adminOnly.grouped("admin").grouped(PermissionMiddleware(.contentManage)))
    AppMaintenance.register(
        publicRoutes: app.grouped("app"),
        adminRoutes: adminOnly.grouped("admin").grouped(PermissionMiddleware(.contentManage))
    )

    try StrafsenatController(path: "strafsenat").boot(routes: adminOnly.grouped(PermissionMiddleware(.disciplineManage)))

    let emailController = EmailController()
    adminOnly.get("sendTestEmail", use: emailController.sendTestEmail)

    let scraperController = ScraperController()
    adminOnly.get("scraper", "league", ":id") { req -> EventLoopFuture<HTTPStatus> in
        try scraperController.scrapeLeagueDetails(req: req)
    }

    try publicRoutes.forEach { try app.register(collection: $0) }
    PeopleEventController(path: "people-events").setupPublicRoutes(on: app)
    try authenticatedRoutes.forEach { try $0.boot(routes: protected.grouped(ExcludePlayerAccounts())) }
    try adminOnlyRoutes.forEach { try $0.boot(routes: adminOnly) }
}
