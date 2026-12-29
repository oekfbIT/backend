import Fluent
import MongoKitten
import Vapor

/// Private alerts follow current account ownership and a live login, never a
/// public follow subscription or a player-supplied team ID.
enum AccountNotice {
    static func team(_ id: UUID, req: Request) async -> User? {
        do {
            guard let owner = try await Team.find(id, on: req.db)?.$user.id,
                  let user = try await User.find(owner, on: req.db), user.type == .team else { return nil }
            return user
        } catch { req.logger.warning("Notification team lookup failed"); return nil }
    }

    static func player(_ id: UUID, req: Request) async -> User? {
        do {
            guard let player = try await Player.find(id, on: req.db) else { return nil }
            let id = try await PlayerAccounts.accountID(player, on: req.db)
            guard let row = try await DisciplineService(db: req.db).collection(PlayerAccounts.links)
                .findOne(["_id": id.uuidString]).get(),
                  let key = row["userId"] as? String, let owner = UUID(uuidString: key),
                  let user = try await User.find(owner, on: req.db), user.type == .player else { return nil }
            return user
        } catch { req.logger.warning("Notification player lookup failed"); return nil }
    }

    static func activeTokens(devices: [TeamChat.PushDevice], sessions: [Token], owners: Set<UUID>) -> Set<String> {
        let valid = Dictionary(uniqueKeysWithValues: sessions.filter(\.isValid).compactMap { session in
            session.id.map { ($0, session.$user.id) }
        })
        return Set(devices.filter { owners.contains($0.user) && valid[$0.session] == $0.user }.map(\.token))
    }

    static func tokens(_ owners: Set<UUID>, req: Request) async throws -> Set<String> {
        guard !owners.isEmpty else { return [] }
        let devices = try await DisciplineService(db: req.db).collection(TeamChat.pushDevices)
            .find(["user": ["$in": owners.map(\.uuidString)] as Document], as: TeamChat.PushDevice.self).allResults().get()
        guard !devices.isEmpty else { return [] }
        let sessions = try await Token.query(on: req.db).filter(\.$id ~~ Array(Set(devices.map(\.session)))).all()
        return activeTokens(devices: devices, sessions: sessions, owners: owners)
    }

    struct PushTransport: StorageKey {
        typealias Value = @Sendable (Set<String>, [String: String]) async -> Void
    }

    static func push(_ tokens: Set<String>, title: String, body: String, data: [String: String], req: Request) async {
        guard !tokens.isEmpty else { return }
        if let deliver = req.application.storage[PushTransport.self] {
            await deliver(tokens, data)
            return
        }
        guard req.application.environment != .testing else { return }
        do {
            let result = try await ExpoPushService.send(to: Array(tokens), title: title, body: body, data: data, req: req)
            if result.failedCount > 0 { req.logger.warning("Expo rejected \(result.failedCount) notification tickets") }
        } catch { req.logger.warning("Push delivery failed") }
    }

    static func email(_ address: String, title: String, body: String, action: String? = nil, req: Request) async {
        guard req.application.environment != .testing, !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do { try await EmailController().sendNotice(req, to: address, subject: title, body: body, action: action) }
        catch { req.logger.warning("Notification email failed") }
    }

    static func send(_ user: User?, title: String, body: String, type: String, path: String,
                     fields: [String: String] = [:], mail: Bool = false, req: Request) async {
        guard let user, let id = user.id else { return }
        var data = fields
        data["type"] = type
        data["path"] = path
        do {
            let recipients = try await NotificationStream.recipients([id], title: title, body: body, data: data, req: req)
            await push(recipients, title: title, body: body, data: data, req: req)
        } catch { req.logger.warning("Notification device lookup failed") }
        if mail {
            await email(user.email, title: title, body: body, action: "oekfbapp://\(path)", req: req)
        }
    }
}

extension AccountNotice {
    static func credentials(previous: String, current: String, passwordChanged: Bool = false, req: Request) async {
        let changed = previous.caseInsensitiveCompare(current) != .orderedSame
        guard changed || passwordChanged else { return }
        let title = changed ? "E-Mail-Adresse geändert" : "Passwort geändert"
        let body = changed ? "Die E-Mail-Adresse deines ÖKFB-Kontos wurde geändert."
            : "Das Passwort deines ÖKFB-Kontos wurde geändert."
        await email(previous, title: title, body: body + " Falls du das nicht veranlasst hast, melde dich bitte bei office@oekfb.eu.", req: req)
    }

    static func credited(_ payment: TeamTopUp, application: Application) async {
        let req = Request(application: application, on: application.eventLoopGroup.next())
        if let playerID = payment.playerDebtID {
            await send(player(playerID, req: req), title: "Zahlung verbucht", body: "Dein Spielerkonto wurde aktualisiert.",
                       type: "player.payment", path: "/player-account/Strafsenat", req: req)
        } else {
            let path = payment.sponsorCheckout == nil ? "/management/office/invoice/\(payment.invoiceID)"
                : "/management/office/finances?teamId=\(payment.teamID)"
            await send(team(payment.teamID, req: req), title: "Zahlung verbucht", body: "Das Mannschaftskonto wurde aktualisiert.",
                       type: "finance.updated", path: path, fields: ["teamId": payment.teamID.uuidString], req: req)
        }
    }

    static func finance(_ teamID: UUID, invoice: UUID?, title: String, req: Request) async {
        let path = invoice.map { "/management/office/invoice/\($0)" }
            ?? "/management/office/finances?teamId=\(teamID)"
        await send(team(teamID, req: req), title: title,
            body: "Die Buchung ist in der Finanzübersicht deiner Mannschaft verfügbar.",
            type: "finance.updated", path: path, fields: ["teamId": teamID.uuidString], mail: true, req: req)
    }
}
