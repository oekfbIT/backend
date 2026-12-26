import Vapor

enum MembershipNotice {
    static func transfer(_ transfer: Transfer, req: Request, application: Bool = false) async {
        let target = transfer.team
        let revoked = transfer.revokedAt != nil
        let moved = transfer.status == .angenommen
        let withdrawn = transfer.withdrawn == true
        let title = revoked ? "Transfer widerrufen" : moved ? "Transfer abgeschlossen"
            : withdrawn ? "Transferanfrage zurückgezogen" : "Transferanfrage abgelehnt"
        if !withdrawn && !application {
            await AccountNotice.send(AccountNotice.team(target, req: req), title: title,
                body: "Die Transferanfrage für \(transfer.playerName) wurde aktualisiert.",
                type: "transfer.decision", path: "/management/transfer/my?teamId=\(target)",
                fields: ["teamId": target.uuidString], mail: true, req: req)
        }
        if (moved || revoked), let origin = transfer.origin {
            await AccountNotice.send(AccountNotice.team(origin, req: req), title: title,
                body: "Die Kaderzugehörigkeit von \(transfer.playerName) hat sich geändert.",
                type: "squad.updated", path: "/management/team/edit-squad?teamId=\(origin)",
                fields: ["teamId": origin.uuidString], mail: true, req: req)
        }
        if !application && (withdrawn || moved || revoked || req.auth.get(User.self)?.type == .admin) {
            await AccountNotice.send(AccountNotice.player(transfer.player, req: req), title: title,
                body: "Dein Transfer zu \(transfer.teamName) wurde aktualisiert.",
                type: "transfer.updated", path: "/(tabs)/spieler", mail: moved || revoked, req: req)
        }
    }

    static func application(_ player: UUID, team: Team, accepted: Bool, req: Request) async {
        await AccountNotice.send(AccountNotice.player(player, req: req),
            title: accepted ? "Bewerbung angenommen" : "Bewerbung abgelehnt",
            body: accepted ? "Du bist jetzt im Kader von \(team.teamName)." : "\(team.teamName) hat deine Bewerbung abgelehnt.",
            type: "recruiting.decision", path: "/recruiting/applications", mail: true, req: req)
    }

    static func requestDocuments(_ player: Player, req: Request) async {
        await eligibility(player, req: req)
        guard let id = player.$team.id, let user = await AccountNotice.team(id, req: req) else { return }
        do { _ = try await EmailController().sendUpdatePlayerData(req: req, recipient: user.email, player: player).get() }
        catch { req.logger.warning("Player update email failed") }
    }

    static func eligibility(_ player: Player, req: Request) async {
        guard let id = player.id else { return }
        let title: String
        switch player.eligibility {
        case .Spielberechtigt: title = "Spielberechtigung erteilt"
        case .Abgelehnt: title = "Spieleranmeldung abgelehnt"
        case .Warten: title = "Spielerdaten ergänzen"
        case .Gesperrt: title = "Spielberechtigung geändert"
        }
        if let team = player.$team.id {
            await AccountNotice.send(AccountNotice.team(team, req: req), title: title,
                body: "Die Anmeldung von \(player.name) wurde geprüft.", type: "squad.eligibility",
                path: "/management/team/squad-detail-edit?playerId=\(id)&teamId=\(team)",
                fields: ["teamId": team.uuidString, "playerId": id.uuidString], req: req)
        }
        await AccountNotice.send(AccountNotice.player(id, req: req), title: title,
            body: "Deine Spieleranmeldung wurde geprüft.", type: "player.eligibility",
            path: "/(tabs)/spieler", req: req)
    }
}
