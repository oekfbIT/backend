import Foundation
import Vapor

/// Provider boundary for CPU inference or an alternative background removal service.
protocol PlayerBackgroundRemoving {
    func removeBackground(from file: File, req: Request) async throws -> File
}

struct LocalPlayerBackgroundRemover: PlayerBackgroundRemoving {
    private static let queue = DispatchQueue(label: "player-background-removal", qos: .userInitiated)
    private static let capacity = DispatchSemaphore(value: 2)

    func removeBackground(from file: File, req: Request) async throws -> File {
        try UploadValidation.validate(file, allowed: [.jpeg, .png])
        guard Self.reserveSlot() else {
            throw Abort(.serviceUnavailable, reason: "Die Bildverarbeitung ist ausgelastet. Bitte erneut versuchen.")
        }
        let bytes = Data(file.data.readableBytesView)
        return try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                defer { Self.capacity.signal() }
                do {
                    let output = try Self.process(bytes)
                    let result = File(data: ByteBuffer(data: output), filename: "spielerfoto.png")
                    try UploadValidation.validate(result, allowed: [.png])
                    continuation.resume(returning: result)
                } catch {
                    req.logger.warning("Player background removal failed: \(error)")
                    if let abort = error as? AbortError, abort.status == .unprocessableEntity {
                        continuation.resume(throwing: Abort(.unprocessableEntity, reason: "Der Hintergrund konnte nicht entfernt werden. Bitte ein anderes Foto wählen oder erneut versuchen."))
                    } else {
                        continuation.resume(throwing: Abort(.serviceUnavailable, reason: "Die Bildverarbeitung ist vorübergehend nicht verfügbar. Bitte später erneut versuchen."))
                    }
                }
            }
        }
    }

    private static func reserveSlot() -> Bool {
        capacity.wait(timeout: .now()) == .success
    }

    private static func process(_ bytes: Data) throws -> Data {
        guard let script = Bundle.module.url(forResource: "remove_background", withExtension: "py", subdirectory: "Portrait") else {
            throw Abort(.internalServerError)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input")
        let output = directory.appendingPathComponent("output.png")
        try bytes.write(to: input)
        let process = Process()
        let python = Environment.get("PLAYER_BACKGROUND_PYTHON") ?? "/usr/bin/python3"
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [script.path, input.path, output.path]
        process.standardOutput = FileHandle.nullDevice
        let diagnostics = directory.appendingPathComponent("stderr")
        try Data().write(to: diagnostics)
        let errorHandle = try FileHandle(forWritingTo: diagnostics)
        defer { try? errorHandle.close() }
        process.standardError = errorHandle
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + 30) == .success else {
            process.terminate()
            process.waitUntilExit()
            throw Abort(.gatewayTimeout)
        }
        guard process.terminationStatus == 0 else {
            // The worker distinguishes invalid portraits (exit 2) from interpreter
            // and model failures. Keep diagnostics in server logs only.
            let detail = (try? Data(contentsOf: diagnostics)).map { String(decoding: $0.suffix(2048), as: UTF8.self) } ?? ""
            let status: HTTPResponseStatus = process.terminationStatus == 2 ? .unprocessableEntity : .serviceUnavailable
            throw Abort(status, reason: "Portrait worker exited with status \(process.terminationStatus): \(detail)")
        }
        return try Data(contentsOf: output)
    }
}

private struct PlayerBackgroundRemoverKey: StorageKey {
    typealias Value = any PlayerBackgroundRemoving
}

extension Application {
    var playerBackgroundRemover: any PlayerBackgroundRemoving {
        get { storage[PlayerBackgroundRemoverKey.self] ?? LocalPlayerBackgroundRemover() }
        set { storage[PlayerBackgroundRemoverKey.self] = newValue }
    }
}
