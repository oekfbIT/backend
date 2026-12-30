# App live ticker

The fan app reads GET `/app/live-ticker/:id`, newest first. Like the match report,
this is an anonymous fan endpoint. The web match response never includes ticker
text. The ticker sends no pushes. Existing match alerts remain independent.

MongoDB stores one `live_ticker` document per match. Each line references the
source event by `event_id` in the API. Event writes schedule a refresh after seven
quiet seconds. Workers claim a 45-second lease using a new revision. They retain
the unchanged prefix and regenerate from the first changed event. Each read
checks the current event sequence so removed goals disappear even during generation.
A correction to an early goal can take several requests to rebuild later lines.
Bulk changes bypassing Fluent model middleware must call `LiveTicker.enqueue`
after commit. The goal and match reset services already do this.

Set `LIVE_TICKER_ENABLED=false` to disable the ticker. Otherwise the worker uses
`LIVE_TICKER_MODEL`, then `COMMENTATOR_AI_MODEL`, then `OPENAI_MODEL_PREVIEW`.
It reuses the commentator provider, HTTPS endpoint and key independently of the
news publication switch. Without inference it uses factual German text.
Generation sends football names, recorded events, recent lines, standings and
suggested phrases to the configured provider. The model has no match video.

Run `swift run App ticker-backfill MATCH_UUID` with the intended CONNECTION_STRING
to populate one missing completed match. This command checks the recorded score
and never replaces an existing feed. No push, fixture, or standings write is made.

Use `TICKER_TEST_LOCAL=1 swift test --filter LiveTickerTests` with a disposable
local MongoDB on port 27017. The test removes its own randomly named database.
The livescore development build exposes `/ticker-demo` under the International
Kickers Spielplan. Simulated scores are held in memory and restart after 50 minutes.
