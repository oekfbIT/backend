import Vapor

/// One public snapshot per fixture, published alongside its parent news article.
struct IndividualReport: Content {
    let id: UUID
    let season: UUID
    let round: Int
    let home: UUID
    let away: UUID
    let score: String
    let title: String
    let text: String

    func matches(_ match: Match) -> Bool {
        [.completed, .submitted, .done].contains(match.status) && match.id == id &&
        match.$season.id == season && match.details.gameday == round &&
        match.$homeTeam.id == home && match.$awayTeam.id == away && match.score.displayText == score
    }

    static func write(match: Match, facts: [CommentaryFact], home: String, away: String,
                      impact: [String], variant: Int) -> IndividualReport? {
        guard let id = match.id, let season = match.$season.id,
              [.completed, .submitted, .done].contains(match.status) else { return nil }
        let local = facts.filter { $0.group == "match.\(id)" }
        func lines(_ prefix: String) -> [String] {
            local.filter { $0.id.hasPrefix(prefix + ".") }.map(\.text)
        }
        guard let result = lines("result").first else { return nil }
        let arcs = lines("arc")
        // Arc sentences describe alternative readings of the same sequence. Use only one.
        let arc = arcs.isEmpty ? [] : [arcs[variant % arcs.count]]
        let scorer = lines("scorer")
        let h = match.score.home, a = match.score.away
        let winner = h > a ? home : away, loser = h > a ? away : home
        let score = "\(max(h,a)):\(min(h,a))"
        let lead: String
        switch (h, a) {
        case (0,0): lead = "Kein Tor zwischen \(home) und \(away). Beide nehmen einen Punkt mit."
        case _ where h == a: lead = "\(home) und \(away) trennen sich \(score)."
        case _ where min(h,a) == 0: lead = "\(winner) blieb gegen \(loser) ohne Gegentor und gewann \(score)."
        case _ where abs(h-a) == 1: lead = "Ein Treffer machte den Unterschied. \(winner) gewann \(score) gegen \(loser)."
        case _ where h+a >= 10: lead = "\(h+a) Tore fielen zwischen \(home) und \(away). \(winner) setzte sich \(score) durch."
        case _ where a > h: lead = "\(away) holte mit dem \(score) gegen \(home) drei Punkte."
        default: lead = result
        }
        let opening: [String]
        if !arc.isEmpty && variant % 3 == 0 {
            opening = arc + [result] + scorer
        } else if !scorer.isEmpty && variant % 3 == 1 {
            opening = scorer + [result] + arc
        } else {
            opening = [lead] + arc + scorer
        }
        let cards = lines("card") + lines("yellow")
        let paragraphs = [opening, cards, impact].filter { !$0.isEmpty }.map { $0.joined(separator: " ") }
        return .init(id: id, season: season, round: match.details.gameday, home: match.$homeTeam.id,
                     away: match.$awayTeam.id, score: match.score.displayText,
                     title: "\(home) – \(away) \(match.score.displayText)", text: paragraphs.joined(separator: "\n\n"))
    }
}
