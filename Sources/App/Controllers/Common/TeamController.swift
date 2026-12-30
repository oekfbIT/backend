import Vapor
import Fluent

final class TeamController: RouteCollection {
    let repository: StandardControllerRepository<Team>

    init(path: String) {
        self.repository = StandardControllerRepository<Team>(path: path)
    }

    func setupRoutes(on app: RoutesBuilder) throws {
        let route = app.grouped(PathComponent(stringLiteral: repository.path))
        let adminWrites = route.grouped(Token.authenticator(), User.guardMiddleware(), AdminOnlyMiddleware())
        
        adminWrites.post(use: repository.create)
        adminWrites.post("batch", use: repository.createBatch)

        route.get(use: indexWithLeague)
        route.get(":id", use: getWithLeague)
        route.get(":id",  "matches" , use: getWithMatches)
        route.delete(":id", use: getWithMatches)

        adminWrites.patch(":id", use: updateID)
        adminWrites.patch("batch", use: repository.updateBatch)
        
        route.get(":id", "players", use: getTeamWithPlayers)
        route.grouped(Token.authenticator(), User.guardMiddleware())
            .get(":id", "rechungen", use: getTeamWithRechnungen)
        
        route.get("withPlayers", use: getAllTeamsWithPlayers)

        route.get("search", ":value", use: searchByTeamName)
        
        route.grouped(Token.authenticator(), User.guardMiddleware(), AdminOnlyMiddleware())
            .get(":id", "topup", ":amount", use: topUpBalance)
        route.post(":id", "league", ":leagueID", use: assignNewLeague) 
        
        route.get("updateUser", ":teamID", ":newEmailAdress", use: updateUserEmail)
        route.get("overdraft",":id", use: setOverdraftLimit)


    }

    func boot(routes: RoutesBuilder) throws {
        try setupRoutes(on: routes)
    }
    
    // Return current relationship data even for historical rows with stale leagueCode.
    func indexWithLeague(req: Request) throws -> EventLoopFuture<Page<Team>> {
        Team.query(on: req.db).with(\.$league).paginate(for: req).map { page in
            page.items.forEach { $0.leagueCode = $0.league?.name }
            return page
        }
    }

    func getWithLeague(req: Request) throws -> EventLoopFuture<Team> {
        guard let id = req.parameters.get("id", as: UUID.self) else { throw Abort(.badRequest) }
        return Team.query(on: req.db).filter(\.$id == id).with(\.$league).first()
            .unwrap(or: Abort(.notFound)).map { team in
                team.leagueCode = team.league?.name
                return team
            }
    }

    func updateID(req: Request) throws -> EventLoopFuture<Team> {
        guard let id = req.parameters.get("id", as: Team.IDValue.self) else {
            throw Abort(.badRequest)
        }

        let updatedItem = try req.content.decode(Team.self)
        return Team.find(id, on: req.db)
            .unwrap(or: Abort(.notFound))
            .flatMap { item in
                // Account changes use the dedicated admin endpoint. A stale detail
                // form must not restore a deleted owner or a legacy plaintext password.
                updatedItem.$user.id = item.$user.id
                updatedItem.usrpass = item.usrpass
                let merged = item.merge(from: updatedItem)
                return item.update(on: req.db).flatMap {
                    // After successfully updating the team, update the related matches
                    return Match.query(on: req.db)
                        .group(.or) { group in
                            group.filter(\.$homeTeam.$id == id)
                            group.filter(\.$awayTeam.$id == id)
                        }
                        .all()
                        .flatMapEach(on: req.eventLoop) { match in
                            if match.$homeTeam.id == id {
                                // Update homeBlanket for home team
                                var updatedBlanket = match.homeBlanket ?? Blankett(name: merged.teamName, dress: merged.trikot.home, logo: merged.logo, players: [], coach: merged.coach)
                                updatedBlanket.name = merged.teamName
                                updatedBlanket.dress = merged.trikot.home
                                updatedBlanket.logo = merged.logo
                                updatedBlanket.coach = merged.coach
                                match.homeBlanket = updatedBlanket
                            } else if match.$awayTeam.id == id {
                                // Update awayBlanket for away team
                                var updatedBlanket = match.awayBlanket ?? Blankett(name: merged.teamName, dress: merged.trikot.away, logo: merged.logo, players: [], coach: merged.coach)
                                updatedBlanket.name = merged.teamName
                                updatedBlanket.dress = merged.trikot.away
                                updatedBlanket.logo = merged.logo
                                updatedBlanket.coach = merged.coach
                                match.awayBlanket = updatedBlanket
                            }
                            return match.update(on: req.db)
                        }
                        .transform(to: merged)
                }
            }
    }

    
    // Function to get a team with all its players
    func getTeamWithPlayers(req: Request) throws -> EventLoopFuture<Team.Public> {
        guard let teamID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest)
        }
        
        return Team.query(on: req.db)
            .filter(\.$id == teamID)
            .with(\.$players)
            .first()
            .unwrap(or: Abort(.notFound))
            .map { team in
                var publicTeam = team.asPublic()
                publicTeam.players = team.players.filter { !$0.isFrozen }.map { $0.asPublic() }
                return publicTeam
            }
    }

    func getWithMatches(req: Request) throws -> EventLoopFuture<[Match]> {
        guard let teamID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest)
        }

        return Match.query(on: req.db)
            // join the optional parent Season (inner join => drops matches without a season)
            .join(parent: \Match.$season)
            .filter(Season.self, \.$primary == true)
            .group(.or) { group in
                group.filter(\.$homeTeam.$id == teamID)
                group.filter(\.$awayTeam.$id == teamID)
            }
            .all()
            .flatMap { LineupProfiles.refresh($0, on: req.db) }
    }

    // Function to get a team with all its players
    func getTeamWithRechnungen(req: Request) throws -> EventLoopFuture<Team> {
        guard let teamID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest)
        }
        
        return Team.query(on: req.db)
            .filter(\.$id == teamID)
            .with(\.$rechnungen)
            .first()
            .unwrap(or: Abort(.notFound))
            .flatMapThrowing { team in
                try TeamPaymentController.authorize(team: team, user: req.auth.require(User.self))
                return team
            }
    }
    
    // Function to get all teams with their players
    func getAllTeamsWithPlayers(req: Request) throws -> EventLoopFuture<[Team.Public]> {
        return Team.query(on: req.db)
            .with(\.$players)
            .all()
            .map { teams in
                teams.map { team in
                    var publicTeam = team.asPublic()
                    publicTeam.players = team.players.filter { !$0.isFrozen }.map { $0.asPublic() }
                    return publicTeam
                }
            }
    }

    // Function to search for a team by name
    func searchByTeamName(req: Request) throws -> EventLoopFuture<[Team]> {
        guard let teamName = req.parameters.get("value") else {
            throw Abort(.badRequest)
        }
        
        return Team.query(on: req.db)
            .group(.or) { group in
                group.filter(\.$teamName ~~ teamName)
                group.filter(\.$sid ~~ teamName)
            }
            .all()
    }
    
    // Function to top up the balance
    func topUpBalance(req: Request) throws -> EventLoopFuture<HTTPStatus> {
        guard let teamID = req.parameters.get("id", as: UUID.self),
              let amount = req.parameters.get("amount", as: Double.self) else {
            throw Abort(.badRequest)
        }
        
        return Team.find(teamID, on: req.db)
            .unwrap(or: Abort(.notFound))
            .flatMap { team in
                // Get the current year and generate a random 5-digit number
                let currentYear = Calendar.current.component(.year, from: Date.viennaNow)
                let randomNumber = String.randomNum(length: 5)
                let number = "\(currentYear)-\(randomNumber)"
                
                // Format the current date to "dd.MM.yyyy"
                let dateFormatter = DateFormatter()
                dateFormatter.dateFormat = "dd.MM.yyyy"
                let currentDate = dateFormatter.string(from: Date.viennaNow)
                
                // Set the kennzeichen
                let kennzeichen = "\(currentDate) Guthaben Einzahlung"
                
                let rechnung = Rechnung(team: teamID,
                                        teamName: team.teamName,
                                        number: number,
                                        summ: amount,
                                        topay: nil,
                                        previousBalance: team.balance,
                                        kennzeichen: kennzeichen)
                                        
                team.balance = (team.balance ?? 0) + rechnung.summ
                
                return team.save(on: req.db).flatMap {
                    // Save the new Rechnung to the database
                    return rechnung.create(on: req.db).transform(to: HTTPStatus.ok)
                }
            }
    }

    // Function to assign a new league
    func assignNewLeague(req: Request) throws -> EventLoopFuture<HTTPStatus> {
        guard let teamID = req.parameters.get("id", as: UUID.self),
              let leagueID = req.parameters.get("leagueID", as: UUID.self) else {
            throw Abort(.badRequest)
        }
        
        return League.find(leagueID, on: req.db)
            .unwrap(or: Abort(.notFound))
            .flatMap { league in
                return Team.find(teamID, on: req.db)
                    .unwrap(or: Abort(.notFound))
                    .flatMap { team in
                        team.$league.id = leagueID
                        return team.save(on: req.db).transform(to: .ok)
                    }
            }
    }
    
    func updateUserEmail(req: Request) throws -> EventLoopFuture<HTTPStatus> {
        guard let teamID = req.parameters.get("teamID", as: UUID.self),
              let newEmail = req.parameters.get("newEmailAdress") else {
            throw Abort(.badRequest)
        }

        return Team.find(teamID, on: req.db)
            .unwrap(or: Abort(.notFound))
            .flatMapThrowing { team in
                guard let userId = team.$user.id else {
                    throw Abort(.badRequest, reason: "No associated user found for this team.")
                }
                
                team.usremail = newEmail
                
                
                return (team, userId)
            }
            .flatMap { (team, userId) in
                
                return User.find(userId, on: req.db)
                    .unwrap(or: Abort(.notFound))
                    .flatMap { user in
                        let previous = user.email
                        user.email = newEmail
                        return user.save(on: req.db)
                            .and(team.save(on: req.db))
                            .flatMap { _ in
                                req.eventLoop.makeFutureWithTask {
                                    await AccountNotice.credentials(previous: previous, current: newEmail, req: req)
                                    return HTTPStatus.ok
                                }
                            }
                    }
            }
    }
    
    func setOverdraftLimit(req: Request) throws -> EventLoopFuture<HTTPStatus> {
        guard let teamID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest)
        }
        
        return FeeService.load(req).flatMap { fees in
            return Team.find(teamID, on: req.db)
                .unwrap(or: Abort(.notFound))
                .flatMap { team in
                    // First, ensure the balance exists.
                    guard let balance = team.balance else {
                        return req.eventLoop.future(error: Abort(.badRequest, reason: "Team balance not available"))
                    }

                    // Check if the overdraft flag is already set.
                    guard team.overdraft == false else {
                        return req.eventLoop.future(error: Abort(.badRequest, reason: "Overdraft already set"))
                    }

                    // Ensure the balance is below 0.
                    guard balance < 0 else {
                        return req.eventLoop.future(error: Abort(.badRequest, reason: "Balance is non-negative; overdraft cannot be applied"))
                    }

                    // Set overdraft flag
                    team.overdraft = true

                    // Calculate the next upcoming Tuesday at 12:00 Vienna/Austria Time
                    let calendar = Calendar(identifier: .gregorian)
                    let now = Date.viennaNow
                    var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
                    let weekday = calendar.component(.weekday, from: now)

                    let daysUntilTuesday = (3 - weekday + 7) % 7
                    let nextTuesday = calendar.date(byAdding: .day, value: daysUntilTuesday == 0 ? 7 : daysUntilTuesday, to: now)!

                    var tuesdayComponents = calendar.dateComponents([.year, .month, .day], from: nextTuesday)
                    tuesdayComponents.hour = 12
                    tuesdayComponents.minute = 0
                    tuesdayComponents.second = 0

                    let viennaTimeZone = TimeZone(identifier: "Europe/Vienna")!
                    let overdraftDate = calendar.date(from: tuesdayComponents)!
                    let viennaOverdraftDate = overdraftDate.addingTimeInterval(TimeInterval(viennaTimeZone.secondsFromGMT(for: overdraftDate)))

                    team.overdraftDate = viennaOverdraftDate

                    let year = calendar.component(.year, from: Date.viennaNow)
                    let randomFiveDigitNumber = String(format: "%05d", Int.random(in: 0..<100000))
                    let invoiceNumber = "\(year)\(randomFiveDigitNumber)"
                    let rechnungAmount = fees.fee(.overdraft).euros

                    let rechnung = Rechnung(
                        team: team.id,
                        teamName: team.teamName,
                        number: invoiceNumber,
                        summ: rechnungAmount,
                        topay: nil,
                        previousBalance: team.balance,
                        kennzeichen: "Overdraft"
                    )

                    rechnung.appliedFee = fees.fee(.overdraft)
                    return rechnung.save(on: req.db).flatMap {
                        team.balance = balance - rechnungAmount
                        return team.save(on: req.db).map {
                            HTTPStatus.ok
                        }
                    }
                }
        }
    }

}
