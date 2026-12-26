import Fluent
import Vapor

enum FixtureIssue {
    enum Topic: String, Codable {
        case kitClash, venue, coordination, other

        var title: String {
            switch self {
            case .kitClash: return "Ähnliche Trikotfarben"
            case .venue: return "Sportplatz oder Ausstattung"
            case .coordination: return "Treffpunkt oder Anreise"
            case .other: return "Sonstiges Spielproblem"
            }
        }
    }

    struct Report: Content {
        let id: UUID
        let teamID: UUID
        let topic: Topic
        let note: String
    }

    struct Receipt: Content { let id: UUID }

    struct NotificationTransport: StorageKey {
        typealias Value = @Sendable (UUID) async -> Void
    }

    @Sendable static func report(_ req: Request) async throws -> Receipt {
        guard try req.auth.require(User.self).type == .team else { throw Abort(.forbidden) }
        let input = try req.content.decode(Report.self)
        let matchID = try req.parameters.require("matchID", as: UUID.self)
        let team = try await ApplicationAccess.requireTeam(input.teamID, req: req)
        guard let match = try await Match.find(matchID, on: req.db) else { throw Abort(.notFound) }
        let opponentID: UUID
        if input.teamID == match.$homeTeam.id { opponentID = match.$awayTeam.id }
        else if input.teamID == match.$awayTeam.id { opponentID = match.$homeTeam.id }
        else { throw Abort(.forbidden) }
        guard let opponent = try await Team.find(opponentID, on: req.db) else { throw Abort(.notFound) }

        let note = input.note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty, note.count <= 1000 else {
            throw Abort(.badRequest, reason: "Beschreibe das Problem in 1 bis 1.000 Zeichen.")
        }
        let subject = "\(input.topic.title) · \(team.teamName) / \(opponent.teamName)"
        let conversation = Conversation()
        conversation.$team.id = input.teamID
        conversation.subject = subject
        conversation.icon = team.logo
        conversation.open = true
        conversation.id = input.id
        conversation.fixtureIssueMatchID = matchID
        conversation.opposingTeamID = opponentID
        conversation.messages = [.init(id: UUID(), senderTeam: true, senderName: team.teamName,
            text: note, read: false, attachments: [], senderTeamID: input.teamID, created: .viennaNow)]
        do { try await conversation.create(on: req.db) }
        catch {
            guard let existing = try await Conversation.find(input.id, on: req.db) else { throw error }
            guard existing.$team.id == input.teamID, existing.fixtureIssueMatchID == matchID,
                  existing.subject == subject, existing.messages.first?.text == note else { throw Abort(.conflict) }
            return Receipt(id: input.id)
        }

        if let transport = req.application.storage[NotificationTransport.self] {
            await transport(input.id)
            return Receipt(id: input.id)
        }
        await ConversationPush.send(conversation, req: req, report: true)
        var recipients = Set([Environment.get("FIXTURE_ISSUE_OFFICE_EMAIL") ?? "office@oekfb.eu"])
        for participant in [team, opponent] {
            do {
                if let email = try await participant.$user.get(on: req.db)?.email, !email.isEmpty {
                    recipients.insert(email.lowercased())
                }
            } catch { req.logger.warning("Could not load team account for fixture issue \(input.id)") }
        }
        for recipient in recipients {
            do { try await EmailController().sendNotice(req, to: recipient, subject: "Spielproblem gemeldet",
                body: subject + "\nDas gemeinsame Gespräch findest du im Posteingang.",
                action: "oekfbapp:///management/office/conversation/\(input.id)") }
            catch { req.logger.warning("Could not send fixture issue email for \(input.id)") }
        }
        return Receipt(id: input.id)
    }
}

extension FixtureIssue.Report {
    private enum InputKey: String, CodingKey {
        case id, teamID, teamId, topic, note
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: InputKey.self)
        // The app sends team_id, which convertFromSnakeCase maps to teamId.
        id = try values.decode(UUID.self, forKey: .id)
        teamID = try values.decode(UUID.self, forKey: values.contains(.teamID) ? .teamID : .teamId)
        topic = try values.decode(FixtureIssue.Topic.self, forKey: .topic)
        note = try values.decode(String.self, forKey: .note)
    }
}
