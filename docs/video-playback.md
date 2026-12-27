# Internal match video playback

The Veo panel in both admins reads `GET /admin/matches/:id/veo`. Each entry in
`video_playback` has an `id`, a `kind`, a display `label` and the following counts.
Use the pair `(kind, id)` as the key. A summary and a linked match video can share a match ID.

| Field | Meaning |
| --- | --- |
| `view_count` | All reported playback starts, including autoplay and replays |
| `unique_viewers` | First play for each consenting browser or app installation on this video |
| `repeat_plays` | Further starts from those identifiers, including subsequent days |
| `anonymous_plays` | Starts without a usable viewer identifier |
| `homepage`, `pulse`, `app` | Starts attributed to the homepage, Base44 dashboard and native app |

The three audience counts sum to the total. The three source counts also sum to the total.
An identifier represents a browser profile or app installation. Clearing storage, changing
devices, or switching clients can make the same person appear more than once.
The server stores a hash scoped to the video in `video_viewers` with that viewer's play count.
No login, name, IP address or raw viewer token is stored in these statistics.
The viewer upsert and media increment are separate writes. A failure between them can
cause the next start to be classified as a repeat. These are client-reported estimates.

| Kind | ID | MongoDB total |
| --- | --- | --- |
| `clip` | Clip ID | `match_clips.playback.viewCount` |
| `recording` | Recording ID from `recording_id` | `veo_recordings.playback.viewCount` |
| `summary` | Match ID | `matches.summaryPlayback.viewCount` |
| `match` | Match ID | `matches.matchPlayback.viewCount` |

Missing counters read as zero. A re-cut matched by Veo event ID (or type and exact event
time when an ID is absent) keeps its clip document. Replacing a summary or linked match
URL keeps totals for that match's corresponding video slot. The public clip and recording
responses omit counters.

## Adding a player

Send one JSON POST to `{prefix}/videos/{kind}/{id}/plays` after playback starts.
The homepage uses `/webClient`, Pulse uses `/webClient/base44`, and the app uses
`/webClient/app`. Each route follows the existing visibility setting for that client.
Send an empty object for anonymous starts or `{"viewer_id":"<random UUID>"}` with analytics
consent. Success returns HTTP 204. Do not retry automatically. Repeated submissions
are separate plays. Loading, buffering and resuming are excluded. Reset the player
guard after completion or explicit replay. Repeating an automatic summary loop does
not represent a new selection.

Deploy the backend before releasing clients. Older builds, external players, social
shares, unrelated YouTube embeds, and story previews do not report plays here.
No historical data is imported from Google Analytics.
