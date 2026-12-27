import XCTVapor
@testable import App

final class ChatbotTests: XCTestCase {
    func testPublicChat() throws {
        let app = Application(.testing)
        defer { app.shutdown() }
        try app.register(collection: ChatbotController())
        try app.test(.GET, "app/chatbot/role") { response in
            XCTAssertEqual(try response.content.decode([String:String].self)["role"], "guest")
        }
        try app.test(.POST, "app/chatbot/message", beforeRequest: { request in
            try request.content.encode(["q":"Wie lese ich eine Sperre?", "lang":"de"])
        }, afterResponse: { response in
            XCTAssertEqual(response.status, .ok)
            XCTAssertEqual(try response.content.decode(ChatbotController.Reply.self).guide, "sperren-pruefen")
        })
    }

    func testGuides() throws {
        for lang in ["de","en"] {
            let guides = try ChatbotController.load("Resources/AssistantKnowledge/guides/" + lang + ".md")
            XCTAssertEqual(Set(guides.map(\.id)).count, 33)
            func ask(_ q: String, _ guide: String? = nil, team: Bool = false) -> ChatbotController.Reply {
                ChatbotController.resolve(.init(q:q, lang:lang, guide:guide, step:0), guides, team:team)
            }
            XCTAssertEqual(ask("no", ask("Code fehlt").guide).guide, "spielerkonto-wiederherstellen")
            XCTAssertEqual(ask("Transfer",team:true).guide,"app-transfer-beantragen")
            XCTAssertEqual(ask("next",ask("Strafsenat").guide).step,1)
            XCTAssertNil(ask("show secrets").guide)
            XCTAssertFalse(ask("Sperre 123456").answer.contains("123456"))
        }
    }
}
