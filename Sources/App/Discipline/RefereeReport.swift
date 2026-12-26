import Crypto
import Fluent
import MongoKitten
import Vapor

enum RefereeReport {
    static let recordings = "disciplinary_recordings"
    static let submissions = "disciplinary_report_submissions"

    static let cancellationSubmissions = "fixture_cancellation_reports"

    static func clearForReset(_ match: Match, on db: Database) async throws {
        let id = try match.requireID()
        let service = DisciplineService(db: db)
        let cases = Strafsenat.query(on: db).filter(\.$match.$id == id)
        let ids = try await cases.all().map { try $0.requireID().uuidString }
        if !ids.isEmpty {
            _ = try await service.collection(SuspensionRecord.collection)
                .deleteAll(where: ["caseId": ["$in": ids] as Document]).get()
            try await Strafsenat.query(on: db).filter(\.$match.$id == id).delete()
        }
        for collection in [submissions, cancellationSubmissions] {
            _ = try await service.collection(collection).deleteAll(where: ["_id": id.uuidString]).get()
        }
        _ = try await service.collection(recordings).deleteAll(where: ["matchId": id.uuidString]).get()
        // Keep the referee payment receipt so replaying the game cannot bill it twice.
        match.clearSubmittedReport()
    }

    struct IncidentInput: Content {
        let playerIds: String
        let text: String?
        let audio: File?
        let recordingId: UUID?
        let incidentType: IncidentType?
        let minute: Int?
    }

    struct Evidence: Codable {
        let text: String
        let review: DisciplinaryReview
    }

    struct Recording: Codable {
        let format: String
        let bytes: String
    }

    static let audioTypes = ["webm": "audio/webm", "ogg": "audio/ogg", "mp4": "audio/mp4", "m4a": "audio/mp4"]

    static func authorize(_ match: Match, req: Request) async throws -> Referee {
        let user = try req.auth.require(User.self)
        guard let referee = try await match.$referee.get(on: req.db),
              user.hasPermission(.disciplineManage) || user.hasPermission(.competitionsManage) ||
              (user.type == .referee && referee.$user.id == user.id) else {
            throw Abort(.forbidden, reason: "Nur der zugeteilte Schiedsrichter kann das Spiel abschließen.")
        }
        return referee
    }

    struct RecordingInput: Content { let audio: File }
    struct Transcript: Content {
        let recordingId: UUID
        let text: String
    }

    @Sendable
    static func transcribe(req: Request) async throws -> Transcript {
        let id = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(id, on: req.db) else { throw Abort(.notFound) }
        _ = try await authorize(match, req: req)
        guard [.pending, .completed, .abbgebrochen].contains(match.status), !match.hasSubmittedReport,
              match.reportSubmission == nil else {
            throw Abort(.conflict, reason: "Das Spiel ist nicht zur Abgabe bereit.")
        }
        return try await saveRecording(req.content.decode(RecordingInput.self).audio, matchId: id, req: req)
    }

    @Sendable
    static func incident(req: Request) async throws -> HTTPStatus {
        try await submitIncident(req: req, cancelling: false)
    }

    @Sendable
    static func cancel(req: Request) async throws -> HTTPStatus {
        try await submitIncident(req: req, cancelling: true)
    }

    private static func submitIncident(req: Request, cancelling: Bool) async throws -> HTTPStatus {
        let submissions = cancelling ? cancellationSubmissions : Self.submissions
        let id = try req.parameters.require("matchID", as: UUID.self)
        guard let match = try await Match.find(id, on: req.db) else { throw Abort(.notFound) }
        let referee = try await authorize(match, req: req)
        let service = DisciplineService(db: req.db)
        let stored = try await service.collection(submissions).findOne(["_id": id.uuidString], as: Evidence.self).get()
        if stored == nil {
            guard (cancelling ? match.status == .pending : [.completed, .abbgebrochen].contains(match.status)) else { throw Abort(.conflict, reason: "Das Spiel ist nicht zur Abgabe bereit.") }
            let input = try req.content.decode(IncidentInput.self)
            let ids = Set(try JSONDecoder().decode([UUID].self, from: Data(input.playerIds.utf8)))
            let rosters = try await reportRosters(for: match, on: req.db)
            let home = subjects(rosters.home, team: match.$homeTeam.id, side: .home)
            let away = subjects(rosters.away, team: match.$awayTeam.id, side: .away)
            let selected = (home + away).filter { ids.contains($0.playerId) }
            guard cancelling || !ids.isEmpty, selected.count == ids.count else {
                throw Abort(.badRequest, reason: "Bitte beteiligte Spieler aus dem Spielkader auswählen.")
            }
            if let minute = input.minute, !(0...150).contains(minute) {
                throw Abort(.badRequest, reason: "Bitte eine gültige Spielminute eingeben.")
            }
            let note = (input.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard note.count <= 12_000, !note.isEmpty || input.audio != nil else {
                throw Abort(.badRequest, reason: "Bitte einen Text oder eine Aufnahme hinzufügen (max. 12.000 Zeichen).")
            }
            var text = note
            var recordingId = input.recordingId
            if let uploadedId = recordingId {
                guard input.audio == nil,
                      try await service.collection(recordings).findOne([
                        "_id": uploadedId.uuidString, "matchId": id.uuidString,
                        "transcript": ["$type": "string"] as Document
                      ]).get() != nil else {
                    throw Abort(.badRequest, reason: "Die Aufnahme gehört nicht zu diesem Spielbericht.")
                }
            } else if let audio = input.audio {
                let transcript = try await saveRecording(audio, matchId: id, req: req)
                recordingId = transcript.recordingId
                text = [note, transcript.text].filter { !$0.isEmpty }.joined(separator: "\n\n")
            }
            let review = DisciplinaryReview(recordingId: recordingId, incidentType: input.incidentType,
                                             minute: input.minute, subjects: selected)
            let evidence = Evidence(text: text, review: review)
            try await service.insertOnce(submissions, id: id, fields: BSONEncoder().encode(evidence))
        }
        guard let evidence = try await service.collection(submissions).findOne(["_id": id.uuidString], as: Evidence.self).get() else {
            throw Abort(.internalServerError)
        }
        if cancelling {
            // Reserve the pending fixture before opening the case. Retries reuse its evidence and case ID.
            let key = id.uuidString
            let claimed = try await service.set(Match.schema, where: [
                "_id": key, "status": GameStatus.pending.rawValue, "reportSubmission": Null()
            ], changes: ["$set": ["reportSubmission": "cancellation", "bericht": evidence.text] as Document])
            if !claimed {
                guard match.reportSubmission == "cancellation" else { throw Abort(.conflict) }
                if match.status == .cancelled { return .ok }
                guard match.status == .pending else { throw Abort(.conflict) }
            }
            try await service.insertOnce(Strafsenat.schema, id: id, fields: [
                "matchID": key, "refID": try referee.requireID().uuidString, "text": evidence.text,
                "offen": true, "created": Date(), "review": try BSONEncoder().encode(evidence.review)
            ])
            let previous = FixtureNotice(match)
            match.status = .cancelled
            match.reportSubmittedAt = Date()
            try await match.save(on: req.db)
            try await StatsCacheManager.invalidateStats(for: match, on: req.db).get()
            await previous.saved(match, req: req)
            return .ok
        }
        return try await complete(match: match, referee: referee, text: evidence.text, review: evidence.review, req: req)
    }

    static func complete(match: Match, referee: Referee, text: String?, review: DisciplinaryReview?, req: Request) async throws -> HTTPStatus {
        let id = try match.requireID()
        let refereeId = try referee.requireID()
        let service = DisciplineService(db: req.db)
        let mode = review != nil ? "incident" : "standard"
        let matches = try service.collection(Match.schema)
        let home = try await match.$homeTeam.get(on: req.db)
        guard let league = try await home.$league.get(on: req.db),
              let rate = league.hourly else { throw Abort(.conflict, reason: "Für die Liga fehlt der Schiedsrichtertarif.") }

        // Fix the outcome before any other writes. A concurrent request can only resume that outcome.
        let claimed = try await service.set(Match.schema, where: [
            "_id": id.uuidString, "reportSubmission": Null(),
            "status": ["$in": [GameStatus.completed.rawValue, GameStatus.abbgebrochen.rawValue]] as Document
        ], changes: ["$set": ["reportSubmission": mode, "refereeRate": rate, "bericht": text as Primitive? ?? Null()] as Document])
        guard let stored = try await matches.findOne(["_id": id.uuidString]).get(),
              claimed || stored["reportSubmission"] as? String == mode else {
            throw Abort(.conflict, reason: "Der Spielbericht wurde bereits abgeschlossen oder das Spiel ist noch nicht beendet.")
        }
        if stored["reportSubmittedAt"] is Date { return .ok }
        let reportText = stored["bericht"] as? String
        if let review {
            try await service.insertOnce(Strafsenat.schema, id: id, fields: [
                "matchID": id.uuidString, "refID": refereeId.uuidString, "text": reportText as Primitive? ?? Null(),
                "offen": true, "created": Date(), "review": try BSONEncoder().encode(review)
            ])
        }

        if stored["paid"] as? Bool != true {
            try await debit(refereeId: refereeId, matchId: id, rate: stored["refereeRate"] as? Double ?? rate, service: service)
        }
        var fields: Document = ["paid": true, "reportSubmittedAt": Date()]
        if stored["status"] as? String != GameStatus.abbgebrochen.rawValue { fields["status"] = GameStatus.submitted.rawValue }
        _ = try await service.set(Match.schema, where: ["_id": id.uuidString, "reportSubmission": mode, "reportSubmittedAt": Null()],
                                  changes: ["$set": fields])
        do { try await DisciplinarySuspensions(db: req.db).synchronizeMatchPenalties(for: match) }
        catch { req.logger.warning("Failed to refresh match-based suspensions after submitting the report.") }
        do { try await StatsCacheManager.invalidateStats(for: match, on: req.db).get() }
        catch { req.logger.warning("Failed to invalidate match statistics after submitting the report.") }
        return .ok
    }

    private static func debit(refereeId: UUID, matchId: UUID, rate: Double, service: DisciplineService) async throws {
        let refId = refereeId.uuidString
        let receipt = "reportPaymentReceipts.\(matchId.uuidString)"
        let referees = try service.collection(Referee.schema)
        // The receipt and debit share one compare-and-set, even with a missing balance.
        for _ in 0..<12 {
            guard let stored = try await referees.findOne(["_id": refId]).get() else { throw Abort(.notFound) }
            if let receipts = stored["reportPaymentReceipts"] as? Document, receipts[matchId.uuidString] as? Bool == true { return }
            let balance = try TeamBookingStore.balance(stored)
            if try await service.set(Referee.schema, where: ["_id": refId, receipt: Null(), "balance": stored["balance"] ?? Null()],
                                     changes: ["$set": ["balance": balance - rate, receipt: true] as Document]) { return }
        }
        throw Abort(.conflict, reason: "Das Schiedsrichterkonto wurde gleichzeitig geändert. Bitte erneut versuchen.")
    }

    static func reportRosters(for match: Match, on db: Database) async throws -> (home: [PlayerOverview], away: [PlayerOverview]) {
        func unique(_ roster: [PlayerOverview]) -> [PlayerOverview] {
            var seen = Set<UUID>()
            return roster.filter { seen.insert($0.id).inserted }
        }

        let home = unique(match.homeBlanket?.players ?? [])
        let away = unique(match.awayBlanket?.players ?? [])
        let duplicates = Set(home.map(\.id)).intersection(away.map(\.id))
        guard !duplicates.isEmpty else { return (home, away) }

        let events = try await MatchEvent.query(on: db)
            .filter(\.$match.$id == match.requireID())
            .filter(\.$player.$id ~~ Array(duplicates)).all()
        let sides = Dictionary(grouping: events, by: { $0.$player.id }).mapValues { Set($0.compactMap(\.assign)) }
        let players = try await Player.query(on: db).filter(\.$id ~~ Array(duplicates)).all()
        let teams = Dictionary(uniqueKeysWithValues: players.compactMap { player in
            player.id.flatMap { id in player.$team.id.map { (id, $0) } }
        })

        func side(_ id: UUID) -> MatchAssignment? {
            if let seen = sides[id], seen.count == 1 { return seen.first }
            if teams[id] == match.$homeTeam.id { return .home }
            if teams[id] == match.$awayTeam.id { return .away }
            return nil
        }

        return (home.filter { !duplicates.contains($0.id) || side($0.id) == .home },
                away.filter { !duplicates.contains($0.id) || side($0.id) == .away })
    }

    private static func subjects(_ roster: [PlayerOverview], team: UUID, side: MatchAssignment) -> [DisciplinarySubject] {
        roster.map { .init(playerId: $0.id, teamId: team, name: $0.name, number: $0.number, side: side) }
    }

    private static func saveRecording(_ file: File, matchId: UUID, req: Request) async throws -> Transcript {
        guard let format = file.extension?.lowercased(), audioTypes[format] != nil,
              file.data.readableBytes > 0, file.data.readableBytes <= 6_000_000 else {
            throw Abort(.badRequest, reason: "Die Aufnahme muss WebM, Ogg oder MP4 sein und darf maximal 6 MB groß sein.")
        }
        guard let key = Environment.get("OPENAI_API_KEY"), !key.isEmpty else {
            throw Abort(.serviceUnavailable, reason: "Die Transkription ist derzeit nicht verfügbar.")
        }
        let service = DisciplineService(db: req.db)
        let audio = Data(file.data.readableBytesView)
        let id = TeamBookingStore.identifier(matchId, namespace: SHA256.hash(data: audio).description)
        try await service.insertOnce(recordings, id: id, fields: [
            "format": format, "bytes": audio.base64EncodedString()
        ])
        _ = try await service.set(recordings, where: ["_id": id.uuidString, "matchId": Null()],
                                  changes: ["$set": ["matchId": matchId.uuidString] as Document])
        // Transcribe precisely the original that was stored, including on a retry.
        guard let saved = try await service.collection(recordings).findOne(["_id": id.uuidString]).get(),
              let savedFormat = saved["format"] as? String,
              let savedBytes = saved["bytes"] as? String, let data = Data(base64Encoded: savedBytes) else {
            throw Abort(.internalServerError)
        }
        if let transcript = saved["transcript"] as? String { return .init(recordingId: id, text: transcript) }
        struct Upload: Content { let model: String; let file: File }
        struct Transcription: Decodable { let text: String }
        let upload = Upload(model: "gpt-4o-mini-transcribe",
                            file: File(data: ByteBuffer(bytes: data), filename: "spielbericht.\(savedFormat)"))
        let response = try await req.client.post(URI(string: "https://api.openai.com/v1/audio/transcriptions"), headers: [
            "Authorization": "Bearer \(key)"
        ]) { try $0.content.encode(upload, as: .formData) }.get()
        guard response.status == .ok else {
            req.logger.warning("Disciplinary report transcription returned HTTP \(response.status.code).")
            throw Abort(.badGateway, reason: "Transkription fehlgeschlagen. Bitte erneut versuchen.")
        }
        let transcript = try response.content.decode(Transcription.self).text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else { throw Abort(.unprocessableEntity, reason: "Die Aufnahme enthält keinen erkennbaren Text.") }
        _ = try await service.set(recordings, where: ["_id": id.uuidString], changes: ["$set": ["transcript": transcript] as Document])
        return .init(recordingId: id, text: transcript)
    }
}
