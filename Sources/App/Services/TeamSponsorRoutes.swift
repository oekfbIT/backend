import Fluent
import Vapor

enum TeamSponsorRoutes {
    static func app(on routes: RoutesBuilder) {
        let root = routes.grouped("team", ":teamID", "sponsors")
        root.get { req async throws -> TeamSponsorView in
            try await TeamSponsorship(db: req.db).view(ownedTeam(req))
        }
        root.post("purchase") { req async throws -> HTTPStatus in
            _ = try await ownedTeam(req)
            throw Abort(.paymentRequired, reason: "Sponsorplätze müssen über Stripe bezahlt werden.")
        }
        root.post("checkout") { req async throws -> TeamTopUpResponse in
            try await TeamPaymentController.requirePaymentsEnabled(on: req, pulse: true)
            let input = try req.content.decode(TeamSponsorPurchase.self)
            guard input.expectedLiveMode != nil else { throw Abort(.badRequest, reason: "Zahlungsmodus fehlt. Bitte Seite aktualisieren.") }
            return try await TeamTopUpManager(application: req.application).createSponsor(team: ownedTeam(req),
                user: req.auth.require(User.self), input: input)
        }
        root.get("checkout", ":orderID") { req async throws -> TeamTopUpResponse in
            let order = try await sponsorOrder(req)
            let manager = TeamTopUpManager(application: req.application)
            if order.creditedAt == nil {
                do { try await manager.process(id: order.id) }
                catch { req.logger.warning("Sponsor checkout confirmation deferred") }
            }
            return TeamTopUpResponse(try await manager.store.get(order.id), publishableKey: "", includeSecret: false)
        }
        root.post("checkout", ":orderID", "cancel") { req async throws -> TeamTopUpResponse in
            let order = try await sponsorOrder(req)
            let config = try TeamStripeConfiguration()
            guard config.livemode == order.livemode else { throw Abort(.conflict, reason: "Zahlungsmodus wurde geändert.") }
            let manager = TeamTopUpManager(application: req.application)
            if order.creditedAt == nil, order.status != "expired", order.status != "canceled" {
                guard let session = order.checkoutSessionID else { throw Abort(.conflict, reason: "Bitte Zahlungsstatus erneut prüfen.") }
                let stripe = TeamStripeClient(client: req.client, configuration: config)
                do { try await stripe.expireCheckout(session) }
                catch { try await manager.process(id: order.id); throw error }
                try await manager.process(id: order.id)
            }
            return TeamTopUpResponse(try await manager.store.get(order.id), publishableKey: "", includeSecret: false)
        }
        root.on(.POST, ":slotID", "logo", body: .collect(maxSize: "6mb")) { req async throws -> LogoResponse in
            try await uploadLogo(req, team: ownedTeam(req))
        }
        root.patch(":slotID") { req async throws -> TeamSponsorView in
            try await TeamSponsorship(db: req.db).edit(ownedTeam(req), slotID: req.parameters.require("slotID", as: UUID.self), input: req.content.decode(TeamSponsorEdit.self))
        }
    }

    static func admin(on routes: RoutesBuilder) {
        routes.grouped(PermissionMiddleware(.financesRead)).get("fees", "team-sponsors") { req async throws -> TeamSponsorTariff in
            try await TeamSponsorship(db: req.db).tariff()
        }
        routes.grouped(PermissionMiddleware(.financesManage)).patch("fees", "team-sponsors") { req async throws -> TeamSponsorTariff in
            try await TeamSponsorship(db: req.db).updateTariff(req.content.decode(TeamSponsorTariff.self))
        }
        routes.grouped(PermissionMiddleware(.teamsRead)).get("teams", ":id", "sponsors") { req async throws -> TeamSponsorView in
            try await TeamSponsorship(db: req.db).view(team(req))
        }
        let manage = routes.grouped(PermissionMiddleware(.teamsUpdate)).grouped("teams", ":id", "sponsors")
        manage.post("grant") { req async throws -> TeamSponsorView in
            guard let admin = try req.auth.require(User.self).id else { throw Abort(.unauthorized) }
            return try await TeamSponsorship(db: req.db).grant(team(req), input: req.content.decode(TeamSponsorPurchase.self), complimentaryBy: admin)
        }
        manage.on(.POST, ":slotID", "logo", body: .collect(maxSize: "6mb")) { req async throws -> LogoResponse in
            try await uploadLogo(req, team: team(req))
        }
        manage.patch(":slotID") { req async throws -> TeamSponsorView in
            try await TeamSponsorship(db: req.db).edit(team(req), slotID: req.parameters.require("slotID", as: UUID.self), input: req.content.decode(TeamSponsorEdit.self))
        }
    }

    struct LogoInput: Content { let file: File }
    struct LogoResponse: Content { let url: String }

    static func uploadLogo(_ req: Request, team: Team) async throws -> LogoResponse {
        let slotID = try req.parameters.require("slotID", as: UUID.self)
        let sponsor = try await TeamSponsorship(db: req.db).view(team)
        guard sponsor.active, sponsor.slots.contains(where: { $0.id == slotID }) else { throw Abort(.notFound) }
        let file = try req.content.decode(LogoInput.self).file
        try UploadValidation.validate(file, allowed: [.jpeg, .png], maximumBytes: 5 * 1024 * 1024)
        let firebase = req.application.firebaseManager
        try await firebase.authenticate().get()
        let ext = file.contentType == .png ? "png" : "jpg"
        let path = "teams/\(try team.requireID())/sponsors/\(slotID)/\(UUID()).\(ext)"
        return .init(url: try await firebase.uploadFile(file: file, to: path).get())
    }

    private static func sponsorOrder(_ req: Request) async throws -> TeamTopUp {
        let team = try await ownedTeam(req)
        let id = try req.parameters.require("orderID")
        guard id.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { throw Abort(.badRequest) }
        let order = try await TeamTopUpStore(database: req.db).get(id)
        guard order.sponsorCheckout != nil, order.teamID == team.id else { throw Abort(.notFound) }
        return order
    }

    static func ownedTeam(_ req: Request) async throws -> Team {
        try await ApplicationAccess.requireTeam(req.parameters.require("teamID", as: UUID.self), req: req)
    }

    static func team(_ req: Request) async throws -> Team {
        guard let team = try await Team.find(req.parameters.require("id", as: UUID.self), on: req.db) else { throw Abort(.notFound) }
        return team
    }

    @Sendable static func publicSponsors(req: Request) async throws -> [TeamSponsorCreative] {
        guard let team = try await Team.find(req.parameters.require("id", as: UUID.self), on: req.db) else { throw Abort(.notFound) }
        return try await TeamSponsorship(db: req.db).publicSlots(team)
    }
}
