import Vapor
import Fluent
import FluentMongoDriver
import MongoKitten
import Foundation

/// One place to define *what* is sent and *who* receives it.
enum MatchPushNotifier {

  // MARK: - Event catalog (single enum)

  enum Event: String, CaseIterable {
    // match events
    case goal
    case greenCard
    case redCard
    case yellowCard
    case yellowRedCard

    // game flow
    case gameStarted
    case halftime
    case secondHalfStarted
    case gameEnded
  }

  enum Phase {
    case start, halftime, secondHalf, finish

    private var fields: (status: GameStatus, date: FieldKey, timestamp: ReferenceWritableKeyPath<Match, Date?>, event: Event) {
      switch self {
      case .start: return (.first, Match.FieldKeys.firstHalfStartDate, \.firstHalfStartDate, .gameStarted)
      case .halftime: return (.halftime, Match.FieldKeys.firstHalfEndDate, \.firstHalfEndDate, .halftime)
      case .secondHalf: return (.second, Match.FieldKeys.secondHalfStartDate, \.secondHalfStartDate, .secondHalfStarted)
      case .finish: return (.completed, Match.FieldKeys.secondHalfEndDate, \.secondHalfEndDate, .gameEnded)
      }
    }

    /// One writer wins when two officials send the same transition at once.
    func apply(to match: Match, req: Request) async throws {
      let phase = fields
      // Older restarts left a submitted report attached to a live fixture.
      if [.pending, .first, .halftime, .second].contains(match.status), match.hasSubmittedReport {
        _ = try await RefereeReport.authorize(match, req: req)
        try await GoalEvents.withGoalWrites(on: req.db) { db in
          try await RefereeReport.clearForReset(match, on: db)
          try await match.save(on: db)
        }
      }
      if phase.status == .completed && [.submitted, .done].contains(match.status) { return }
      guard match.status != phase.status else { return }
      guard let mongo = req.db as? MongoDatabaseRepresentable else { throw Abort(.serviceUnavailable) }

      let time = Date()
      let filter: Document = ["_id": try match.requireID().uuidString, "status": match.status.rawValue]
      let update: Document = ["$set": ["status": phase.status.rawValue, phase.date.description: time] as Document]
      let reply = try await mongo.raw[Match.schema].findOneAndUpdate(where: filter, to: update).execute().get()
      guard reply.ok == 1 else { throw reply }
      guard reply.value != nil else {
        if try await Match.find(match.requireID(), on: req.db)?.status == phase.status { return }
        throw Abort(.conflict, reason: "Der Spielstatus wurde zwischenzeitlich geändert.")
      }
      match.status = phase.status
      match[keyPath: phase.timestamp] = time
      MatchPushNotifier.fire(phase.event, match: match, req: req)
    }
  }

  struct Preview {
    let title: String
    let body: String
    let reason: String
    let type: PushType
    let path: String
    let extraData: [String: String]

    /// Convenient for logging / UI previews
    var debugLine: String { "[\(reason)] \(title) — \(body) → \(path)" }
  }

  // MARK: - Public API (one-liner friendly)

  static func fire(_ event: Event, match: Match, req: Request, extra: [String: String] = [:]) {
    guard let matchId = match.id else { return }
    let preview = buildPreview(event, match: match, extra: extra)
    let homeId = match.$homeTeam.id
    let awayId = match.$awayTeam.id
    let seasonId = match.$season.id
    let homeName = match.homeBlanket?.name
    let awayName = match.awayBlanket?.name
    let matchFollowIsEligible = match.acceptsMatchFollows || event == .gameEnded
    let playerIds: [UUID]
    switch event {
    case .gameStarted, .halftime, .secondHalfStarted, .gameEnded:
      playerIds = (match.homeBlanket?.players ?? []).map(\.id) + (match.awayBlanket?.players ?? []).map(\.id)
    default:
      playerIds = [extra["playerId"], extra["assistPlayerId"]].compactMap { $0.flatMap(UUID.init(uuidString:)) }
    }

    var data = preview.extraData.merging(extra) { _, value in value }
    data["type"] = preview.type.rawValue
    data["path"] = preview.path
    data["matchId"] = matchId.uuidString
    data["homeTeamId"] = homeId.uuidString
    data["awayTeamId"] = awayId.uuidString
    data["reason"] = preview.reason
    let payload = data

    _ = req.eventLoop.makeFutureWithTask {
      do {
        let leagueId: UUID?
        if let seasonId { leagueId = try await Season.find(seasonId, on: req.db)?.$league.id }
        else { leagueId = nil }
        let followers = try await followerIDs(
          matchId: matchFollowIsEligible ? matchId : nil, teamIds: [homeId, awayId],
          leagueId: leagueId, playerIds: playerIds, on: req.db
        )
        guard !followers.isEmpty else { return }
        var body = preview.body
        if let homeName, let awayName, !homeName.isEmpty, !awayName.isEmpty {
          let fixture = "\(homeName) – \(awayName)"
          body = body.isEmpty ? fixture : "\(fixture) · \(body)"
        }
        let tokens = try await NotificationStream.recipients([], followers: followers, title: preview.title, body: body, data: payload, req: req)
        guard !tokens.isEmpty else { return }
        let result = try await ExpoPushService.send(
          to: Array(tokens), title: preview.title, body: body, data: payload, req: req
        )
        if result.failedCount > 0 {
          req.logger.warning("[push] Expo rejected \(result.failedCount) match notification tickets")
        }
      } catch {
        req.logger.warning("[push] Match notification failed: \(error)")
      }
    }
  }

  static func fire(_ event: MatchEvent, match: Match, req: Request) {
    guard let kind = Event(rawValue: event.type.rawValue) else { return }
    var data = ["minute": String(event.minute)]
    data["playerName"] = event.name
    data["playerNumber"] = event.number
    data["playerId"] = event.$player.id?.uuidString
    data["teamSide"] = event.assign?.rawValue
    data["eventId"] = event.id?.uuidString
    fire(kind, match: match, req: req, extra: data)
  }

  /// For admin screens / debugging: show what the push would look like.
  static func preview(
    _ event: Event,
    match: Match,
    extra: [String: String] = [:]
  ) -> Preview {
    buildPreview(event, match: match, extra: extra)
  }

  // MARK: - Templates

  private static func buildPreview(_ event: Event, match: Match, extra: [String: String]) -> Preview {
    let matchIdString = match.id?.uuidString ?? "unknown"
    let path = "/match/\(matchIdString)"

    let scoreText = "\(match.score.home):\(match.score.away)"

    let minute = extra["minute"]
    let playerName = extra["playerName"] ?? extra["name"]
    let playerNumber = extra["playerNumber"] ?? extra["number"]
    let side = extra["teamSide"]

    func formatPlayerLine() -> String {
      if let n = playerName, !n.isEmpty {
        if let num = playerNumber, !num.isEmpty { return "\(n) (\(num))" }
        return n
      }
      return "Torschütze unbekannt"
    }

    func formatMinute() -> String {
      if let m = minute, !m.isEmpty { return "\(m)′" }
      return ""
    }

    func formatTeamPrefix() -> String {
      switch side?.lowercased() {
      case "home": return "HEIM · "
      case "away": return "GAST · "
      default: return ""
      }
    }

    switch event {
    case .goal:
      return Preview(
        title: "\(formatTeamPrefix())TOR · \(scoreText)",
        body: "\(formatPlayerLine())\(formatMinute().isEmpty ? "" : " · \(formatMinute())")",
        reason: "goal",
        type: .followMatchUpdated,
        path: path,
        extraData: [:]
      )

    case .greenCard:
      return Preview(
        title: "\(formatTeamPrefix())GRÜNE KARTE · \(scoreText)",
        body: [playerName, formatMinute()].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
        reason: "greenCard",
        type: .followMatchUpdated,
        path: path,
        extraData: [:]
      )

    case .redCard:
      return Preview(
        title: "\(formatTeamPrefix())ROTE KARTE · \(scoreText)",
        body: "\(playerName?.isEmpty == false ? formatPlayerLine() : "Spieler unbekannt")\(formatMinute().isEmpty ? "" : " · \(formatMinute())")",
        reason: "redCard",
        type: .followMatchUpdated,
        path: path,
        extraData: [:]
      )

    case .yellowCard:
      return Preview(
        title: "\(formatTeamPrefix())GELBE KARTE · \(scoreText)",
        body: "\(playerName?.isEmpty == false ? formatPlayerLine() : "Spieler unbekannt")\(formatMinute().isEmpty ? "" : " · \(formatMinute())")",
        reason: "yellowCard",
        type: .followMatchUpdated,
        path: path,
        extraData: [:]
      )

    case .yellowRedCard:
      return Preview(
        title: "\(formatTeamPrefix())GELB-ROT · \(scoreText)",
        body: "\(playerName?.isEmpty == false ? formatPlayerLine() : "Spieler unbekannt")\(formatMinute().isEmpty ? "" : " · \(formatMinute())")",
        reason: "yellowRedCard",
        type: .followMatchUpdated,
        path: path,
        extraData: [:]
      )

    case .gameStarted:
      return Preview(
        title: "ANPFIFF · \(scoreText)",
        body: "Das Spiel hat begonnen.",
        reason: "gameStarted",
        type: .followMatchUpdated,
        path: path,
        extraData: [:]
      )

    case .halftime:
      return Preview(
        title: "HALBZEIT · \(scoreText)",
        body: "Zwischenstand zur Pause.",
        reason: "halftime",
        type: .followMatchUpdated,
        path: path,
        extraData: [:]
      )

    case .secondHalfStarted:
      return Preview(
        title: "2. HALBZEIT · \(scoreText)",
        body: "Weiter geht’s!",
        reason: "secondHalfStarted",
        type: .followMatchUpdated,
        path: path,
        extraData: [:]
      )

    case .gameEnded:
      return Preview(
        title: "ABPFIFF · \(scoreText)",
        body: "Endstand.",
        reason: "gameEnded",
        type: .followMatchUpdated,
        path: path,
        extraData: [:]
      )
    }
  }

  // MARK: - Recipient resolution

  static func recipientTokens(
    matchId: UUID?, teamIds: [UUID], leagueId: UUID?, playerIds: [UUID], on db: Database
  ) async throws -> [String] {
    let owners = try await followerIDs(matchId: matchId, teamIds: teamIds, leagueId: leagueId, playerIds: playerIds, on: db)
    return try await deviceTokens(Array(owners), on: db)
  }

  static func followerIDs(
    matchId: UUID?, teamIds: [UUID], leagueId: UUID?, playerIds: [UUID], on db: Database
  ) async throws -> Set<String> {
    var targets: [(FollowTargetType, [UUID])] = [(.team, teamIds)]
    if let matchId { targets.append((.match, [matchId])) }
    if let leagueId { targets.append((.league, [leagueId])) }
    if !playerIds.isEmpty { targets.append((.player, Array(Set(playerIds)))) }

    let follows = try await FollowSubscription.query(on: db)
      .filter(\.$isActive == true)
      .group(.or) { group in
        for (type, ids) in targets {
          group.group(.and) { $0.filter(\.$targetType == type).filter(\.$targetId ~~ ids) }
        }
      }
      .all()
    return Set(follows.map(\.guestId))
  }

  static func deviceTokens(_ owners: [String], on db: Database) async throws -> [String] {
    guard !owners.isEmpty else { return [] }
    let devices = try await FollowPushDevice.query(on: db).filter(\.$owner ~~ owners).all()
    let sessionIds = Array(Set(devices.compactMap(\.sessionID)))
    let validSessions: Set<UUID>
    if sessionIds.isEmpty {
      validSessions = []
    } else {
      validSessions = Set(try await Token.query(on: db).filter(\.$id ~~ sessionIds).all()
        .filter(\.isValid).compactMap(\.id))
    }
    return Array(Set(devices.compactMap { device in
      if let session = device.sessionID {
        return validSessions.contains(session) ? device.expoToken : nil
      }
      return device.owner.hasPrefix("guest:") ? device.expoToken : nil
    }))
  }
}
