import Vapor
import Fluent
import MongoKitten

extension Tickets {
    @Sendable static func render(_ req: Request) async throws -> Response {
        let link = base + (try req.parameters.require("link", as: UUID.self)).uuidString
        let format = try req.parameters.require("format")
        let types = ["view":"text/html; charset=utf-8", "pdf":"application/pdf", "apple":"application/vnd.apple.pkpass", "google":"text/html"]
        guard let mime = types[format],
              let row = try await DisciplineService(db: req.db).collection(table).findOne(["people.link":link, "state":"issued"], as: Order.self).get(),
              let person = row.active.first(where: { $0.link == link }), let id = UUID(uuidString: row.event),
              let event = try await PeopleEvent.find(id, on: req.db) else { throw Abort(.notFound) }
        let date = DateFormatter()
        date.locale = Locale(identifier: "de_AT")
        date.timeZone = TimeZone(identifier: "Europe/Vienna")
        date.dateFormat = "dd.MM.yyyy · HH:mm"
        let data = try JSONEncoder().encode(["title":event.title ?? "ÖKFB", "location":event.location ?? "–",
            "date":event.startDate.map(date.string) ?? "–", "type":row.offer.name, "name":person.name,
            "code":person.code, "link":link])
        let output = try await req.application.threadPool.runIfActive(eventLoop: req.eventLoop) {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: Environment.get("TICKET_PYTHON") ?? "/opt/portrait-venv/bin/python")
            guard let script = Bundle.module.url(forResource: "render", withExtension: "py", subdirectory: "Tickets") else { throw Abort(.serviceUnavailable) }
            process.arguments = [script.path, format]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            input.fileHandleForWriting.write(data)
            input.fileHandleForWriting.closeFile()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Abort(.serviceUnavailable) }
            return bytes
        }.get()
        if format == "google" { return req.redirect(to: String(decoding: output, as: UTF8.self)) }
        let response = Response(status: .ok, body: .init(data: output))
        response.headers.replaceOrAdd(name: .contentType, value: mime)
        if format == "pdf" { response.headers.replaceOrAdd(name: "Content-Disposition", value: "attachment; filename=ticket.pdf") }
        return response
    }
}
