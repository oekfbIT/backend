import Foundation
import Vapor

// MARK: - Firebase Auth + Storage

final class FirebaseManager {
    private let client: Client
    private let apiKey: String
    private let email: String
    private let password: String
    private let projectId: String

    private var idToken: String?

    init(
        client: Client,
        apiKey: String,
        email: String,
        password: String,
        projectId: String
    ) {
        self.client = client
        self.apiKey = apiKey
        self.email = email
        self.password = password
        self.projectId = projectId
    }

    // Sign in with email / password to get idToken
    func authenticate() -> EventLoopFuture<Void> {
        let url =
            "https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=\(apiKey)"

        struct RequestBody: Content {
            let email: String
            let password: String
            let returnSecureToken: Bool
        }

        // Firebase error shape (when status != 200)
        struct FirebaseErrorEnvelope: Content {
            struct FirebaseError: Content {
                let message: String
            }
            let error: FirebaseError
        }

        let requestBody = RequestBody(
            email: email,
            password: password,
            returnSecureToken: true
        )

        return client.post(
            URI(string: url),
            headers: ["Content-Type": "application/json"]
        ) { req in
            try req.content.encode(requestBody)
        }.flatMapThrowing { response in
            // ✅ If Firebase returns an error JSON (no idToken), decoding AuthResponse will fail.
            // So we guard the HTTP status first and decode a helpful error message.
            guard response.status == .ok else {
                if let fbErr = try? response.content.decode(FirebaseErrorEnvelope.self) {
                    throw Abort(.unauthorized, reason: "Firebase auth failed: \(fbErr.error.message)")
                }
                throw Abort(.unauthorized, reason: "Firebase auth failed with status \(response.status.code)")
            }

            let data = try response.content.decode(AuthResponse.self)
            self.idToken = data.idToken
        }
    }

    static func portraitURL(_ raw: String, projectId: String) -> String? {
        guard var url = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil else { return nil }
        url.fragment = nil
        switch url.host {
        case "oekfb.com", "www.oekfb.com":
            // Imported roster photos use numeric player IDs on the old site.
            guard url.percentEncodedPath.range(
                of: #"^/images/(player/[0-9]+\.jpg|player-png/[0-9]+\.png)$"#,
                options: .regularExpression
            ) != nil else { return nil }
            url.query = nil
        case "firebasestorage.googleapis.com":
            let prefix = "/v0/b/\(projectId).appspot.com/o/"
            guard !projectId.isEmpty, url.percentEncodedPath.hasPrefix(prefix),
                  let object = String(url.percentEncodedPath.dropFirst(prefix.count)).removingPercentEncoding,
                  object.hasPrefix("players/"), object.count > "players/".count,
                  !object.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
            // Older links may omit the media selector. Keep the Firebase download token.
            var items = url.queryItems ?? []
            if !items.contains(where: { $0.name == "alt" }) {
                items.append(URLQueryItem(name: "alt", value: "media"))
                url.queryItems = items
            }
            guard items.filter({ $0.name == "alt" }).map({ $0.value }) == ["media"] else { return nil }
        default:
            return nil
        }
        return url.string
    }

    func downloadPlayerImage(from raw: String) async throws -> File {
        guard let url = Self.portraitURL(raw, projectId: projectId) else {
            throw Abort(.badRequest, reason: "Diese Fotoquelle wird nicht unterstützt. Bitte das Spielerfoto neu hochladen.")
        }
        let response = try await client.get(URI(string: url)).get()
        guard response.status == .ok, let bytes = response.body, bytes.readableBytes <= 10 * 1024 * 1024 else {
            throw Abort(.badGateway, reason: "Das vorhandene Spielerfoto konnte nicht geladen werden.")
        }
        let isPNG = bytes.readableBytesView.prefix(8).elementsEqual([137,80,78,71,13,10,26,10])
        let file = File(data: bytes, filename: isPNG ? "player.png" : "player.jpeg")
        try UploadValidation.validate(file, allowed: [.jpeg, .png])
        return file
    }

    /// Identify only player-owned, immutable portrait objects. Legacy SID-based objects
    /// can be reused by older clients and must remain available until separately migrated.
    func versionedPlayerImagePath(from raw: String, playerID: UUID) -> String? {
        guard let url = URLComponents(string: raw), url.scheme == "https",
              url.host == "firebasestorage.googleapis.com", url.user == nil, url.password == nil, url.port == nil,
              url.percentEncodedPath.hasPrefix("/v0/b/\(projectId).appspot.com/o/"),
              let object = url.percentEncodedPath.components(separatedBy: "/o/").last?.removingPercentEncoding else { return nil }
        let parts = object.split(separator: "/")
        guard parts.count == 4, parts[0] == "players", UUID(uuidString: String(parts[1])) == playerID,
              parts[2] == "image", UUID(uuidString: String(parts[3]).components(separatedBy: ".").first ?? "") != nil else { return nil }
        return url.percentEncodedPath
    }

    func deleteVersionedPlayerImage(path: String) async throws {
        try await authenticate().get()
        guard let idToken else { throw Abort(.unauthorized) }
        let response = try await client.delete(URI(string: "https://firebasestorage.googleapis.com\(path)"),
                                               headers: ["Authorization": "Bearer \(idToken)"]).get()
        guard response.status == .ok || response.status == .noContent || response.status == .notFound else {
            throw Abort(.badGateway)
        }
    }

    // Uploads a File to Firebase Storage and returns a public download URL
    func uploadFile(file: File, to path: String) -> EventLoopFuture<String> {
        guard let idToken = idToken else {
            return client.eventLoop.future(error: Abort(.unauthorized, reason: "FirebaseManager missing idToken. Call authenticate() first."))
        }

        // Encode object name for use in Firebase REST API
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/") // we want "/" as "%2F"
        let encodedName =
            path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path

        let url =
            "https://firebasestorage.googleapis.com/v0/b/\(projectId).appspot.com/o?name=\(encodedName)"

        return client.post(
            URI(string: url),
            headers: [
                "Authorization": "Bearer \(idToken)",
                "Content-Type": file.contentType?.description
                    ?? "application/octet-stream",
            ]
        ) { req in
            req.body = file.data
        }.flatMapThrowing { response in
            guard response.status == .ok else {
                // Try to capture Firebase's error body for easier debugging
                let raw = response.body?.string ?? ""
                if !raw.isEmpty {
                    throw Abort(.internalServerError, reason: "File upload failed: \(raw)")
                }
                throw Abort(.internalServerError, reason: "File upload failed with status \(response.status.code)")
            }

            let data = try response.content.decode(UploadResponse.self)

            guard let token = data.downloadTokens, !token.isEmpty else {
                throw Abort(
                    .internalServerError,
                    reason: "Missing download token from Firebase response"
                )
            }

            // Final download URL (this is what you store in Player.image / identification)
            let downloadURL =
                "https://firebasestorage.googleapis.com/v0/b/\(self.projectId).appspot.com/o/\(encodedName)?alt=media&token=\(token)"

            return downloadURL
        }
    }
}

// MARK: - DTOs

struct AuthResponse: Content {
    let idToken: String
}

struct UploadResponse: Content {
    let name: String
    let bucket: String
    let generation: String
    let metageneration: String
    let contentType: String
    let timeCreated: String
    let updated: String
    let storageClass: String
    let size: String
    let md5Hash: String

    // Not guaranteed to be present on every response → optional
    let contentEncoding: String?
    let contentDisposition: String?
    let contentLanguage: String?
    let cacheControl: String?

    // Defensive: can be missing in some edge cases
    let downloadTokens: String?
}

// MARK: - Application storage hook

extension Application {
    private struct FirebaseManagerKey: StorageKey {
        typealias Value = FirebaseManager
    }

    var firebaseManager: FirebaseManager {
        get {
            guard let firebaseManager = self.storage[FirebaseManagerKey.self] else {
                fatalError("FirebaseManager not set.")
            }
            return firebaseManager
        }
        set {
            self.storage[FirebaseManagerKey.self] = newValue
        }
    }
}

// MARK: - Helpers

private extension ByteBuffer {
    var string: String? { getString(at: readerIndex, length: readableBytes) }
}
