import Foundation
import Fluent
import Vapor

extension AdminController {
    struct PendingDuplicateRequest: Content {
        let ids: [UUID]
    }

    struct PendingDuplicateMatch: Content {
        let id: UUID
        let sid: String
        let name: String
        let image: String?
        let birthday: String
        let eligibility: PlayerEligibility
        let blockedUntil: Date?
        let sameName: Bool
        let birthMatch: String?
    }

    func pendingPlayerDuplicateMatches(req: Request) async throws -> [String: [PendingDuplicateMatch]] {
        let ids = Set(try req.content.decode(PendingDuplicateRequest.self).ids)
        guard ids.count <= 100 else { throw Abort(.badRequest, reason: "Too many player IDs") }
        guard !ids.isEmpty else { return [:] }

        let players = try await Player.query(on: req.db)
            .field(\.$id)
            .field(\.$sid)
            .field(\.$name)
            .field(\.$birthday)
            .field(\.$image)
            .field(\.$eligibility)
            .field(\.$blockdate)
            .sort(\.$name)
            .sort(\.$id)
            .all()
        let profiles = players.compactMap { player -> DuplicateProfile? in
            guard let id = player.id else { return nil }
            return DuplicateProfile(player: player, id: id)
        }
        let byName = Dictionary(grouping: profiles, by: \.nameKey)
        let byYear = Dictionary(grouping: profiles) { $0.birthYear }

        var results: [String: [PendingDuplicateMatch]] = [:]
        for applicant in profiles where ids.contains(applicant.id) && applicant.player.eligibility == .Warten {
            var matches: [PendingDuplicateMatch] = []
            if !applicant.nameKey.isEmpty {
                matches = (byName[applicant.nameKey] ?? []).compactMap { candidate in
                    guard candidate.id != applicant.id else { return nil }
                    return candidate.match(for: applicant, sameName: true)
                }
                if let year = applicant.birthYear, applicant.nameTokens.count >= 2 {
                    let variants = (byYear[year] ?? []).compactMap { candidate -> PendingDuplicateMatch? in
                        guard candidate.nameKey != applicant.nameKey,
                              candidate.nameTokens.count >= 2,
                              !applicant.nameTokens.isDisjoint(with: candidate.nameTokens)
                        else { return nil }
                        return candidate.match(for: applicant, sameName: false)
                    }
                    matches.append(contentsOf: variants)
                }
            }
            results[applicant.id.uuidString.lowercased()] = matches
        }
        return results
    }
}

private struct DuplicateProfile {
    let player: Player
    let id: UUID
    let nameKey: String
    let nameTokens: Set<String>
    let birthYear: String?
    let birthDate: [Int]?

    init(player: Player, id: UUID) {
        self.player = player
        self.id = id
        let locale = Locale(identifier: "de_AT")
        let folded = player.name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
            .replacingOccurrences(of: "ß", with: "ss")
        let tokens = folded.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        nameKey = ["n/a", "null", "undefined"].contains(folded.trimmingCharacters(in: .whitespacesAndNewlines))
            ? "" : tokens.sorted().joined(separator: " ")
        nameTokens = Set(tokens)
        let components = player.birthday.prefix(while: { $0 != "T" })
            .split { !$0.isNumber }
        if let year = components.first(where: { $0.count == 4 }), let value = Int(year), (1900...2099).contains(value) {
            birthYear = String(year)
            let parts = components.compactMap { Int($0) }
            if parts.count == 3, components.first?.count == 4 {
                birthDate = parts
            } else if parts.count == 3, components.last?.count == 4 {
                birthDate = Array(parts.reversed())
            } else {
                birthDate = nil
            }
        } else {
            birthYear = nil
            birthDate = nil
        }
    }

    func match(for applicant: DuplicateProfile, sameName: Bool) -> AdminController.PendingDuplicateMatch {
        let birthMatch: String?
        if let birthDate, birthDate == applicant.birthDate {
            birthMatch = "date"
        } else if let birthYear, birthYear == applicant.birthYear {
            birthMatch = "year"
        } else {
            birthMatch = nil
        }
        return .init(
            id: id,
            sid: player.sid,
            name: player.name,
            image: player.image,
            birthday: player.birthday,
            eligibility: player.eligibility,
            blockedUntil: player.blockdate,
            sameName: sameName,
            birthMatch: birthMatch
        )
    }
}
