import Vapor

enum PostponePushNotifier {
    static func notify(_ request: PostponeRequest, req: Request) async {
        let target: UUID?
        let type: PushType
        let title: String
        let body: String
        switch request.response {
        case nil:
            target = request.requestee.id
            type = .postponeRequestCreated
            title = "Neuer Spielverlegungsantrag"
            body = "\(request.requester.teamName) bittet um eine Spielverlegung."
        case true:
            target = request.requester.id
            type = .postponeRequestApproved
            title = "Spielverlegung genehmigt"
            body = "\(request.requestee.teamName) hat euren Antrag genehmigt."
        case false:
            target = request.requester.id
            type = .postponeRequestDenied
            title = "Spielverlegung abgelehnt"
            body = "\(request.requestee.teamName) hat euren Antrag abgelehnt."
        }
        guard let target, let id = request.id else { return }
        await AccountNotice.send(AccountNotice.team(target, req: req), title: title, body: body,
            type: type.rawValue, path: "/management/team/postpone-requests?teamId=\(target)&requestId=\(id)",
            fields: ["teamId": target.uuidString, "requestId": id.uuidString, "matchId": request.$match.id.uuidString,
                     "requesterTeamId": request.requester.id?.uuidString ?? "",
                     "requesteeTeamId": request.requestee.id?.uuidString ?? ""], req: req)
    }
}
