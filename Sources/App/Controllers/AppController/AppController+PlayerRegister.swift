//
//  File.swift
//  oekfbbackend
//
//  Created by Alon Yakoby on 09.12.25.
//

import Foundation
import Fluent
import MongoKitten
import Vapor

// MARK: - Registration DTOs

/// For team-initiated registrations (team ID required).
struct RegisterTeamPlayerRequest: Content {
    let teamID: UUID

    let name: String
    let email: String
    let birthday: String
    let playerImage: File
    let removeBackground: Bool?
}

/// For pool registrations (future use, team can be nil).
/// Not used yet – just defined for later.
struct RegisterPoolPlayerRequest: Content {
    let teamID: UUID?

    let name: String
    let number: String
    let position: String
    let email: String
    let nationality: String
    let birthday: String

    let playerImage: File
    let identificationImage: File
}

// MARK: - AppController extension

extension PlayerAccounts {
    struct UploadTransport: StorageKey {
        typealias Value = (File, String) throws -> String
    }

    static func upload(_ file: File, path: String, req: Request) async throws -> String {
        if let upload = req.application.storage[UploadTransport.self] { return try upload(file, path) }
        let firebase = req.application.firebaseManager
        try await firebase.authenticate().get()
        return try await firebase.uploadFile(file: file, to: path).get()
    }
}

extension AppController {

    /// POST /app/register/team
    /// Body: multipart/form-data with RegisterTeamPlayerRequest.
    /// Returns: Player.Public
    func registerTeamPlayer(req: Request) async throws -> Player.Public {
        let payload = try req.content.decode(RegisterTeamPlayerRequest.self)
        _ = try await ApplicationAccess.requireTeam(payload.teamID, req: req)
        let user = try req.auth.require(User.self)
        guard user.type == .team || user.hasPermission(.playersCreate) else { throw Abort(.forbidden) }
        let name = payload.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(name.count) else { throw Abort(.badRequest, reason: "Bitte den vollständigen Namen eingeben.") }
        try Player.validateBirthday(payload.birthday)
        try PlayerAccounts.validateBirthYear(String(payload.birthday.prefix(4)))
        let email = try PlayerAccounts.address(payload.email)
        try UploadValidation.validate(payload.playerImage, allowed: [.jpeg, .png])
        try await PlayerAccounts.available(email, req: req)
        if try await Player.query(on: req.db).filter(\.$team.$id == payload.teamID)
            .filter(\.$email == email).first() != nil {
            throw Abort(.conflict, reason: "Diese E-Mail ist im Kader vorhanden. Bitte die Einladung beim Spieler erneut senden.")
        }
        let fees = try await FeeService.load(req).get()
        let portrait = payload.removeBackground == true
            ? try await req.application.playerBackgroundRemover.removeBackground(from: payload.playerImage, req: req)
            : payload.playerImage
        let id = UUID()
        let url = try await PlayerAccounts.upload(portrait, path: PlayerImageService.destination(for: portrait, playerID: id), req: req)
        let player = Player(id: id, sid: try await PlayerAccounts.unusedSID(on: req.db), image: url, team_oeid: nil, email: email,
            name: name, number: "", birthday: payload.birthday, teamID: payload.teamID, nationality: "", position: "",
            eligibility: .Warten, registerDate: currentRegisterDateString(), identification: nil, status: true,
            isCaptain: false, bank: false)
        // Keep the completion requirement on the link across resends and address corrections.
        try await DisciplineService(db: req.db).insertOnce(PlayerAccounts.links, id: id,
            fields: ["userId": UUID().uuidString, "registration": true])
        try await ClubMembership.create(player, on: req.db)
        let saved = try await createRegistrationInvoice(for: player, req: req, fees: fees).get()
        do {
            try await PlayerAccounts.send(req, player: saved, email: email, change: false)
        } catch {
            throw Abort(.conflict, reason: "Spieler bereits angelegt. Einladung fehlgeschlagen. Bitte im Kader beim Spieler erneut senden.")
        }
        return saved.asPublic()
    }

    // MARK: - Shared invoice logic (factored from create)

    /// Creates an invoice using the fee snapshot loaded before player registration.
    private func createRegistrationInvoice(
        for player: Player,
        req: Request,
        fees: FeeSettings
    ) -> EventLoopFuture<Player> {
        // Fetch again to ensure relations are loaded (matches your existing pattern)
        return Player.find(player.id, on: req.db).flatMap { savedPlayer in
            guard let savedPlayer = savedPlayer else {
                return req.eventLoop.future(
                    error: Abort(
                        .notFound,
                        reason: "Player not found after creation."
                    )
                )
            }

            guard let teamID = savedPlayer.$team.id else {
                return req.eventLoop.future(
                    error: Abort(
                        .badRequest,
                        reason: "Player must belong to a team."
                    )
                )
            }

            return Team.find(teamID, on: req.db).flatMap { team in
                guard let team = team else {
                    return req.eventLoop.future(
                        error: Abort(.notFound, reason: "Team not found.")
                    )
                }

                // Generate invoice number: current year + random 5-digit number
                let year = Calendar.current.component(.year, from: Date.viennaNow)
                let randomFiveDigitNumber = String(
                    format: "%05d",
                    Int.random(in: 0..<100_000)
                )
                let invoiceNumber = "\(year)\(randomFiveDigitNumber)"

                let rechnungAmount = -fees.fee(.playerRegistration).euros

                let rechnung = Rechnung(
                    team: team.id!,
                    teamName: team.teamName,
                    number: invoiceNumber,
                    summ: rechnungAmount,
                    topay: nil,
                    previousBalance: team.balance,
                    kennzeichen: team.teamName + " " + savedPlayer.sid + ": Anmeldung"
                )

                rechnung.appliedFee = fees.fee(.playerRegistration)
                return rechnung.save(on: req.db).flatMap {
                    if let currentBalance = team.balance {
                        team.balance = currentBalance + rechnungAmount
                    } else {
                        team.balance = rechnungAmount
                    }

                    return team.save(on: req.db).map {
                        req.logger.info(
                            "Rechnung created and team balance updated for player \(savedPlayer.id?.uuidString ?? "unknown")"
                        )
                        return savedPlayer
                    }
                }
            }
        }
    }

    // MARK: - Small helpers

    /// "yyyy-MM-dd" in Europe/Vienna, to match your registerDate style.
    private func currentRegisterDateString() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "Europe/Vienna")
        return formatter.string(from: Date())
    }
}
