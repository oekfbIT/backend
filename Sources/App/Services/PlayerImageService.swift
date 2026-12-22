import Foundation
import Vapor
import Fluent

struct SavePlayerPortraitRequest: Content {
    let playerImage: File?
    let removeBackground: Bool?
    let expectedImageUrl: String?
}

/// Shared portrait handling for app and admin routes.
enum PlayerImageService {
    /// Existing images are fetched only from the configured Firebase bucket.
    static func source(for player: Player, req: Request) async throws -> Response {
        let file = try await original(for: player, req: req)
        return imageResponse(file)
    }

    static func original(for player: Player, req: Request) async throws -> File {
        guard let url = player.image, !url.isEmpty else {
            throw Abort(.notFound, reason: "Kein Spielerfoto vorhanden.")
        }
        let file = try await req.application.firebaseManager.downloadPlayerImage(from: url)
        try UploadValidation.validate(file, allowed: [.jpeg, .png])
        return file
    }

    static func imageResponse(_ file: File) -> Response {
        Response(status: .ok, headers: ["Content-Type": file.contentType?.description ?? "image/jpeg", "Cache-Control": "no-store"],
                        body: .init(buffer: file.data))
    }

    static func preview(_ input: SavePlayerPortraitRequest, player: Player? = nil, req: Request) async throws -> Response {
        let file = try await resolve(input, player: player, req: req)
        return imageResponse(try await req.application.playerBackgroundRemover.removeBackground(from: file, req: req))
    }

    static func resolve(_ input: SavePlayerPortraitRequest, player: Player?, req: Request) async throws -> File {
        if let file = input.playerImage { return file }
        if let player { return try await original(for: player, req: req) }
        throw Abort(.badRequest, reason: "Bitte ein Spielerfoto auswählen.")
    }

    static func upload(_ file: File, playerID: UUID, req: Request) async throws -> String {
        try UploadValidation.validate(file, allowed: [.jpeg, .png])
        let firebase = req.application.firebaseManager
        try await firebase.authenticate().get()
        return try await firebase.uploadFile(file: file, to: destination(for: file, playerID: playerID)).get()
    }
    static func destination(for file: File, playerID: UUID) -> String {
        let ext = file.contentType == .png ? "png" : "jpeg"
        return "players/\(playerID.uuidString)/image/\(UUID().uuidString).\(ext)"
    }

    static func removeBackgroundAndReplace(player: Player, req: Request) async throws -> Player {
        let input = (req.body.data?.readableBytes ?? 0) > 0
            ? try req.content.decode(SavePlayerPortraitRequest.self)
            : SavePlayerPortraitRequest(playerImage: nil, removeBackground: true, expectedImageUrl: nil)
        return try await replace(.init(playerImage: input.playerImage, removeBackground: true,
                                       expectedImageUrl: input.expectedImageUrl), player: player, req: req)
    }

    /// Update the image field alone so concurrent roster edits are preserved.
    static func replace(_ input: SavePlayerPortraitRequest, player: Player, req: Request) async throws -> Player {
        let id = try player.requireID()
        let previous = player.image
        if let expected = input.expectedImageUrl, expected != (previous ?? "") {
            throw Abort(.conflict, reason: "Das Spielerfoto wurde inzwischen geändert. Bitte die Seite neu laden.")
        }
        guard input.playerImage != nil || input.removeBackground == true else {
            throw Abort(.badRequest, reason: "Bitte ein Spielerfoto auswählen.")
        }
        let source = try await resolve(input, player: player, req: req)
        let file = input.removeBackground == true
            ? try await req.application.playerBackgroundRemover.removeBackground(from: source, req: req)
            : source
        let url = try await upload(file, playerID: id, req: req)
        do {
            try await Player.query(on: req.db).filter(\.$id == id)
                .filter(\.$image == previous).set(\.$image, to: url).update()
            guard let saved = try await Player.find(id, on: req.db), saved.image == url else {
                throw Abort(.conflict, reason: "Das Spielerfoto wurde inzwischen geändert. Bitte die Seite neu laden.")
            }
            if file.contentType == .png {
                await cleanupPrevious(previous, playerID: id, req: req)
            }
            return saved
        } catch {
            // A failed or conflicting DB update must not leave an unused new portrait behind.
            // The same reference checks protect a write that succeeded before a connection failed.
            await cleanupPrevious(url, playerID: id, req: req)
            throw error
        }
    }

    /// Historical match sheets, transfers and events can retain a portrait URL.
    /// Only delete immutable objects created in this player's versioned image directory.
    static func cleanupPrevious(_ previous: String?, playerID: UUID, req: Request) async {
        let firebase = req.application.firebaseManager
        guard let previous, let path = firebase.versionedPlayerImagePath(from: previous, playerID: playerID) else { return }
        let encodedPath = NSRegularExpression.escapedPattern(for: path)
        let pattern = "(?i:\(encodedPath))\\?"
        let contains = DatabaseQuery.Filter.Method.contains(inverse: false, .anywhere)
        do {
            guard try await Player.query(on: req.db).filter(Player.FieldKeys.image, contains, pattern).count() == 0,
                  try await MatchEvent.query(on: req.db).filter(MatchEvent.FieldKeys.image, contains, pattern).count() == 0,
                  try await Transfer.query(on: req.db).filter(Transfer.FieldKeys.playerImage, contains, pattern).count() == 0,
                  try await Match.query(on: req.db).group(.or, { query in
                      query.filter(["homeBlanket", "players", "image"], contains, pattern)
                      query.filter(["awayBlanket", "players", "image"], contains, pattern)
                  }).count() == 0 else { return }
            try await firebase.deleteVersionedPlayerImage(path: path)
        } catch {
            req.logger.warning("Previous player portrait retained after replacement (cleanup failed).")
        }
    }

}
