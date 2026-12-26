import Fluent
import MongoKitten
import Vapor

enum DisciplineRoutes {
    struct ReviewResponse: Content { let review: DisciplinaryReview? }
    struct Conclusion: Content { let text: String }
    struct DecisionInput: Content {
        let verdict: DisciplinaryVerdict
        let replyBy: Date?
    }
    struct TeamNotice: Content {
        let caseId: UUID
        let matchId: UUID
        let subject: SubjectNotice
    }
    struct TeamCase: Content {
        let id: UUID
        let matchId: UUID
        let homeName: String?
        let awayName: String?
        let homeLogo: String?
        let awayLogo: String?
        let matchDate: Date?
        let gameday: Int?
        let created: Date?
        let subjects: [SubjectNotice]
    }
    struct SubjectNotice: Content {
        let playerId: UUID
        let name: String
        let number: Int
        let image: String?
        let replyBy: Date?
        let closedOnReplyExpiryAt: Date?
        let provisional: DisciplinaryVerdict?
        let provisionalIssuedAt: Date?
        let reply: String?
        let replyReceivedAt: Date?
        let final: DisciplinaryVerdict?
        let finalIssuedAt: Date?
        let remainingMatches: Int?
        var personalDebtMinor: Int? = nil
        var selectedFixtures: [FixtureOption]? = nil

        init(_ subject: DisciplinarySubject, remainingMatches: Int? = nil, image: String? = nil) {
            playerId = subject.playerId
            name = subject.name
            number = subject.number
            self.image = image
            replyBy = subject.replyBy
            closedOnReplyExpiryAt = subject.closedOnReplyExpiryAt
            provisional = subject.provisional?.verdict
            provisionalIssuedAt = subject.provisional?.issuedAt
            reply = subject.reply?.text
            replyReceivedAt = subject.reply?.receivedAt
            final = subject.final?.verdict
            finalIssuedAt = subject.final?.issuedAt
            self.remainingMatches = remainingMatches
        }
    }

    static func admin(on routes: RoutesBuilder) {
        let cases = routes.grouped("strafsenat", ":caseId")
        routes.get("discipline-replies", use: pendingReplies)
        routes.get("players", ":id", "discipline-note", use: playerNote)
        routes.patch("players", ":id", "discipline-note", use: savePlayerNote)
        cases.get("players", ":playerId", "fixtures", use: fixtures)
        cases.patch("players", ":playerId", "correction", use: correct)
        cases.get("review", use: getReview)
        cases.patch("conclusion", use: saveConclusion)
        cases.patch("players", ":playerId", "provisional", use: provisional)
        cases.patch("players", ":playerId", "final", use: finalize)
        cases.get("players", ":playerId", "suspensions", use: history)
        cases.get("recording", use: recording)
    }

    static func app(on routes: RoutesBuilder) {
        let team = routes.grouped("team", ":teamID", "discipline")
        team.get(use: inbox)
        team.get("cases", use: teamCases)
        team.get("suspensions", use: teamSuspensions)
        team.get("suspension-history", use: teamSuspensionHistory)
        team.post(":caseId", "players", ":playerId", "reply", use: reply)
    }

    struct ReplyActivity: Content {
        let caseId: UUID
        let playerId: UUID
        let name: String
        let receivedAt: Date
    }

    @Sendable
    static func pendingReplies(req: Request) async throws -> [ReplyActivity] {
        struct Entry: Decodable {
            let id: UUID
            let review: DisciplinaryReview
            enum CodingKeys: String, CodingKey { case id = "_id"; case review }
        }
        let entries = try await DisciplineService(db: req.db).collection(Strafsenat.schema)
            .find(["offen": true, "review.subjects": ["$elemMatch": [
                "reply.receivedAt": ["$exists": true] as Document, "final": Null()
            ] as Document] as Document], as: Entry.self).allResults().get()
        return entries.flatMap { entry in
            entry.review.subjects.compactMap { subject -> ReplyActivity? in
                guard subject.final == nil, let reply = subject.reply else { return nil }
                return .init(caseId: entry.id, playerId: subject.playerId, name: subject.name, receivedAt: reply.receivedAt)
            }
        }.sorted { $0.receivedAt > $1.receivedAt }
    }

    @Sendable
    static func playerNote(req: Request) async throws -> Conclusion {
        let player = try req.parameters.require("id", as: UUID.self)
        let collection = try DisciplineService(db: req.db).collection("admin_player_notes")
        let record = try await collection.findOne(["_id": player.uuidString]).get()
        return .init(text: record?["text"] as? String ?? "")
    }

    @Sendable
    static func savePlayerNote(req: Request) async throws -> HTTPStatus {
        let player = try req.parameters.require("id", as: UUID.self)
        guard try await Player.find(player, on: req.db) != nil else { throw Abort(.notFound) }
        let author = try req.auth.require(User.self).requireID()
        let input = try req.content.decode(Conclusion.self)
        guard input.text.count <= 6000 else { throw Abort(.badRequest) }
        let collection = try DisciplineService(db: req.db).collection("admin_player_notes")
        try MongoCommentaryStore.check(try await collection.upsert([
            "$set": ["text": input.text, "authorId": author.uuidString, "updatedAt": Date()] as Document
        ], where: ["_id": player.uuidString]).get())
        return .ok
    }

    struct FixtureOption: Content {
        let id: UUID
        let gameday: Int
        let date: Date?
        let home: String?
        let away: String?
        let homeLogo: String?
        let awayLogo: String?
        let available: Bool
    }

    private static func fixtureOptions(caseId: UUID, subject: DisciplinarySubject, db: Database) async throws -> [FixtureOption] {
        guard let item = try await Strafsenat.find(caseId, on: db),
              let incident = try await Match.find(item.$match.id, on: db),
              let league = try await incident.$season.get(on: db)?.$league.id else { return [] }
        let seasons = try await Season.query(on: db).filter(\.$league.$id == league).all().compactMap(\.id)
        let previous = Set((subject.provisional?.verdict.matchIds ?? []) + (subject.final?.verdict.matchIds ?? []))
        let matches = try await Match.query(on: db).filter(\.$season.$id ~~ seasons)
            .group(.or) { query in
                query.filter(\.$homeTeam.$id == subject.teamId)
                query.filter(\.$awayTeam.$id == subject.teamId)
            }
            .group(.or) { query in
                query.filter(\.$status == .pending)
                if !previous.isEmpty { query.filter(\.$id ~~ Array(previous)) }
            }
            .with(\.$homeTeam).with(\.$awayTeam).sort(Match.FieldKeys.date, .ascending).all()
        return matches.compactMap { match in
            guard let id = match.id, id != incident.id, match.status != .cancelled || previous.contains(id) else { return nil }
            let available = (match.status == .pending && (match.details.date ?? .distantFuture) >= Date()) || previous.contains(id)
            guard available else { return nil }
            return .init(id: id, gameday: match.details.gameday, date: match.details.date,
                         home: match.homeTeam.teamName, away: match.awayTeam.teamName,
                         homeLogo: match.homeTeam.logo, awayLogo: match.awayTeam.logo, available: match.status != .cancelled)
        }
    }

    @Sendable
    static func fixtures(req: Request) async throws -> [FixtureOption] {
        let id = try req.parameters.require("caseId", as: UUID.self)
        let player = try req.parameters.require("playerId", as: UUID.self)
        guard let subject = try await DisciplineService(db: req.db).review(id)?.subjects.first(where: { $0.playerId == player })
        else { throw Abort(.notFound) }
        return try await fixtureOptions(caseId: id, subject: subject, db: req.db)
    }

    private static func validateFixtures(_ verdict: DisciplinaryVerdict, id: UUID, subject: DisciplinarySubject, db: Database) async throws {
        guard let ids = verdict.matchIds else {
            if verdict.matchCount != nil,
               ![subject.provisional, subject.final].compactMap({ $0 }).contains(where: {
                   $0.verdict.matchCount != nil && $0.verdict.matchIds == nil
               }) {
                throw Abort(.badRequest, reason: "Bitte die gesperrten Spiele auswählen.")
            }
            return
        }
        let allowed = try await fixtureOptions(caseId: id, subject: subject, db: db).map(\.id)
        guard Set(ids).isSubset(of: allowed) else {
            throw Abort(.badRequest, reason: "Bitte die Spielauswahl aktualisieren.")
        }
    }

    private static func notifyDecision(_ subject: DisciplinarySubject, id: UUID, deadline: Date? = nil, req: Request) async {
        let title = "Neue Mitteilung des Strafsenats"
        let body = deadline.map { "Stellungnahme möglich bis \(EmailController().formatDate($0)) Uhr (Wien)." }
            ?? "Eine Entscheidung wurde aktualisiert. Die Einzelheiten stehen im geschützten Bereich."
        let team = subject.teamId
        await AccountNotice.send(AccountNotice.team(team, req: req), title: title, body: body,
            type: "discipline.case", path: "/management/office/discipline-case?teamId=\(team)&caseId=\(id)",
            fields: ["teamId": team.uuidString, "caseId": id.uuidString], mail: true, req: req)
        if subject.closedOnDepartureAt == nil {
            await AccountNotice.send(AccountNotice.player(subject.playerId, req: req), title: title, body: body,
                type: "player.discipline", path: "/player-account/Strafsenat", mail: true, req: req)
        }
    }

    @Sendable
    static func correct(req: Request) async throws -> HTTPStatus {
        struct Correction: Content {
            let verdict: DisciplinaryVerdict
            let expected: DisciplinaryDecision
        }
        let input = try req.content.decode(Correction.self)
        try input.verdict.validate()
        let id = try req.parameters.require("caseId", as: UUID.self)
        let player = try req.parameters.require("playerId", as: UUID.self)
        let author = try req.auth.require(User.self).requireID()
        let service = DisciplineService(db: req.db)
        guard let subject = try await service.review(id)?.subjects.first(where: { $0.playerId == player }) else {
            throw Abort(.notFound)
        }
        try await validateFixtures(input.verdict, id: id, subject: subject, db: req.db)
        let league = try await competition(for: input.verdict, caseId: id, service: service)
        let changed = try await service.change(id) { review -> DisciplinarySubject? in
            let index = try subjectIndex(player, in: review)
            guard let current = review.subjects[index].final,
                  current.authorId == input.expected.authorId,
                  Int(current.issuedAt.timeIntervalSince1970) == Int(input.expected.issuedAt.timeIntervalSince1970),
                  current.verdict == input.expected.verdict else {
                throw Abort(.conflict, reason: "Die Entscheidung wurde geändert. Bitte neu laden.")
            }
            if current.verdict == input.verdict { return nil }
            review.subjects[index].previousFinals = (review.subjects[index].previousFinals ?? []) + [current]
            let now = Date()
            review.subjects[index].assessFine(input.verdict, at: now)
            review.subjects[index].final = .init(verdict: input.verdict, issuedAt: now, authorId: author, competitionId: league)
            review.suspensionPending = true
            return review.subjects[index]
        }
        try await service.syncSuspensions(id)
        try await service.syncFines(id)
        if let changed { await notifyDecision(changed, id: id, req: req) }
        return .ok
    }

    @Sendable
    static func getReview(req: Request) async throws -> ReviewResponse {
        try await ReviewResponse(review: DisciplineService(db: req.db).review(req.parameters.require("caseId", as: UUID.self)))
    }

    @Sendable
    static func saveConclusion(req: Request) async throws -> HTTPStatus {
        let id = try req.parameters.require("caseId", as: UUID.self)
        let text = try req.content.decode(Conclusion.self).text
        guard text.count <= 12_000 else { throw Abort(.badRequest) }
        try await DisciplineService(db: req.db).change(id) { $0.conclusion = text }
        return .ok
    }

    @Sendable
    static func provisional(req: Request) async throws -> HTTPStatus {
        let input = try req.content.decode(DecisionInput.self)
        try input.verdict.validate()
        let issuedAt = Date()
        let verdict = try input.verdict.effectiveProvisionally(at: issuedAt)
        guard input.verdict.matchCount == nil || input.verdict.matchIds != nil else {
            throw Abort(.badRequest, reason: "Bitte die gesperrten Spiele auswählen.")
        }
        guard let deadline = input.replyBy, deadline > Date() else {
            throw Abort(.badRequest, reason: "Die Frist für die Stellungnahme muss in der Zukunft liegen.")
        }
        let id = try req.parameters.require("caseId", as: UUID.self)
        let player = try req.parameters.require("playerId", as: UUID.self)
        let author = try req.auth.require(User.self).requireID()
        let service = DisciplineService(db: req.db)
        guard let subject = try await service.review(id)?.subjects.first(where: { $0.playerId == player }) else {
            throw Abort(.notFound)
        }
        try await validateFixtures(input.verdict, id: id, subject: subject, db: req.db)
        let competition = try await competition(for: input.verdict, caseId: id, service: service)
        let recipient = try await Team.find(subject.teamId, on: req.db)?.$user.id
        let changed = try await service.change(id) { review -> DisciplinarySubject? in
            let index = try subjectIndex(player, in: review)
            guard review.subjects[index].final == nil, review.subjects[index].provisional == nil else {
                throw Abort(.conflict, reason: "Die vorläufige Entscheidung wurde bereits zugestellt.")
            }
            review.subjects[index].provisional = .init(verdict: verdict, issuedAt: issuedAt, authorId: author, competitionId: competition)
            review.subjects[index].replyBy = deadline
            review.subjects[index].recipientUserId = recipient
            if verdict.kind == .suspension { review.suspensionPending = true }
            return review.subjects[index]
        }
        try await service.syncSuspensions(id)
        if let changed { await notifyDecision(changed, id: id, deadline: deadline, req: req) }
        return .ok
    }

    @Sendable
    static func finalize(req: Request) async throws -> HTTPStatus {
        let input = try req.content.decode(DecisionInput.self)
        try input.verdict.validate()
        let id = try req.parameters.require("caseId", as: UUID.self)
        let player = try req.parameters.require("playerId", as: UUID.self)
        let author = try req.auth.require(User.self).requireID()
        let service = DisciplineService(db: req.db)
        guard let subject = try await service.review(id)?.subjects.first(where: { $0.playerId == player }) else {
            throw Abort(.notFound)
        }
        if let final = subject.final {
            guard final.verdict == input.verdict else {
                throw Abort(.conflict, reason: "Für diesen Spieler wurde bereits eine andere endgültige Entscheidung gespeichert.")
            }
            try await service.syncSuspensions(id)
            try await service.syncFines(id)
            return .ok
        }
        try await validateFixtures(input.verdict, id: id, subject: subject, db: req.db)
        let competition = try await competition(for: input.verdict, caseId: id, service: service)
        let changed = try await service.change(id) { review -> DisciplinarySubject? in
            let index = try subjectIndex(player, in: review)
            let subject = review.subjects[index]
            let now = Date()
            if let current = subject.final {
                guard current.verdict == input.verdict else {
                    throw Abort(.conflict, reason: "Für diesen Spieler wurde bereits eine andere endgültige Entscheidung gespeichert.")
                }
                return nil
            }
            let withdrawingSuspension = subject.provisional?.verdict.kind == .suspension && input.verdict.kind == .dismissed
            guard withdrawingSuspension || subject.replyBy.map({ $0 <= now || subject.reply != nil }) == true else {
                throw Abort(.conflict, reason: "Die Stellungnahme oder der Ablauf der Frist muss abgewartet werden.")
            }
            review.subjects[index].assessFine(input.verdict, at: now)
            review.subjects[index].final = .init(verdict: input.verdict, issuedAt: now, authorId: author, competitionId: competition)
            if input.verdict.kind == .suspension || subject.provisional?.verdict.kind == .suspension {
                review.suspensionPending = true
            }
            return review.subjects[index]
        }
        try await service.syncSuspensions(id)
        try await service.syncFines(id)
        if let changed { await notifyDecision(changed, id: id, req: req) }
        return .ok
    }

    private static func competition(for verdict: DisciplinaryVerdict, caseId: UUID, service: DisciplineService) async throws -> UUID? {
        guard verdict.matchCount != nil else { return nil }
        guard let league = try await service.competitionForMatchSuspension(caseId) else {
            throw Abort(.conflict, reason: "Für diese Spielsperre fehlt die Liga des Spiels.")
        }
        return league
    }

    @Sendable
    static func history(req: Request) async throws -> [SuspensionRecord] {
        let id = try req.parameters.require("caseId", as: UUID.self)
        let player = try req.parameters.require("playerId", as: UUID.self)
        guard try await DisciplineService(db: req.db).review(id)?.subjects.contains(where: { $0.playerId == player }) == true else {
            throw Abort(.notFound)
        }
        return try await DisciplinarySuspensions(db: req.db).history(for: player)
    }

    @Sendable
    static func recording(req: Request) async throws -> Response {
        let id = try req.parameters.require("caseId", as: UUID.self)
        let service = DisciplineService(db: req.db)
        guard let review = try await service.review(id), let recordingId = review.recordingId,
              let audio = try await service.collection(RefereeReport.recordings)
                .findOne(["_id": recordingId.uuidString], as: RefereeReport.Recording.self).get(),
              let type = RefereeReport.audioTypes[audio.format],
              let data = Data(base64Encoded: audio.bytes) else { throw Abort(.notFound) }
        return Response(status: .ok, headers: ["Content-Type": type, "Cache-Control": "private, no-store",
                                               "X-Content-Type-Options": "nosniff"], body: .init(data: data))
    }

    @Sendable
    static func inbox(req: Request) async throws -> [TeamNotice] {
        try await teamCases(req: req).flatMap { item in
            item.subjects.map { TeamNotice(caseId: item.id, matchId: item.matchId, subject: $0) }
        }
    }

    struct PlayerSuspensionSummary: Content {
        let playerId: UUID
        let remainingMatches: Int?
        let endsAt: Date?
        let blockedNextMatch: Bool
        let fixtureSpecific: Bool
    }

    @Sendable
    static func teamSuspensions(req: Request) async throws -> [PlayerSuspensionSummary] {
        let team = try req.parameters.require("teamID", as: UUID.self)
        _ = try await ApplicationAccess.requireTeam(team, req: req)
        let players = try await Player.query(on: req.db).filter(\.$team.$id == team).all()
        let now = Date()
        let active = try await DisciplinarySuspensions(db: req.db).active(for: players.compactMap(\.id), at: now)
        let byPlayer = Dictionary(grouping: active, by: \.playerId)
        let next = active.contains { $0.matchIds != nil }
            ? try await DisciplinarySuspensions(db: req.db).nextFixture(for: team, at: now)?.id : nil
        return players.compactMap { player in
            guard let id = player.id else { return nil }
            let records = byPlayer[id] ?? []
            let remaining = records.compactMap(\.remainingMatches).max()
            let legacyEnd = player.blockdate.flatMap { $0 > Date.viennaNow ? $0 : nil }
            let end = (records.compactMap(\.endsAt) + [legacyEnd].compactMap { $0 }).max()
            guard remaining != nil || end != nil else { return nil }
            let fixtureSpecific = records.contains { $0.matchIds != nil }
            let blockedNext = end != nil || records.contains { record in
                guard let selected = record.matchIds else { return record.matchCount != nil }
                return next.map(selected.contains) ?? false
            }
            return .init(playerId: id, remainingMatches: remaining, endsAt: end,
                         blockedNextMatch: blockedNext, fixtureSpecific: fixtureSpecific)
        }
    }

    @Sendable
    static func teamCases(req: Request) async throws -> [TeamCase] {
        let team = try req.parameters.require("teamID", as: UUID.self)
        _ = try await ApplicationAccess.requireTeam(team, req: req)
        struct Entry: Decodable {
            let id: UUID
            let matchID: UUID
            let created: Date?
            let review: DisciplinaryReview
            enum CodingKeys: String, CodingKey { case id = "_id"; case matchID, created, review }
        }
        let roster = Set(try await Player.query(on: req.db).filter(\.$team.$id == team).all(\.$id).compactMap { $0 })
        let inherited: Document = ["playerId": ["$in": roster.map(\.uuidString)] as Document,
                                   "closedOnDepartureAt": ["$ne": Null()] as Document]
        let scope: Document = ["$or": [["teamId": team.uuidString] as Document, inherited],
                               "provisional": ["$ne": Null()] as Document]
        let entries = try await DisciplineService(db: req.db).collection(Strafsenat.schema)
            .find(["review.subjects": ["$elemMatch": scope] as Document], as: Entry.self)
            .sort(["created": -1]).allResults().get()
        // A matching case can contain unrelated subjects. Scope each notice independently.
        func visible(_ subject: DisciplinarySubject) -> Bool {
            subject.provisional != nil && (subject.teamId == team ||
                (subject.closedOnDepartureAt != nil && roster.contains(subject.playerId)))
        }
        let fixtureIDs = Set(entries.flatMap { entry in
            entry.review.subjects.filter(visible)
                .flatMap { ($0.final ?? $0.provisional)?.verdict.matchIds ?? [] }
        })
        let selected = fixtureIDs.isEmpty ? [] : try await Match.query(on: req.db)
            .filter(\.$id ~~ Array(fixtureIDs)).with(\.$homeTeam).with(\.$awayTeam)
            .sort(Match.FieldKeys.date, .ascending).all()
        let fixtureByID = Dictionary(uniqueKeysWithValues: selected.compactMap { match -> (UUID, FixtureOption)? in
            guard let id = match.id else { return nil }
            return (id, .init(id: id, gameday: match.details.gameday, date: match.details.date,
                              home: match.homeTeam.teamName, away: match.awayTeam.teamName,
                              homeLogo: match.homeTeam.logo, awayLogo: match.awayTeam.logo,
                              available: ![.done, .submitted, .cancelled].contains(match.status)))
        })
        let playerIDs = Set(entries.flatMap { entry in
            entry.review.subjects.filter(visible).map(\.playerId)
        })
        let players = playerIDs.isEmpty ? [] : try await Player.query(on: req.db).filter(\.$id ~~ Array(playerIDs)).all()
        let photos = Dictionary(uniqueKeysWithValues: players.compactMap { player -> (UUID, String)? in
            guard let id = player.id, let image = player.image else { return nil }
            return (id, image)
        })
        let currentRoster = Set(players.filter { $0.$team.id == team }.compactMap(\.id))
        var cases: [TeamCase] = []
        let store = DisciplinarySuspensions(db: req.db)
        for entry in entries {
            let match = try await Match.find(entry.matchID, on: req.db)
            var notices: [SubjectNotice] = []
            for subject in entry.review.subjects where visible(subject) {
                // Existing decisions remain part of team history; open cases follow current membership.
                guard subject.final != nil || currentRoster.contains(subject.playerId) else { continue }
                let remaining: Int?
                if let count = (subject.final ?? subject.provisional)?.verdict.matchCount {
                    remaining = try await store.remaining(caseId: entry.id, playerId: subject.playerId)
                        ?? count
                } else {
                    remaining = nil
                }
                let roster = subject.side == .home ? match?.homeBlanket : match?.awayBlanket
                let matchPhoto = roster?.players.first { $0.id == subject.playerId }?.image
                var notice = SubjectNotice(subject, remainingMatches: remaining,
                                           image: photos[subject.playerId] ?? matchPhoto)
                if currentRoster.contains(subject.playerId), subject.closedOnDepartureAt != nil, subject.personalFine == true {
                    let balance = try await PlayerDebtWallet(db: req.db).state(for: subject.playerId).balance
                    notice.personalDebtMinor = max(0, -balance)
                }
                notice.selectedFixtures = (subject.final ?? subject.provisional)?.verdict.matchIds?
                    .compactMap { fixtureByID[$0] }
                notices.append(notice)
            }
            if !notices.isEmpty {
                cases.append(.init(id: entry.id, matchId: entry.matchID,
                                   homeName: match?.homeBlanket?.name, awayName: match?.awayBlanket?.name,
                                   homeLogo: match?.homeBlanket?.logo, awayLogo: match?.awayBlanket?.logo,
                                   matchDate: match?.details.date, gameday: match?.details.gameday,
                                   created: entry.created, subjects: notices))
            }
        }
        return cases
    }

    @Sendable
    static func reply(req: Request) async throws -> HTTPStatus {
        let team = try req.parameters.require("teamID", as: UUID.self)
        _ = try await ApplicationAccess.requireTeam(team, req: req)
        let player = try req.parameters.require("playerId", as: UUID.self)
        let id = try req.parameters.require("caseId", as: UUID.self)
        guard try await Player.find(player, on: req.db)?.$team.id == team else { throw Abort(.notFound) }
        let author = try req.auth.require(User.self).requireID()
        let text = try req.content.decode(Conclusion.self).text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 6000 else {
            throw Abort(.badRequest, reason: "Bitte eine Stellungnahme eingeben (max. 6.000 Zeichen).")
        }
        try await DisciplineService(db: req.db).change(id) { review in
            let index = try subjectIndex(player, in: review)
            let subject = review.subjects[index]
            guard subject.teamId == team, subject.provisional != nil else { throw Abort(.notFound) }
            let now = Date()
            guard subject.final == nil, subject.reply == nil, let deadline = subject.replyBy, deadline > now else {
                throw Abort(.conflict, reason: "Die Stellungnahme wurde bereits abgegeben oder die Frist ist abgelaufen.")
            }
            review.subjects[index].reply = .init(text: text, receivedAt: now, authorId: author)
        }
        return .ok
    }

    private static func subjectIndex(_ player: UUID, in review: DisciplinaryReview) throws -> Int {
        guard let index = review.subjects.firstIndex(where: { $0.playerId == player }) else { throw Abort(.notFound) }
        return index
    }
}
