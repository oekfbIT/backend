/**
 * Exact parser for the JSON the Veo web app loads (written against real captures, Nov 2026):
 *   api/app/matches/<slug>/               match: title, start, duration, own_team_home_or_away
 *   api/app/matches/<slug>/periods/       halves: timeframe [startSec, endSec]
 *   api/app/matches/<slug>/videos/        renders: standard (1080p follow-cam) = the file we store
 *   api/mes/v2/<id>/match-events          all events: eventType, team Own|Opponent, videoTimeMs, playerJersey, assist
 *   api/app/matches/<slug>/highlights/    Veo's clips (goal, shot_on_goal) with their own mp4 + thumbnail
 */

const find = (captured, re) => captured.find((c) => re.test(c.url) && c.status < 300)?.body;

// Veo eventType → our type. Everything else (pass, possession, duel…) is dropped: too noisy for the site.
const EVENT_TYPES = {
  FootballGoal: "goal", FootballShot: "shot", FootballKickOff: "kickoff", FootballFoul: "foul",
  FootballCornerKick: "corner", FootballFreeKick: "free_kick", FootballPenalty: "penalty", FootballPenaltyKick: "penalty",
  FootballYellowCard: "yellow_card", FootballRedCard: "red_card", save: "save",
};
const HIGHLIGHT_TYPES = { goal: "goal", shot_on_goal: "shot", penalty: "penalty", save: "save" };

/**
 * @param captured  responses from captureMatch
 * @param score     optional real result { home, away } – used to decide which Veo side is home
 */
export function parseVeo(captured, score) {
  const match = find(captured, /\/api\/app\/matches\/[^/]+\/$/);
  const periods = (find(captured, /\/periods\/$/) || []).map((p, i) => ({ period: i + 1, start: p.timeframe?.[0], end: p.timeframe?.[1] }));
  const videos = find(captured, /\/videos\/$/) || [];
  const standard = videos.find((v) => v.render_type === "standard" && v.availability === "available") || videos.find((v) => v.mime_type === "video/mp4");
  const rawEvents = find(captured, /\/match-events/)?.events || [];
  const rawHighlights = find(captured, /\/highlights\//) || [];

  // Own/Opponent → home/away. Veo's own side comes from the camera owner and is often wrong for us,
  // so if the real score is known, pick the orientation whose goal count matches it.
  const ownIsHome = (match?.own_team_home_or_away || "home") === "home";
  let mapping = { Own: ownIsHome ? "home" : "away", Opponent: ownIsHome ? "away" : "home" };
  const goals = rawEvents.filter((e) => e.eventType === "FootballGoal");
  let orientationNote = "Seiten laut Veo (own = " + (ownIsHome ? "home" : "away") + ")";
  if (score && goals.length) {
    const count = (side) => goals.filter((g) => mapping[g.team] === side).length;
    const direct = count("home") === score.home && count("away") === score.away;
    const swapped = count("away") === score.home && count("home") === score.away;
    if (!direct && swapped) { mapping = { Own: mapping.Opponent, Opponent: mapping.Own }; orientationNote = "Seiten getauscht (Tore passen zum Ergebnis)"; }
    else if (direct) orientationNote = "Seiten passen zum Ergebnis";
    else orientationNote = `Tore laut Veo ${count("home")}:${count("away")}, Ergebnis ${score.home}:${score.away} – Seiten bitte prüfen`;
  }

  const events = rawEvents
    .filter((e) => EVENT_TYPES[e.eventType])
    .map((e) => ({
      veo_id: e.id,
      type: EVENT_TYPES[e.eventType],
      veo_type: e.eventType,
      period: e.periodId ?? null,
      video_second: e.videoTimeMs / 1000,
      veo_team: mapping[e.team] ?? null,
      jersey_number: /^\d+$/.test(e.playerJersey ?? "") ? Number(e.playerJersey) : null,
      ai_detected: true,
    }))
    .sort((a, b) => a.video_second - b.video_second);

  // Veo highlights: own video files. Link each to the event it shows (same type, inside its time window).
  const highlights = rawHighlights
    .filter((h) => HIGHLIGHT_TYPES[h.type] && h.videos?.[0]?.url)
    .map((h) => {
      const type = HIGHLIGHT_TYPES[h.type];
      const start = h.start, end = h.start + (h.duration || 25);
      const candidates = events.filter((e) => e.type === type && e.video_second >= start - 2 && e.video_second <= end + 2);
      const mid = start + (end - start) * 0.6;
      const event = candidates.sort((a, b) => Math.abs(a.video_second - mid) - Math.abs(b.video_second - mid))[0];
      return {
        veo_highlight_id: h.id, type, start_second: start, end_second: end,
        event_second: event?.video_second ?? mid, veo_event_id: event?.veo_id ?? null,
        video_url: h.videos[0].url, thumbnail_url: h.thumbnail || null,
      };
    })
    .sort((a, b) => a.start_second - b.start_second);

  // A goal clip without a goal event (e.g. a clip created by hand in Veo) would get no minute and so no
  // scorer: add a goal event for it, so the backend links it to the referee sheet like any other goal.
  const assocSide = { own: mapping.Own, opponent: mapping.Opponent };
  for (const h of highlights) {
    if (h.type !== "goal" || h.veo_event_id) continue;
    const raw = rawHighlights.find((x) => x.id === h.veo_highlight_id);
    const period = periods.find((p) => p.start != null && h.event_second >= p.start - 5 && (p.end == null || h.event_second <= p.end + 30))?.period ?? null;
    const id = `highlight-${h.veo_highlight_id}`;
    events.push({ veo_id: id, type: "goal", veo_type: "VeoHighlightGoal", period, video_second: h.event_second,
                  veo_team: assocSide[raw?.team_association] ?? null, jersey_number: null, ai_detected: !!raw?.is_ai_generated });
    h.veo_event_id = id;
  }
  events.sort((a, b) => a.video_second - b.video_second);

  // Team stats ("Stats" panel): analysis/stats has one block per side (own/opponent) for this match.
  // Stored as { key: [home, away] } using the same side mapping as the events. Includes per-half values.
  const stats = {};
  const assocToSide = { own: mapping.Own, opponent: mapping.Opponent };
  const blocks = captured.filter((c) => /\/analysis\/stats\//.test(c.url) && c.status < 300)
    .flatMap((c) => c.body?.items || []).filter((it) => it.match_id === match?.id && assocToSide[it.team_association]);
  const seen = new Set();
  for (const block of blocks) {
    if (seen.has(block.team_association)) continue; // the panel loads the same block several times
    seen.add(block.team_association);
    const idx = assocToSide[block.team_association] === "home" ? 0 : 1;
    for (const stat of block.stats || []) {
      const key = String(stat.type).replace(/^football_/, "").replace(/_total$/, "");
      const put = (k, v) => { stats[k] = stats[k] || [0, 0]; stats[k][idx] = Math.round(Number(v) || 0); };
      put(key, stat.value);
      for (const p of stat.periods || []) put(`${key}_h${p.period}`, p.value);
    }
  }

  // No stats block loaded → count the basic ones from the events (same keys, [home, away], per half).
  if (!Object.keys(stats).length && rawEvents.length) {
    const count = { goal: "FootballGoal", shots: "FootballShot", corner: "FootballCornerKick", free_kick: "FootballFreeKick",
                    foul: "FootballFoul", throw_in: "FootballThrowIn", goal_kick: "FootballGoalKick", save: "save" };
    for (const [key, type] of Object.entries(count)) {
      for (const suffix of ["", "_h1", "_h2"]) {
        const list = rawEvents.filter((e) => e.eventType === type && (!suffix || e.periodId === Number(suffix.slice(2))));
        stats[key + suffix] = [list.filter((e) => mapping[e.team] === "home").length, list.filter((e) => mapping[e.team] === "away").length];
      }
    }
    for (const suffix of ["", "_h1", "_h2"]) stats["attempts" + suffix] = [0, 1].map((i) => stats["goal" + suffix][i] + stats["shots" + suffix][i]);
  }

  return {
    matchId: match?.id ?? null,
    sides: mapping,
    stats,
    title: match?.title, recordedAt: match?.start ?? null, durationSeconds: match?.duration ?? null,
    periods, videoUrl: standard?.url ?? null, reelUrl: match?.reel_url ?? null,
    events, highlights, orientationNote,
  };
}
