import MongoKitten
import XCTest
@testable import App

final class NotificationTests: XCTestCase {
    func testStoredNotificationPreservesRouteAndPreferences() throws {
        let item = NotificationStream.Entry(id: "a", at: 123.5, title: "Test", body: "Body",
                                            data: ["matchId": "123", "type": "follow.match.updated"])
        let document: Document = ["items": [try BSONEncoder().encode(item)], "muted": ["matches"], "seen": 123.0]
        let state = try BSONDecoder().decode(NotificationStream.State.self, from: document)
        XCTAssertEqual(state.items?.first?.data["matchId"], "123")
        XCTAssertEqual(state.muted, ["matches"])
        XCTAssertEqual(state.seen, 123)
    }

    func testStreamCategories() {
        for (category, types) in [
            "messages": ["team-chat.message", "conversation.message", "fixture.issue"],
            "matches": ["follow.match.updated", "match.assignment", "match.highlights", "postpone.request.created"],
            "team": ["transfer.request", "recruiting.application", "player.eligibility", "squad.updated"],
            "discipline": ["player.discipline", "discipline.case"],
            "finance": ["finance.updated", "player.payment"],
            "news": ["news.open", "story", "broadcast"]
        ] {
            for type in types { XCTAssertEqual(NotificationStream.category(type), category, type) }
        }
    }

    func testHighlightTagsUseStableEventAndMatchSide() {
        let home = UUID(), away = UUID(), player = UUID(), recording = UUID()
        let match = Match(id: UUID(), details: MatchDetails(gameday: 1), homeTeamId: home, awayTeamId: away,
                          homeBlanket: nil, awayBlanket: nil, score: Score(home: 0, away: 0), status: .completed)
        func clip(_ id: String) -> MatchClip {
            let item = MatchClip()
            item.id = UUID()
            item.matchID = match.id!
            item.veoRecordingID = recording
            item.videoURL = "https://example.org/clip.mp4"
            item.veoEventID = id
            item.team = .away
            item.playerID = player
            return item
        }
        let missing = clip("missing"), untagged = clip("untagged")
        missing.videoURL = nil
        untagged.playerID = nil
        let tags = ContentNotice.tags([clip("a"), clip("a"), clip("b"), missing, untagged], match: match)
        XCTAssertEqual(tags.count, 2)
        XCTAssertTrue(tags.allSatisfy { $0.player == player && $0.team == away })
    }

    func testPrivateDevicesMustMatchOwnerAndLiveSession() throws {
        let owner = UUID(), other = UUID()
        func session(_ id: UUID, expired: Bool = false) -> Token {
            Token(id: UUID(), userId: id, token: "test", source: .login, expiresAt: expired ? .distantPast : .distantFuture)
        }
        let current = session(owner), stale = session(owner, expired: true), foreign = session(other)
        let devices: [TeamChat.PushDevice] = [
            .init(token: "active", user: owner, session: current.id!),
            .init(token: "active", user: owner, session: current.id!),
            .init(token: "logged-out", user: owner, session: UUID()),
            .init(token: "expired", user: owner, session: stale.id!),
            .init(token: "switched", user: owner, session: foreign.id!),
            .init(token: "other", user: other, session: foreign.id!)
        ]
        XCTAssertEqual(AccountNotice.activeTokens(devices: devices, sessions: [current, stale, foreign], owners: [owner]), ["active"])
    }

    func testScheduleChangesIgnoreOrdinaryEdits() {
        let before = MatchDetails(gameday: 2, date: Date(), stadium: UUID(), location: "Wien")
        var after = before
        after.videoURL = "video"
        XCTAssertNil(FixtureNotice.change(from: before, to: after))
        after.location = "Linz"
        XCTAssertEqual(FixtureNotice.change(from: before, to: after), "Spielort geändert")
        after.date = nil
        XCTAssertEqual(FixtureNotice.change(from: before, to: after), "Spielzeit und Spielort geändert")
    }

    func testBrandedDocumentPreservesStylesLinksAndEscapesText() {
        let document = MailLayout.document(subject: "<test>", html:
            "<HTML><HEAD><style>.btn{color:red}</style></HEAD><BODY class='mail'><a href='https://example.com'>Test</a></BODY></HTML>")
        XCTAssertTrue(document.contains("<title>&lt;test&gt;</title>"))
        XCTAssertTrue(document.contains(".btn{color:red}"))
        XCTAssertTrue(document.contains("href='https://example.com'"))
        XCTAssertEqual(document.lowercased().components(separatedBy: "<body").count, 2)
        let text = MailLayout.text(subject: "Test", body: "<b>\n&", action: "oekfbapp:///test?a=1&b=2")
        XCTAssertTrue(text.contains("&lt;b&gt;<br>&amp;"))
        XCTAssertTrue(text.contains("href=\"oekfbapp:///test?a=1&amp;b=2\""))
        XCTAssertTrue(text.contains("ÖKFB"))
    }

    func testNoOfficeCopyForPersonalActionsOrPasswords() {
        for key in ["password", "actionUrl", "statusUrl", "uploadUrl", "verificationUrl"] {
            XCTAssertFalse(EmailController.allowsOfficeCopy([key: "personal"]))
        }
    }
}
