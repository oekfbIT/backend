//
//  File.swift
//  
//
//  Created by Alon Yakoby on 29.05.24.
//

import Vapor
import Smtp
import NIO

final class EmailController {
    private var smtpHost: String { Environment.get("SMTP_HOST") ?? "smtp.easyname.com" }
    private var smtpPort: Int { Int(Environment.get("SMTP_PORT") ?? "587") ?? 587 }
    private var smtpUser: String { Environment.get("SMTP_USERNAME") ?? "" }
    private var smtpPass: String { Environment.get("SMTP_PASSWORD") ?? "" }
    private var fromAddress: String { Environment.get("SMTP_FROM_ADDRESS") ?? "office@oekfb.eu" }
    private var fromName: String { Environment.get("SMTP_FROM_NAME") ?? "Admin" }
    
    private func senderEmail() -> EmailAddress {
        EmailAddress(address: fromAddress, name: fromName)
    }

    /// Office copies are restricted to ordinary correspondence without credentials or personal links.
    private func copyRecipients(recipient: String) -> [EmailAddress] {
        let address = fromAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        // A mailbox already in To must not receive a second copy.
        guard !address.isEmpty,
              address.caseInsensitiveCompare(recipient.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame else {
            return []
        }
        return [EmailAddress(address: address)]
    }
    
    private func applySMTPConfig(_ req: Request) throws {
        try applySMTPConfig(req.application)
    }

    private func applySMTPConfig(_ application: Application) throws {
        guard !smtpUser.isEmpty, !smtpPass.isEmpty else {
            application.logger.error("SMTP credentials are not configured.")
            throw Abort(.internalServerError, reason: "Email service not configured")
        }
        
        application.smtp.configuration = SmtpServerConfiguration(
            hostname: smtpHost,
            port: smtpPort,
            signInMethod: .credentials(username: smtpUser, password: smtpPass),
            secure: .startTls,
            helloMethod: .ehlo
        )
    }

    func sendNotice(_ req: Request, to recipient: String, subject: String, body: String, action: String? = nil) async throws {
        try applySMTPConfig(req)
        let mail = try Email(from: senderEmail(), to: [EmailAddress(address: recipient)],
                             subject: "ÖKFB – " + subject, body: MailLayout.text(subject: subject, body: body, action: action), isBodyHtml: true)
        if case .failure = try await req.smtp.send(mail).get() {
            throw Abort(.badGateway, reason: "E-Mail konnte nicht gesendet werden.")
        }
    }

    func sendTeamTopUpConfirmation(application: Application, topUp: TeamTopUp) async throws {
        try applySMTPConfig(application)
        _ = try Self.teamTopUpBody(topUp) // Validate credited payment before preparing any message.
        let date = DateFormatter()
        date.locale = Locale(identifier: "de_AT")
        date.timeZone = TimeZone(identifier: "Europe/Vienna")
        date.dateFormat = "dd.MM.yyyy HH:mm zzz"
        let money = NumberFormatter()
        money.locale = Locale(identifier: "de_AT"); money.numberStyle = .currency; money.currencyCode = "EUR"
        func amount(_ value: Double) -> String { money.string(from: NSNumber(value: value)) ?? String(format: "%.2f EUR", value) }
        let rendered = try await EmailTemplateService.render(key: "teamTopUp", values: [
            "detailsUrl": "oekfbapp:///management/office/invoice/\(topUp.invoiceID)",
            "invoiceNumber": topUp.invoiceNumber, "teamName": topUp.teamName,
            "amount": amount(Double(topUp.amountMinor) / 100),
            "fee": amount(Double(topUp.effectiveCreditPolicy == .stripeNet ? (topUp.feeMinor ?? 0) : 0) / 100),
            "credit": amount(Double(try topUp.creditAmountMinor) / 100),
            "paidAt": date.string(from: topUp.paidAt!), "transaction": topUp.paymentIntentID!,
            "balanceBefore": amount(topUp.balanceBefore!), "balanceAfter": amount(topUp.balanceAfter!),
            "sandbox": topUp.livemode ? "" : "SANDBOX: Dies war eine Testzahlung."
        ], on: application.db)
        let email = try Email(from: senderEmail(), to: [EmailAddress(address: topUp.recipient)],
                              bcc: copyRecipients(recipient: topUp.recipient),
                              subject: rendered.subject, body: rendered.html, isBodyHtml: true)
        try await application.smtp.send(email)
    }

    static func teamTopUpBody(_ topUp: TeamTopUp) throws -> String {
        guard topUp.creditedAt != nil, let paidAt = topUp.paidAt,
              let before = topUp.balanceBefore, let after = topUp.balanceAfter,
              let transaction = topUp.paymentIntentID else {
            throw Abort(.conflict, reason: "Cannot email an uncredited top-up.")
        }
        let date = DateFormatter()
        date.locale = Locale(identifier: "de_AT")
        date.timeZone = TimeZone(identifier: "Europe/Vienna")
        date.dateFormat = "dd.MM.yyyy HH:mm zzz"
        let money = NumberFormatter()
        money.locale = Locale(identifier: "de_AT"); money.numberStyle = .currency; money.currencyCode = "EUR"
        func amount(_ value: Double) -> String { money.string(from: NSNumber(value: value)) ?? String(format: "%.2f EUR", value) }
        return """
        Guten Tag,

        die Einzahlung für \(topUp.teamName) wurde erfolgreich Ihrem Mannschaftskonto gutgeschrieben.

        Eingezahlt: \(amount(Double(topUp.amountMinor) / 100))
        Abgezogene Stripe-Gebühren: \(amount(Double(topUp.effectiveCreditPolicy == .stripeNet ? (topUp.feeMinor ?? 0) : 0) / 100))
        Gutgeschrieben: \(amount(Double(try topUp.creditAmountMinor) / 100))
        Bezahlt am: \(date.string(from: paidAt))
        Belegnummer: \(topUp.invoiceNumber)
        Transaktions-ID (Stripe): \(transaction)
        Guthaben vorher: \(amount(before))
        Guthaben nachher: \(amount(after))

        Den bezahlten Einzahlungsbeleg finden Sie in Ihrer Finanzhistorie.
        \(topUp.livemode ? "" : "SANDBOX: Dies war eine Testzahlung.")
        Sportliche Grüße
        Ihr ÖKFB Team
        """
    }

    func sendTeamAccountPassword(req: Request, recipient: String, password: String) throws -> EventLoopFuture<HTTPStatus> {
        if let transport = req.application.storage[RegistrationMailTransportKey.self] { return transport(req, "sendTeamAccountPassword") }
        try applySMTPConfig(req)
        return sendTemplate(req: req, recipient: recipient, key: "sendTeamAccountPassword", values: ["email": String(describing: recipient), "password": String(describing: password)])

    }

    func sendTestEmail(req: Request) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)
        
        req.logger.debug("SMTP configuration applied")

        return sendTemplate(req: req, recipient: "alon.yakoby@gmail.com", key: "sendTestEmail", values: [:])

    }
    
    func sendEmailWithData(req: Request, recipient: String, email: String, password: String) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)
        
        req.logger.debug("SMTP configuration applied")

        return sendTemplate(req: req, recipient: recipient, key: "sendEmailWithData", values: ["email": String(describing: email), "password": String(describing: password)])

    }

    func sendPlayerEligibilityDecision(
        req: Request,
        recipient: String,
        player: Player,
        approved: Bool,
        rejectionReason: String?
    ) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)

        return sendTemplate(req: req, recipient: recipient, key: approved ? "playerApproved" : "playerRejected", values: [
            "playerName": player.name, "playerSid": player.sid,
            "rejectionReason": rejectionReason ?? "Die Voraussetzungen für die Freigabe wurden nicht erfüllt."
        ])

    }
    
    func sendRegistrationNotice(req: Request, recipient: String, event: String, registration: TeamRegistration, values: [String: String]) throws -> EventLoopFuture<HTTPStatus> {
        if let transport = req.application.storage[RegistrationMailTransportKey.self] { return transport(req, "sendRegistrationNotice") }
        try applySMTPConfig(req)
        return req.eventLoop.makeFutureWithTask {
            var mailValues = values
            if ["documentsReceived", "paymentReceived", "approved", "rejected", "statusLink"].contains(event) {
                mailValues["statusUrl"] = try await RegistrationFlow.prepareStatusLink(registration, req: req)
            }
            return try await self.sendTemplate(req: req, recipient: recipient, key: "registration." + event, values: mailValues).get()
        }
    }

    static func allowsOfficeCopy(_ values: [String: String]) -> Bool {
        !values.keys.contains { $0 == "password" || $0.hasSuffix("Url") }
    }

    private func sendTemplate(req: Request, recipient: String, key: String, values: [String: String]) -> EventLoopFuture<HTTPStatus> {
        req.eventLoop.makeFutureWithTask {
            let rendered = try await EmailTemplateService.render(key: key, values: values, on: req.db)
            let email = try Email(from: self.senderEmail(), to: [EmailAddress(address: recipient)],
                                  bcc: Self.allowsOfficeCopy(values) ? self.copyRecipients(recipient: recipient) : [],
                                  subject: rendered.subject, body: rendered.html, isBodyHtml: true)
            let result = try await req.smtp.send(email).get()
            switch result {
            case .success: return .ok
            case .failure: throw Abort(.badGateway, reason: "E-Mail konnte nicht gesendet werden.")
            }
        }
    }

    func sendWelcomeMail(req: Request, recipient: String, registration: TeamRegistration?) throws -> EventLoopFuture<HTTPStatus> {
        guard let registration else { throw Abort(.notFound, reason: "Team registration not found") }
        return req.eventLoop.makeFutureWithTask {
            let values = try await RegistrationFlow.prepareDocumentInvitation(registration, req: req)
            if let transport = req.application.storage[RegistrationMailTransportKey.self] {
                return try await transport(req, "sendWelcomeMail").get()
            }
            try self.applySMTPConfig(req)
            return try await self.sendTemplate(req: req, recipient: recipient, key: "sendWelcomeMail", values: values).get()
        }
    }

    func sendPaymentMail(req: Request, recipient: String, registration: TeamRegistration?) throws -> EventLoopFuture<HTTPStatus> {
        if let transport = req.application.storage[RegistrationMailTransportKey.self] { return transport(req, "sendPaymentMail") }
        try applySMTPConfig(req)
        
        // Ensure registration and registration ID exist
        guard let registration = registration, registration.id != nil else {
            throw Abort(.notFound, reason: "Team registration not found")
        }

        // Calculate the amount
        let amount: Double = max(0, -(registration.paidAmount ?? 0))


        req.logger.debug("SMTP configuration applied")

        return req.eventLoop.makeFutureWithTask {
            let statusUrl = try await RegistrationFlow.prepareStatusLink(registration, req: req)
            return try await self.sendTemplate(req: req, recipient: recipient, key: "sendPaymentMail", values: ["amount": String(format: "%.2f", amount), "deposit": String(format: "%.2f", registration.kaution ?? 0), "teamName": registration.teamName.uppercased(), "statusUrl": statusUrl]).get()
        }

    }

    func sendPaymentInstruction(req: Request, recipient: String, due: Double) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)

        req.logger.debug("SMTP configuration applied")

        return sendTemplate(req: req, recipient: recipient, key: "sendPaymentInstruction", values: [:])

    }

    func sendRefLogin(req: Request, recipient: String, email: String, password: String) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)

        req.logger.debug("SMTP configuration applied")

        return sendTemplate(req: req, recipient: recipient, key: "sendRefLogin", values: ["email": String(describing: email), "password": String(describing: password)])

    }

    func sendTeamLogin(req: Request, recipient: String, email: String, password: String, registration: TeamRegistration) throws -> EventLoopFuture<HTTPStatus> {
        if let transport = req.application.storage[RegistrationMailTransportKey.self] { return transport(req, "sendTeamLogin") }
        try applySMTPConfig(req)

        req.logger.debug("SMTP configuration applied")

        return req.eventLoop.makeFutureWithTask {
            let statusUrl = try await RegistrationFlow.prepareStatusLink(registration, req: req)
            return try await self.sendTemplate(req: req, recipient: recipient, key: "sendTeamLogin", values: ["email": email, "password": password, "statusUrl": statusUrl]).get()
        }

    }

    func sendUpdatePlayerData(req: Request, recipient: String, player: Player) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)

        req.logger.debug("SMTP configuration applied")

        return sendTemplate(req: req, recipient: recipient, key: "sendUpdatePlayerData", values: [
            "playerName": player.name, "playerSid": player.sid,
            "detailsUrl": "oekfbapp:///management/team/squad-detail-edit?playerId=\(try player.requireID())"
        ])

    }

    func sendTransferRequest(req: Request, recipient: String, transfer: Transfer) throws -> EventLoopFuture<HTTPStatus> {
        let transferID = try transfer.requireID()
        let actionToken = try EmailActionLink.token(kind: "transfer", id: transferID)
        try applySMTPConfig(req)

        req.logger.debug("SMTP configuration applied")

        return sendTemplate(req: req, recipient: recipient, key: "sendTransferRequest", values: ["playerName": String(describing: transfer.playerName), "teamName": String(describing: transfer.teamName), "actionUrl": "https://oekfb.eu/#/transfer/\(transferID)?token=\(actionToken)"])

    }

}

extension EmailController {
    func formatDate(_ date: Date?) -> String {
        guard let date = date else { return "unbekanntes Datum" }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.locale = Locale(identifier: "de_AT")
        formatter.timeZone = TimeZone(identifier: "Europe/Vienna")
        return formatter.string(from: date)
    }

    func sendCancellationNotification(req: Request, recipient: String, match: Match) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)
        
        let matchDateString = formatDate(match.details.date)
        let details = "https://oekfb.eu/#/match/\(try match.requireID())"

        return sendTemplate(req: req, recipient: recipient, key: "sendCancellationNotification", values: ["gameday": String(describing: match.details.gameday), "matchDate": matchDateString, "detailsUrl": details])

    }

    func sendPostPone(req: Request, postpone: PostponeRequest, cancellerName: String, recipient: String, match: Match) throws -> EventLoopFuture<HTTPStatus> {
        let postponeID = try postpone.requireID()
        let actionToken = try EmailActionLink.token(kind: "postpone", id: postponeID)
        try applySMTPConfig(req)
        
        let matchDateString = formatDate(match.details.date)

        return sendTemplate(req: req, recipient: recipient, key: "sendPostPone", values: ["teamName": String(describing: cancellerName), "gameday": String(describing: match.details.gameday), "matchDate": String(describing: matchDateString), "actionUrl": "https://www.oekfb.eu/#/postpone/\(postponeID)?token=\(actionToken)"])

    }

    func approve(req: Request, approverName: String, recipient: String, match: Match) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)
        
        let matchDateString = formatDate(match.details.date)
        let details = "https://oekfb.eu/#/match/\(try match.requireID())"

        return sendTemplate(req: req, recipient: recipient, key: "approve", values: ["teamName": String(describing: approverName), "gameday": String(describing: match.details.gameday), "matchDate": matchDateString, "detailsUrl": details])

    }

    func deny(req: Request, denierName: String, recipient: String, match: Match) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)
        
        let matchDateString = formatDate(match.details.date)
        let details = "https://oekfb.eu/#/match/\(try match.requireID())"

        return sendTemplate(req: req, recipient: recipient, key: "deny", values: ["teamName": String(describing: denierName), "gameday": String(describing: match.details.gameday), "matchDate": matchDateString, "detailsUrl": details])

    }

    func informRefereeCancellation(req: Request, email: String, name: String, match: Match) throws -> EventLoopFuture<HTTPStatus> {
        try applySMTPConfig(req)
        
        let matchDateString = formatDate(match.details.date)
        let details = "https://oekfb.eu/#/match/\(try match.requireID())"

        return sendTemplate(req: req, recipient: email, key: "informRefereeCancellation", values: ["homeTeam": String(describing: match.homeBlanket?.name ?? "Heimteam"), "awayTeam": String(describing: match.awayBlanket?.name ?? "Auswärtsteam"), "gameday": String(describing: match.details.gameday), "matchDate": matchDateString, "detailsUrl": details])

    }
}

// MARK: - EmailController: switch from "enter code" to "click link"

extension EmailController {

    func sendEmailVerificationLink(
        req: Request,
        recipient: String,
        verificationUrl: String
    ) throws -> EventLoopFuture<HTTPStatus> {
        if let transport = req.application.storage[RegistrationMailTransportKey.self] { return transport(req, "sendEmailVerificationLink") }

        try applySMTPConfig(req)

        req.logger.debug("SMTP configuration applied")
        req.logger.info("Sending verification link to: \(recipient)")
        req.logger.debug("Verification URL generated")


        return sendTemplate(req: req, recipient: recipient, key: "sendEmailVerificationLink", values: ["verificationUrl": String(describing: verificationUrl)])

    }
}

extension EmailController {
    struct PlayerMailTransport: StorageKey {
        typealias Value = (String, String) throws -> Void
    }

    struct PoolMailTransport: StorageKey {
        typealias Value = (String, String, String) throws -> Void
    }

    func sendPoolNotice(_ req: Request, to recipient: String, subject: String, body: String) async throws {
        if let deliver = req.application.storage[PoolMailTransport.self] {
            return try deliver(recipient, subject, body)
        }
        try await sendNotice(req, to: recipient, subject: subject, body: body, action: "oekfbapp:///player-pool")
    }

    struct RecoveryMailTransport: StorageKey {
        typealias Value = (String, PlayerRecoveryMailJob.Notice) throws -> Void
    }

    func sendRecoveryNotice(_ app: Application, to recipient: String, notice: PlayerRecoveryMailJob.Notice) async throws {
        if let deliver = app.storage[RecoveryMailTransport.self] {
            return try deliver(recipient, notice)
        }
        try applySMTPConfig(app)
        let mail = try Email(from: senderEmail(), to: [EmailAddress(address: recipient)],
                             subject: "ÖKFB – " + notice.subject, body: MailLayout.text(subject: notice.subject, body: notice.body,
                                action: notice == .approved ? PlayerRecoveryMailJob.setupURL : nil), isBodyHtml: true)
        try await app.smtp.send(mail)
    }

    struct PlayerInvitationCodeTransport: StorageKey {
        typealias Value = (String, String, String?) throws -> Void
    }

    func sendPlayerLink(_ req: Request, to recipient: String, token: String, change: Bool, code: String?, recovery: Bool = false) async throws {
        if let deliver = req.application.storage[PlayerInvitationCodeTransport.self] {
            return try deliver(recipient, token, code)
        }
        if let deliver = req.application.storage[PlayerMailTransport.self] {
            return try deliver(recipient, token)
        }
        try applySMTPConfig(req)
        let pulse = Environment.get("PLAYER_PULSE_URL") ?? "https://pitch-pulse-pro-little.base44.app"
        let action = change ? "E-Mail-Adresse bestätigen" : recovery ? "Passwort für dein Spielerkonto festlegen" : "Spielerprofil erstellen"
        let codeFragment = code.map { "&code=\($0)" } ?? ""
        let setupQuery = recovery ? "?recovery=1" : ""
        let url = EmailTemplateService.escape("\(pulse)/spielerkonto\(setupQuery)#token=\(token)\(codeFragment)")
        let codeInstructions = code.map(EmailTemplateService.escape).map {
            if recovery {
                return """
                <p>Dein Code: <strong>\($0)</strong></p>
                <p>Geh zurück in die ÖKFB-App zu <strong>Spieler → Passwort festlegen</strong>. Gib dort diese E-Mail-Adresse und den Code ein. Du kannst dein Passwort auch über den persönlichen Link unten auf Pulse festlegen.</p>
                """
            }
            return """
            <p>Einladungscode: <strong>\($0)</strong></p>
            <p>So geht’s in der ÖKFB-App weiter:</p>
            <ol>
              <li>Geh zurück in die ÖKFB-App und öffne unten den Tab <strong>Spieler</strong>.</li>
              <li>Tippe auf <strong>Spielerkonto aktivieren oder Hilfe</strong> und wähle <strong>Einladung erhalten</strong>.</li>
              <li>Gib die E-Mail-Adresse ein, an die diese Nachricht gesendet wurde, und den Einladungscode von oben. Tippe auf <strong>Einladung öffnen</strong>, um dein Konto in der App einzurichten.</li>
            </ol>
            """
        } ?? ""
        let linkLabel = code == nil || recovery ? action : "Spielerprofil auf Pulse erstellen"
        let body = """
        <h1>\(action)</h1>
        \(codeInstructions)
        <p>Öffne diesen persönlichen Link innerhalb von 48 Stunden.</p>
        <p><a href="\(url)">\(linkLabel)</a></p>
        <p>Dieser Link ist persönlich und nur einmal gültig. Falls du diese Nachricht nicht erwartet hast, ignoriere sie bitte.</p>
        """
        // A bearer link must never be copied to the office mailbox.
        let mail = try Email(from: senderEmail(), to: [EmailAddress(address: recipient)],
                             subject: "ÖKFB – \(action)", body: MailLayout.document(subject: action, html: body), isBodyHtml: true)
        if case .failure = try await req.smtp.send(mail).get() {
            throw Abort(.badGateway, reason: "E-Mail konnte nicht gesendet werden.")
        }
    }
}
