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
        let credentials = [
            "apple": ["PASS_CERT", "PASS_KEY", "PASS_WWDR", "PASS_TEAM", "PASS_ID"],
            "google": ["WALLET_ACCOUNT", "WALLET_CLASS", "WALLET_LOGO"]
        ]
        if let keys = credentials[format], keys.contains(where: { (Environment.get($0) ?? "").isEmpty }) {
            let provider = format == "apple" ? "Apple Wallet" : "Google Wallet"
            let html = """
            <!doctype html><html lang="de"><meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="robots" content="noindex"><meta name="referrer" content="no-referrer">
            <title>ÖKFB Ticket</title>
            <style>body{background:#121215;color:white;font:16px/1.5 system-ui;max-width:380px;margin:12vh auto;padding:24px}
            a{display:block;color:white;text-align:center;padding:14px}a:first-of-type{background:#d70737;border-radius:12px}</style>
            <h2>\(provider) ist derzeit nicht verfügbar.</h2>
            <p>Du kannst dein Ticket als PDF speichern oder den QR-Code online öffnen.</p>
            <a href="pdf" download>PDF herunterladen</a><a href="view">Ticket öffnen</a></html>
            """
            return Response(status: .ok, headers: ["Content-Type": "text/html; charset=utf-8"], body: .init(string: html))
        }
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
