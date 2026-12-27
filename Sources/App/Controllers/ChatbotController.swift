import Vapor
import Foundation

struct ChatbotController: RouteCollection {
    struct Question: Content {
        let q: String
        let lang: String?
        let guide: String?
        let step: Int?
    }
    struct Reply: Content {
        var answer: String
        var guide: String?
        var title: String?
        var step: Int?
        var suggestions: [String] = []
    }
    struct Guide {
        let id: String
        let title: String
        let intro: String
        let steps: [String]
        let words: Set<String>
    }

    static func words(_ text: String) -> [String] {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "de_AT"))
            .split { !$0.isLetter }.map(String.init)
    }

    static func load(_ file: String) throws -> [Guide] {
        try String(contentsOfFile: file, encoding: .utf8).components(separatedBy: "\n## [").dropFirst().compactMap { block in
            let parts = block.replacingOccurrences(of: "**", with: "").components(separatedBy: "\n### ")
            let header = parts[0].components(separatedBy: "](/help/")
            guard header.count == 2, let end = header[1].firstIndex(of: ")"), parts.count > 1 else { return nil }
            let intro = header[1].components(separatedBy: "\n\n").dropFirst(2).joined(separator: "\n")
            return Guide(id: String(header[1][..<end]), title: header[0], intro: intro,
                         steps: parts.dropFirst().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                         words: Set(words(block)))
        }
    }

    func boot(routes: RoutesBuilder) throws {
        let root = DirectoryConfiguration.detect().resourcesDirectory + "AssistantKnowledge/guides/"
        let de = try Self.load(root + "de.md")
        let en = try Self.load(root + "en.md")
        let summaries = GuideSummaries()
        let chat = routes.grouped("app", "chatbot").grouped(Token.authenticator(), ProtectedResponseMiddleware())
        chat.get("role") { req -> [String:String] in
            let type = req.auth.get(User.self)?.type
            return ["role": type == .player ? "player" : type == .team ? "team" : "guest"]
        }
        chat.on(.POST, "message", body: .collect(maxSize: "4kb")) { req async throws -> Reply in
            let input = try req.content.decode(Question.self)
            guard (1...500).contains(input.q.trimmingCharacters(in: .whitespacesAndNewlines).count) else { throw Abort(.badRequest) }
            let english = input.lang == "en"
            let guides = english ? en : de
            var reply = Self.resolve(input, guides, team: req.auth.get(User.self)?.type == .team)
            if req.application.environment != .testing, reply.step == 0, let guide = guides.first(where: { $0.id == reply.guide }),
               let summary = await summaries.explain(guide, english: english, client: req.client) {
                reply.answer = summary + "\n\n" + guide.steps[0]
            }
            return reply
        }
    }

    static func resolve(_ input: Question, _ guides: [Guide], team: Bool) -> Reply {
        let en = input.lang == "en"
        let tokens = words(input.q)
        let q = tokens.joined(separator: " ")
        func has(_ terms: String...) -> Bool { terms.contains { q.contains($0) } }
        let code = "aktivierungscode-anfordern"
        let recovery = "spielerkonto-wiederherstellen"
        let previous = guides.first { $0.id == input.guide }
        var id: String?
        var index = 0
        if input.guide == "email-check", ["ja","yes","nein","no"].contains(q) {
            id = ["ja","yes"].contains(q) ? code : recovery
        } else if let last = previous, ["weiter","next","und dann","and then","was dann","what next","wie geht es weiter","wie gehts weiter","what do i do next","was jetzt","nachster schritt"].contains(q) {
            id = last.id
            index = min(max(0, min(input.step ?? 0, last.steps.count)) + 1, last.steps.count - 1)
        } else if has("keine e mail","kein zugang","keinen zugang","kein mail","kein zugriff","keinen zugriff","kein e mail","kein email","no email","lost access","cannot access","alte adresse","no access","e mail zugriff") {
            id = recovery
        } else if has("einladung","invited","invitation") && !has("code") {
            id = "spielerkonto-aktivieren"
        } else if has("code","spieler id","player id","aktivier","activation","spielerid","nicht anmelden","log in","anmelden als spieler") {
            return Reply(answer: en ? "Can you still read messages at your registered email address? Please don't enter the address." : "Kannst du deine hinterlegten E-Mails noch lesen? Bitte gib die Adresse hier nicht ein.", guide: "email-check", suggestions: en ? ["Yes","No"] : ["Ja","Nein"])
        } else if has("sperr","suspension","suspended","gesperrt") { id = "sperren-pruefen" }
        else if has("strafse","stellungnahme","disciplin","hearing","verfahren","mitteilung","statement") { id = "stellungnahme-strafsenat" }
        else if has("transferfenster","transfer window") { id = "transferfenster-pruefen" }
        else if has("transfer","wechsel","switch team","change team") { id = team ? "app-transfer-beantragen" : "mannschaft-wechseln" }
        else if has("aufstellung","lineup","line up","blankett") { id = "app-aufstellung-erstellen" }
        else if has("einladen","invite a player","spieler anmelden","register a player") { id = "spieler-anmelden" }
        else if has("team login","teamlogin","team sign in","als team einloggen") { id = "team-login" }
        else if has("verlegen","tauschen","reschedule") { id = "spiel-verlegen-oder-tauschen" }
        else if has("absagen","cancel a match") { id = "spiel-absagen" }
        else if has("team finden","mannschaft finden","ohne team","find a team","without a team","suche ein team") { id = "spielerpool-und-bewerbungen" }
        else if has("team grunden","mannschaft grunden","start a team","create a team") { id = "mannschaft-gruenden" }
        else if has("spielerpool","player pool") { id = "spielerpool-und-bewerbungen" }
        else if has("mannschaft anmelden","team anmelden","register a team") { id = "mannschaftsanfrage" }
        else if has("regeln","regelwerk","rules","rulebook") { id = "regelwerk-lesen" }
        else if has("saisonkosten","gebuhr","kosten","fees","costs") { id = "saisonkosten-planen" }
        else if has("spielplan","fixtures","schedule") { id = "app-spiele-verfolgen" }
        else {
            let ignore = Set(words("kann habe brauche mein meine diese einer einen nicht noch finde komme geht hilfe helfen bitte what does where help need with have find team spieler player"))
            let terms = Set(tokens.filter { $0.count >= 4 }).subtracting(ignore)
            let ranked = guides.map { g in (g.id, terms.intersection(g.words).count + 3 * terms.intersection(words(g.title)).count) }
            if let best = ranked.max(by: { $0.1 < $1.1 }), best.1 >= 2 { id = best.0 }
        }
        guard let g = guides.first(where: { $0.id == id }) else {
            return Reply(answer: en ? "I can explain ÖKFB guides only. Where are you stuck? For personal decisions contact the administration." : "Ich erkläre ÖKFB-Anleitungen. Wo kommst du nicht weiter? Bei persönlichen Entscheidungen hilft die Verwaltung.", suggestions: en ? ["Missing code","Find a team","Transfer","Disciplinary notice"] : ["Code fehlt","Team finden","Transfer","Strafsenat"])
        }
        let more = index + 1 < g.steps.count
        return Reply(answer: (index == 0 ? g.intro + "\n\n" : "") + g.steps[index], guide: g.id, title: g.title, step: index,
                     suggestions: more ? [en ? "Next" : "Weiter"] : [])
    }
}

// One cached explanation per published guide and language. Never send the request or account data.
private actor GuideSummaries {
    private var cache = [String:String]()
    private var tried = [String:Date]()
    private var active = 0
    private struct Result: Decodable {
        struct Item: Decodable {
            struct Part: Decodable { let text: String? }
            let content: [Part]?
        }
        let output: [Item]
    }
    func explain(_ guide: ChatbotController.Guide, english: Bool, client: Client) async -> String? {
        let id = (english ? "en" : "de") + guide.id
        if let saved = cache[id] { return saved }
        guard active < 3, (tried[id] ?? .distantPast).timeIntervalSinceNow < -3600,
              Environment.get("CHATBOT_AI_ENABLED") != "false",
              let key = Environment.get("OPENAI_API_KEY"), !key.isEmpty else { return nil }
        tried[id] = Date()
        active += 1
        defer { active -= 1 }
        do {
            let body: [String:Any] = [
                "model": Environment.get("CHATBOT_MODEL") ?? "gpt-6-luna", "store": false,
                "max_output_tokens": 180, "reasoning": ["effort":"none"],
                "instructions": "Explain the purpose of this public ÖKFB guide in one plain sentence in " + (english ? "English" : "German (du)") + ". No case decisions, numbers, links, requests for data or claims about a specific user. Only use the provided facts.",
                "input": guide.title + "\n" + guide.intro + "\n" + guide.steps[0]
            ]
            var request = ClientRequest(method: .POST, url: "https://api.openai.com/v1/responses")
            request.headers.bearerAuthorization = .init(token: key)
            request.headers.contentType = .json
            request.body = ByteBuffer(data: try JSONSerialization.data(withJSONObject: body))
            let response = try await client.send(request).get()
            guard response.status == .ok, let bytes = response.body,
                  let value = try JSONDecoder().decode(Result.self, from: Data(bytes.readableBytesView)).output.compactMap({$0.content?.first?.text}).first,
                  (10...300).contains(value.count), !value.contains("http"), !value.contains("@"), !value.contains(where: { $0.isNumber }) else { return nil }
            cache[id] = value
            return value
        } catch { return nil }
    }
}
