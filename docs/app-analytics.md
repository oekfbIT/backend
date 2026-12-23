# ÖKFB app analytics

The existing GA4 property `443444290` now has independent sources for the homepage, Pulse and the native iOS/Android app. The Pulse administration dashboard at `/admin/analytics` selects the source and date range before requesting data.

| Dashboard source | GA4 stream ID | Collection |
| --- | --- | --- |
| Homepage | `15781098262` | Existing homepage tag |
| Pulse Web | `16614608090` | `G-NLT50GN2E6`, consent-controlled explicit events and enhanced measurement |
| iOS | `13405660807` | Firebase app `com.oekfb.app` |
| Android | `13405645757` | Firebase app `com.oekfb.app` |
| App · iOS + Android | Both native IDs | One Google report with a stream inclusion filter |

Combined native users are queried as a single Google report; platform counts may overlap. Homepage history from before the new Pulse tag was installed cannot always distinguish traffic that used the old homepage tag. New data is isolated by stream.

## Reports and use

- Growth compares whole-range users, new users, sessions, views, events, engagement rate and average engagement time with the prior period of equal duration. All-time has no prior comparison. Percentage growth from zero is undefined.
- Active users and event counts in the last five and 30 minutes are realtime reports. Historical reports have Google's normal processing delay.
- The weekday/hour heatmap counts views, events or engagement duration in the Google property timezone. The strongest period is the bucket with the most total views. Rankings are specific to selected range and channel.
- Content, events, sources, country/city, platform, device, operating system and app version tables can be sorted and searched. CSV download contains the returned report rows, metrics, channel and exact range, including the comparison report. Top-N and Google quality indicators identify limited reports. Use the GA4 Explore interface for deeper segmentation.

## Event conventions

Events use lowercase names. Native screen names are based on Expo route templates. Pulse virtual page locations and titles are stable feature categories. Never append user names, search terms, email addresses, player/account IDs, signed URLs, chat text, payments data or API bodies. Consent is required before collection. Pulse excludes admin and signed-link routes, and automatic history-based page views are disabled for its new stream to avoid duplicating explicit page views. Enhanced measurement remains enabled; email and sensitive URL query keys are redacted.

| Feature | Example events |
| --- | --- |
| Audience | `first_open`, `session_start`, `user_engagement`, `page_view`, `screen_view`, `login`, `logout`, `sign_up` |
| Navigation | `select_league`, `content_tab_view`, `view_match_center`, `view_team_detail`, `view_player_detail`, `search_results_view` |
| Engagement | `follow_team`, `unfollow_team`, `follow_player`, `follow_match`, `match_vote`, `prediction_submit`, `share`, `calendar_export`, `notification_open`, `notification_subscription` |
| Video | `video_open`, `video_complete`, `goal_reel_create`, `goal_reel_share_open`, `goal_reel_save` |
| Registration | `team_registration_complete`, `player_registration_complete`, `event_registration_complete`, `tournament_registration_complete`, `national_registration_complete`, `registration_update` |
| Team management | `roster_update`, `staff_update`, `lineup_player_add`, `lineup_player_remove`, `transfer_request_create`, `transfer_confirm`, `transfer_reject`, `postpone_request`, `postpone_approve`, `postpone_deny`, `message_send`, `conversation_create` |
| Referee | `referee_match_start`, `referee_goal_record`, `referee_card_record`, `referee_match_complete`, `referee_match_submit`, `referee_rating_submit` |
| Commerce | `shop_order_submit`, `topup_checkout_start`, `topup_complete`, `payment_method_setup`, `sponsor_click` |

Event availability depends on each client's available features. Success events are emitted after successful API operations, while intentional view/open events measure interactions. Automatic poll requests do not count as clicks. In GA4, use event name filters to compare features. The property has four event-scoped custom dimensions for `content_type`, `feature`, `method`, and `tab_index` so these categories can be used in Explore. The key events are `sign_up`, `team_registration_complete`, `player_registration_complete`, `event_registration_complete`, `tournament_registration_complete`, `national_registration_complete`, `topup_complete` and `shop_order_submit`. They count once per event and have no artificial monetary value.

## Deployment and verification

Backend credentials stay in `GA4_SERVICE_ACCOUNT_JSON`, which already has Viewer access to property `443444290`. The app/admin API accepts `channel=app`, `ios`, `android`, `pulse` or `homepage`. Calls without `channel` keep the existing homepage report behavior. Separate channel cache keys prevent cross-source data leakage. Optional deployment environment overrides are `GA4_IOS_STREAM_ID`, `GA4_ANDROID_STREAM_ID` and `GA4_PULSE_STREAM_ID`.

Publish the Pulse checkpoint after the backend is deployed. The native app uses the Firebase SDK and requires freshly compiled iOS and Android binaries, including the Firebase config plugin and client configuration files. Existing binaries will not start collecting through an OTA update. Use GA4 DebugView to exercise consent accepted/rejected, views, meaningful actions and app releases. Native debug flags: iOS `-FIRDebugEnabled`, Android `adb shell setprop debug.firebase.analytics.app com.oekfb.app`. Do not test financial or registration success by sending genuine transactions just to generate analytics.

Run `swift test --filter GoogleAnalytics` and the optional read-only live API tests using `GA4_LIVE_CREDENTIALS_PATH`. The service account never needs to leave the backend for reporting. Build the Pulse app with `npm run build`; check Expo config and native builds for the native app.
