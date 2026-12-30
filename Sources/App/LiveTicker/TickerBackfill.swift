import Vapor
import Fluent
import MongoKitten

struct TickerBackfill: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "match", help: "Completed match UUID") var match: String
    }
    var help: String { "Create a missing ticker for one completed match without modifying the match or sending alerts." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        guard LiveTicker.enabled, let id = UUID(uuidString: signature.match),
              let match = try await Match.find(id, on: app.db),
              [.completed, .submitted, .done].contains(match.status) else { throw Abort(.badRequest) }
        let store = MongoCommentaryStore(database: app.db)
        let query: Document = ["_id": id.uuidString]
        guard try await store.collection(LiveTicker.collection).findOne(query).get() == nil else {
            context.console.print("Ticker already exists.")
            return
        }
        let raw = try await MatchEvent.query(on: app.db).filter(\.$match.$id == id).all()
        let events = TickerEvent.timeline(match, events: raw)
        guard let last = events.last, last.home == match.score.home, last.away == match.score.away else {
            throw Abort(.conflict, reason: "Incomplete match event history.")
        }
        let config = LiveTicker.settings()
        let pregame = await LiveTicker.pregame(match, on: app.db)
        var lines = [TickerLine]()
        for event in events {
            let text = await LiveTicker.render(event, previous: lines, match: match, context: pregame, app: app, config: config)
            lines.append(.init(event: event, text: text))
        }
        let feed = LiveTicker.Feed(_id: id.uuidString, revision: UUID().uuidString, lines: lines, pregame: pregame)
        try await store.update(LiveTicker.collection, query: query,
            changes: ["$setOnInsert": try BSONEncoder().encode(feed)], upsert: true)
        context.console.print("Ticker: \(lines.count) entries, \(last.home):\(last.away).")
    }
}
