import XCTest
@testable import App

final class NotificationTests: XCTestCase {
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
