import Vapor

// Public static hints only. Matching happens on the device, including follow-ups.
struct HelpTopic: Content {
    let id: String
    let terms: [String]

    static let catalog = [
        HelpTopic(id: "spielerkonto-wiederherstellen", terms: ["kein email", "keinen zugriff", "kein zugriff", "no email", "lost access", "cannot access", "alte email", "falsche email"]),
        HelpTopic(id: "team-login", terms: ["team login", "teamlogin", "team sign in", "als team"]),
        HelpTopic(id: "spielerkonto-aktivieren", terms: ["eingeladen", "einladung", "invite", "invitation"]),
        HelpTopic(id: "aktivierungscode-anfordern", terms: ["code", "aktivierung", "activation", "spieler id", "spielerid", "player id", "zugang", "konto", "account", "profil", "login"]),
        HelpTopic(id: "spielerpool-und-bewerbungen", terms: ["ohne team", "without a team", "find a team", "team finden", "spielerpool", "mannschaft finden"]),
        HelpTopic(id: "mannschaft-gruenden", terms: ["team grunden", "mannschaft grunden", "start a team", "create a team"])
    ]
}
