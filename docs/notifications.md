# ÖKFB notification delivery

The Swift backend selects recipients and sends Expo pushes and SMTP messages. The mobile app is the separate ÖKFB Expo project named `livescore`. The admin, team and referee browser clients trigger events through the API. They do not subscribe to Expo pushes.

## Event and destination review

| Event | Audience and channel | Tap destination |
| --- | --- | --- |
| News, managed broadcasts and test sends | Explicit admin audience, push | News detail when specified, otherwise Home or the supplied internal path |
| Goals, cards and match phases | Eligible match, team, league or player followers, push | Match detail |
| Future kickoff or venue edit | Both managers and assigned referee by email, followers, managers and current lineup players by push | Match detail |
| Referee reassignment | Newly assigned and released referee by email | Match detail |
| Cancellation, no-show or abandonment | Match audience by push. Team cancellations retain specific winner and referee email templates. Administrative status changes email managers and referee | Match detail |
| Postponement request or decision | Opponent on creation, requesting manager on decision, push and email | Team requests with the request first. Signed web decision link for the recipient |
| Office message, including attachments | Other participating managers and, for team replies, admins with communications permission, push | Exact conversation |
| New fixture issue | Other manager and eligible admins by push, both team mailboxes and office by email | Shared conversation |
| Team chat | Current message audience excluding sender devices, push | Team chat with team or player role |
| Registration, verification, documents and payment steps | Applicant and designated office reviewers by email as appropriate | Existing verification, upload and status links |
| Player invitation, recovery, pool verification and decisions | Account or application mailbox by email | Personal setup link, code or pool screen |
| Account email or password change | Previous mailbox by email for changed credentials | Informational security alert |
| Eligibility, corrections and missing documents | Linked player and manager by push, decision to player or documents request to manager by email | Player account or manager's squad detail |
| Transfer request | Invited player by push and signed email | Player requests or signed web decision |
| Transfer result | Destination manager on decisions, former manager on membership changes, linked player on membership changes or withdrawal | Team transfers, squad or player account |
| Application | Manager on submission, applicant on acceptance or decline by push and email | Respective applications screen |
| Departure | Manager for a player departure, player for manager removal by push and email | Squad or player account |
| Provisional, final or corrected disciplinary decision | Subject's team and eligible linked player by push and email. No verdict text or fines in the payload | Manager case detail or player disciplinary section |
| Manual financial entries, confirmations and refunds | Team manager by push and email | Invoice or finance history if the entry was removed |
| Successful Stripe credit | Team manager or affected player by push. Regular team deposits retain the receipt email | Invoice, sponsor finance history or player disciplinary payments |

Private notifications use a live login in `team_chat_push_devices`. Team and office accounts share one primary device slot. The player session can coexist in a separate slot. Public following uses `FollowPushDevice`. A follow does not grant access to private alerts. Existing clients may need to reopen the app to refresh registration. All destination APIs retain their authorization checks.

## Presentation

`MailLayout` wraps saved HTML, default templates and plain text at render time. The editor stores the original body. Keep existing signed variables in overrides. App-only email buttons use the registered `oekfbapp` scheme, which needs the installed app and a compatible mail client. Web actions still use HTTPS. Never put passwords, verification codes or signed bearer links into push data.

The Expo app suppresses native foreground banners and sound. Its top card shows the newest event for five seconds, respects accessibility timing and reduced motion, and clears on backgrounding. A visible chat refreshes without a second alert. The shared tap handler waits for root navigation after launch and deduplicates responses. General broadcasts without a destination open Home.

## Verification and release

- Run Swift notification, template and route tests with a disposable local MongoDB replica set for transaction tests. Test delivery uses captured recipients.
- In the mobile repository run `node scripts/test-mobile-bugfixes.cjs` and `node --test scripts/tests/startup.test.cjs scripts/tests/notification-banner.test.cjs`. Set `OEKFB_RENDERER_ROOT` to an isolated directory containing React and react-test-renderer 19.1.0 under node_modules for the rendered banner test.
- On signed iOS and Android builds, check foreground, locked, background and terminated states. Test a shared conversation from both teams, a player-only login, a team switch and logout. Verify an existing signed email in a real mail client. Use test accounts and controlled recipients.
- Publish both backend and mobile changes. No template reimport or new database migration is needed. Keep SMTP, Expo project credentials and the existing email action secret configured. See [email actions](email-action-links.md).

Most new delivery attempts are best effort after persistence. Failed notifications do not undo a decision or payment. Existing recovery and payment jobs keep their own retry policies. The live Expo service, mail client, network connectivity, permissions and account session determine final delivery.
