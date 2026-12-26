import Foundation

/// Stored templates stay editable as fragments or complete HTML documents.
/// Apply the brand only at render time, including in the admin preview.
enum MailLayout {
    static func document(subject: String, html: String, action: String? = nil) -> String {
        let body: String
        let styles: String
        if let start = html.range(of: #"(?i)<body\b[^>]*>"#, options: .regularExpression),
           let end = html.range(of: "</body>", options: [.caseInsensitive, .backwards]),
           start.upperBound <= end.lowerBound {
            body = String(html[start.upperBound..<end.lowerBound])
            let css = try! NSRegularExpression(pattern: #"(?is)<style\b[^>]*>.*?</style>"#)
            styles = css.matches(in: html, range: NSRange(html.startIndex..<start.lowerBound, in: html))
                .compactMap { Range($0.range, in: html).map { String(html[$0]) } }.joined()
        } else {
            body = html
            styles = ""
        }
        let button = action.map {
            """
            <p style="margin:24px 0 0"><a style="display:inline-block;background:#ad1534;color:#fff;text-decoration:none;padding:12px 20px;border-radius:6px;font-weight:bold" href="\(EmailTemplateService.escape($0))">Details öffnen</a></p>
            """
        } ?? ""
        return """
        <!doctype html>
        <html lang="de"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(EmailTemplateService.escape(subject))</title>
        <style>a{color:#ad1534}h1,h2{font-size:21px;line-height:1.3}</style>\(styles)</head>
        <body style="margin:0;padding:0;background:#f2f4f7">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:20px 10px">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:600px;background:white;text-align:left;font-family:Arial,sans-serif;color:#182336">
        <tr><td style="background:#142139;border-bottom:4px solid #d52041;padding:18px 24px;color:white">
        <strong style="font-size:26px">ÖKFB</strong><br><span style="font-size:13px">Österreichischer Kleinfeld Fußball Bund</span></td></tr>
        <tr><td style="padding:16px 24px 24px;font-size:16px;line-height:1.55;overflow-wrap:anywhere">\(body)\(button)</td></tr>
        <tr><td style="padding:16px 24px;border-top:1px solid #dde2ea;font-size:13px;color:#526174">
        <a href="https://oekfb.eu" style="color:#526174">oekfb.eu</a> &nbsp;·&nbsp; <a href="mailto:office@oekfb.eu" style="color:#526174">office@oekfb.eu</a>
        </td></tr></table></td></tr></table></body></html>
        """
    }

    static func text(subject: String, body: String, action: String? = nil) -> String {
        let escaped = EmailTemplateService.escape(body).replacingOccurrences(of: "\n", with: "<br>")
        return document(subject: subject, html: "<p>\(escaped)</p>", action: action)
    }
}
