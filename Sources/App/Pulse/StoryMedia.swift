import Crypto
import Foundation
import MongoKitten
import Vapor

enum StoryMedia {
    struct Upload: Content {
        let media: File
        let caption: String?
        let crop: String?
        let tags: String?
    }

    // Fractions of the oriented source image, independent of screen size.
    struct Crop: Decodable {
        let x, y, width, height: Double

        static func filter(_ raw: String?) throws -> String {
            guard let raw else { return "" }
            guard raw.utf8.count <= 512,
                let c = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
                c.x >= 0, c.y >= 0, c.width > 0, c.height > 0,
                c.x + c.width <= 1.000001, c.y + c.height <= 1.000001
            else { throw Abort(.badRequest, reason: "Ungültiger Bildausschnitt.") }
            return "crop=iw*\(c.width):ih*\(c.height):iw*\(c.x):ih*\(c.y):exact=1,"
        }
    }

    private static func run(_ tool: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool, "-v", "error"] + arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: deadline)
        defer { deadline.cancel() }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Abort(.badRequest, reason: "Medium konnte nicht verarbeitet werden.")
        }
        return output
    }

    private struct Probe: Decodable {
        struct Stream: Decodable {
            let width: Int
            let height: Int
            let duration: String?
        }
        struct Format: Decodable { let duration: String? }
        let streams: [Stream]
        let format: Format
    }

    static func normalize(_ file: File, crop: String? = nil) throws -> (File, String, File?) {
        let cropFilter = try Crop.filter(crop)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("source")
        try Data(file.data.readableBytesView).write(to: input)
        let options = [
            "-protocol_whitelist", "file", "-format_whitelist", "mov,matroska,webm,jpeg_pipe,png_pipe,webp_pipe",
            "-threads", "2",
        ]
        let raw = try run(
            "ffprobe",
            options + [
                "-select_streams", "v:0", "-show_entries",
                "stream=width,height,duration:format=duration", "-of", "json", input.path,
            ])
        guard let probe = try? JSONDecoder().decode(Probe.self, from: raw),
            let stream = probe.streams.first, stream.width > 0, stream.height > 0,
            stream.width <= 12000, stream.height <= 12000, stream.width * stream.height <= 50_000_000
        else { throw Abort(.badRequest, reason: "Bitte ein Foto oder Video auswählen.") }
        let mime = file.contentType?.type
        let image = mime == "image"
        if !image {
            guard mime == "video", let duration = probe.format.duration.flatMap(Double.init),
                duration > 0, duration <= 60, (stream.duration.flatMap(Double.init) ?? duration) <= 60
            else { throw Abort(.badRequest, reason: "Videos dürfen maximal 60 Sekunden lang sein.") }
        }
        let name = image ? "story.jpg" : "story.mp4"
        let output = dir.appendingPathComponent(name)
        let fit =
            "scale=720:1280:force_original_aspect_ratio=decrease:force_divisible_by=2,setsar=1"
        let encode =
            image
            ? ["-frames:v", "1", "-q:v", "2"]
            : [
                "-map", "0:a:0?", "-t", "60", "-c:v", "libx264", "-preset", "veryfast", "-crf", "23",
                "-maxrate", "3500k", "-bufsize", "7000k", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags",
                "+faststart",
            ]
        _ = try run(
            "ffmpeg",
            options + [
                "-i", input.path, "-map", "0:v:0", "-map_metadata", "-1",
                "-vf", image ? cropFilter + fit : "fps=30," + fit, "-threads", "2",
            ] + encode + [output.path])
        let data = try Data(contentsOf: output)
        guard !data.isEmpty else { throw Abort(.badRequest) }
        var thumbnail: File?
        if !image {
            let frame = dir.appendingPathComponent("preview.jpg")
            _ = try run("ffmpeg", ["-i", output.path, "-vf", "thumbnail=12,scale=360:-2",
                                   "-frames:v", "1", "-q:v", "3", frame.path])
            thumbnail = try File(data: ByteBuffer(bytes: Data(contentsOf: frame)), filename: "preview.jpg")
        }
        return (File(data: ByteBuffer(bytes: data), filename: name), image ? "image" : "video", thumbnail)
    }

    // Keep the permanent Firebase download token on the server. Archive links
    // are short-lived and scoped to one story and one access level.
    static func link(_ story: PulseStory, access: String = "public") -> String {
        let path = "/webClient/pulse/media/" + story.id
        guard access != "public" else { return path }
        let until = Int(Date().timeIntervalSince1970) + 3600
        return path + "?access=\(access)&until=\(until)&signature=" + signature(story, access, until)
    }

    static func signature(_ story: PulseStory, _ access: String, _ until: Int) -> String {
        let key = SymmetricKey(data: Data((story.mediaKey ?? story.url).utf8))
        return HMAC<SHA256>.authenticationCode(for: Data("\(story.id):\(access):\(until)".utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()
    }
}

extension PulseCommunityController {
    func storyMedia(req: Request) async throws -> Response {
        let id = try req.parameters.require("storyId", as: UUID.self).uuidString
        guard
            let story = try await PulseStore(db: req.db).collection(PulseStory.collection)
                .findOne(["_id": id], as: PulseStory.self).get(),
            story.url.hasPrefix("https://firebasestorage.googleapis.com/")
        else { throw Abort(.notFound) }
        if story.removed || story.expires <= Date() {
            guard let access = req.query[String.self, at: "access"],
                access == "admin" || (access == "owner" && !story.removed),
                let until = req.query[Int.self, at: "until"], Double(until) > Date().timeIntervalSince1970,
                req.query[String.self, at: "signature"] == StoryMedia.signature(story, access, until)
            else { throw Abort(.notFound) }
        }
        var headers = HTTPHeaders()
        if let range = req.headers.first(name: .range) { headers.add(name: .range, value: range) }
        let preview = req.query[String.self, at: "thumbnail"] == "1"
        guard let url = preview ? story.thumbnail : Optional(story.url),
            url.hasPrefix("https://firebasestorage.googleapis.com/") else { throw Abort(.notFound) }
        let upstream = try await req.client.get(URI(string: url), headers: headers)
        guard [.ok, .partialContent].contains(upstream.status), let bytes = upstream.body else {
            throw Abort(.badGateway)
        }
        let response = Response(status: upstream.status, body: .init(buffer: bytes))
        for key in ["Content-Type", "Content-Range", "Accept-Ranges"] {
            if let value = upstream.headers.first(name: key) { response.headers.replaceOrAdd(name: key, value: value) }
        }
        response.headers.replaceOrAdd(name: .cacheControl, value: "private, no-store")
        response.headers.replaceOrAdd(name: "X-Content-Type-Options", value: "nosniff")
        return response
    }
}
