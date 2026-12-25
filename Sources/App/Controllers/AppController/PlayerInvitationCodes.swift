import Fluent
import MongoKitten
import Vapor

extension PlayerAccounts {
    private static let invitationAlphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")

    struct InvitationCodeRequest: Content {
        let email: String
        let code: String
    }

    struct InvitationCodeResponse: Content {
        let token: String
    }

    static func newInvitationToken() -> String {
        UUID().uuidString + UUID().uuidString
    }

    static func newInvitationCode() -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<8).map { _ in
            invitationAlphabet[Int.random(in: invitationAlphabet.indices, using: &generator)]
        })
    }

    static func invitationCodeDigest(_ code: String, email: String) -> String {
        digest(email + ":" + code)
    }

    static func invitationFilter(digest: String, now: Date = Date()) -> Document {
        [
            "expires": ["$gt": now] as Document,
            "$or": [
                ["digest": digest] as Document,
                ["codeTokenDigest": digest, "codeTokenExpires": ["$gt": now] as Document] as Document,
            ],
        ]
    }

    @Sendable static func redeemInvitationCode(_ req: Request) async throws -> InvitationCodeResponse {
        let input = try req.content.decode(InvitationCodeRequest.self)
        let code = input.code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let failure = Abort(.badRequest, reason: "Einladungscode oder E-Mail-Adresse stimmt nicht. Bitte verwende den Link aus der E-Mail oder fordere eine neue Einladung an.")
        guard input.code.utf8.count <= 32, code.count == 8,
              code.allSatisfy(invitationAlphabet.contains), let email = try? address(input.email) else { throw failure }

        let now = Date()
        let collection = try DisciplineService(db: req.db).collection(links)
        let active: Document = [
            "address": email, "change": false, "expires": ["$gt": now] as Document,
            "digest": ["$ne": Null()] as Document, "codeDigest": ["$ne": Null()] as Document,
            "codeAttempts": ["$lt": 11] as Document,
        ]
        // A bad guess counts against all active invitations to this address. The
        // full emailed links retain their original lifetime and are unaffected.
        let attempt = try await collection.updateMany(where: active, to: ["$inc": ["codeAttempts": 1] as Document]).get()
        try MongoCommentaryStore.check(attempt)

        let matchingCode = invitationCodeDigest(code, email: email)
        var match = active
        match["codeDigest"] = matchingCode
        guard attempt.updatedCount > 0 else { throw failure }
        let token = newInvitationToken()
        let result = try await collection.findOneAndUpdate(where: match, to: ["$set": [
            "codeTokenDigest": digest(token), "codeTokenExpires": now.addingTimeInterval(600),
        ] as Document]).execute().get()
        guard result.ok == 1 else { throw result }
        guard result.value != nil else { throw failure }
        return InvitationCodeResponse(token: token)
    }
}
