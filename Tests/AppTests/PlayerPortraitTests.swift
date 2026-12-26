import XCTVapor
@testable import App

final class PlayerPortraitTests: XCTestCase {
    func testSavedPortraitSources() {
        func resolve(_ url: String) -> String? {
            FirebaseManager.portraitURL(url, projectId: "test")
        }
        let bucket = "https://firebasestorage.googleapis.com/v0/b/test.appspot.com/o/"
        let current = bucket + "players%2F12972%2Fplayer.png?alt=media&token=abc"
        XCTAssertEqual(resolve(current), current)
        let old = bucket + "players%2F123%2Fplayer_image.png?token=abc"
        XCTAssertEqual(resolve(" " + old + " "), old + "&alt=media")
        for url in ["https://www.oekfb.com/images/player/14201.jpg",
                    "https://oekfb.com/images/player-png/14191.png"] {
            XCTAssertEqual(resolve(url + "?v=1"), url)
        }
        for url in ["https://oekfb.com/images/player/unknown.jpg",
                    "https://oekfb.com.evil.example/images/player/123.jpg",
                    "https://oekfb.com@evil.example/images/player/123.jpg",
                    "http://oekfb.com/images/player/123.jpg",
                    bucket + "players%2F..%2Fadminfiles%2Fa.png",
                    bucket + "adminfiles%2Fa.png?alt=media",
                    current.replacingOccurrences(of: "test.appspot", with: "other.appspot")] {
            XCTAssertNil(resolve(url))
        }
    }

    func testPreviewAcceptsOriginalImageAndReturnsPNGWithoutUploading() throws {
        let app = Application(.testing); defer { app.shutdown() }
        let png = File(data: ByteBuffer(bytes: [137, 80, 78, 71, 13, 10, 26, 10]), filename: "portrait.png")
        app.playerBackgroundRemover = TestPortraitRemover(output: png)
        app.post("preview") { req async throws -> Response in
            try await PlayerImageService.preview(req.content.decode(SavePlayerPortraitRequest.self), req: req)
        }
        let jpeg = File(data: ByteBuffer(bytes: [255, 216, 255, 224]), filename: "original.jpeg")
        try app.test(.POST, "preview", beforeRequest: {
            try $0.content.encode(SavePlayerPortraitRequest(playerImage: jpeg, removeBackground: true, expectedImageUrl: nil), as: .formData)
        }) {
            XCTAssertEqual($0.status, .ok)
            XCTAssertEqual($0.headers.contentType, .png)
            XCTAssertEqual($0.headers.first(name: "Cache-Control"), "no-store")
            XCTAssertEqual(Array($0.body.readableBytesView), Array(png.data.readableBytesView))
        }
        try app.test(.POST, "preview", beforeRequest: {
            try $0.content.encode(SavePlayerPortraitRequest(playerImage: nil, removeBackground: true, expectedImageUrl: nil), as: .formData)
        }) { XCTAssertEqual($0.status, .badRequest) }
    }

    func testRealPortraitProcessorWhenConfigured() throws {
        guard let path = Environment.get("PLAYER_PORTRAIT_TEST_IMAGE"),
              Environment.get("PLAYER_BACKGROUND_PYTHON") != nil else {
            throw XCTSkip("Set PLAYER_PORTRAIT_TEST_IMAGE and PLAYER_BACKGROUND_PYTHON to exercise local inference.")
        }
        let app = Application(.testing); defer { app.shutdown() }
        app.post("preview") { req async throws -> Response in
            try await PlayerImageService.preview(req.content.decode(SavePlayerPortraitRequest.self), req: req)
        }
        let jpeg = File(data: ByteBuffer(data: try Data(contentsOf: URL(fileURLWithPath: path))), filename: "original.jpeg")
        try app.test(.POST, "preview", beforeRequest: {
            try $0.content.encode(SavePlayerPortraitRequest(playerImage: jpeg, removeBackground: true, expectedImageUrl: nil), as: .formData)
        }) {
            XCTAssertEqual($0.status, .ok)
            XCTAssertEqual($0.headers.contentType, .png)
            XCTAssertGreaterThan($0.body.readableBytes, 1000)
        }
    }

    func testPlayerPhotoRoutesRequireAuthentication() throws {
        let app = Application(.testing); defer { app.shutdown() }
        try routes(app)
        for path in ["app/player/\(UUID())/image/source", "admin/players/\(UUID())/image/source"] {
            try app.test(.GET, path) { XCTAssertEqual($0.status, .unauthorized, path) }
        }
        for path in ["app/player/\(UUID())/image", "admin/players/\(UUID())/image", "app/player/\(UUID())/image/preview", "app/team/\(UUID())/player-image/preview", "admin/players/\(UUID())/image/preview", "admin/players/image/preview", "admin/players/\(UUID())/image/initial", "admin/players/\(UUID())/image/remove-background", "app/player/\(UUID())/image/remove-background"] {
            try app.test(.POST, path) { XCTAssertEqual($0.status, .unauthorized, path) }
        }
    }
}


private struct TestPortraitRemover: PlayerBackgroundRemoving {
    let output: File

    func removeBackground(from file: File, req: Request) async throws -> File {
        try UploadValidation.validate(file, allowed: [.jpeg, .png])
        return output
    }
}
