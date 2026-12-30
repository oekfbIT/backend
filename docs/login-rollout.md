# ÖKFB login rollout

Public launch is planned for 16 January 2027. No date-based switch is configured.
Deploy the compatibility backend before pointing test clients at the new routes.
Keep existing client URLs and registration links unchanged.

All routes use POST with HTTP Basic authentication over HTTPS.

| Client | Route | Account types |
| --- | --- | --- |
| Legacy portal and app | `/app/auth/login` | team, referee, player |
| Clients already specifying a role | `/app/auth/login?role=team` (or referee, player) | Must match the supplied role |
| Pulse test clients | `/app/auth/login/v2/team`, `/app/auth/login/v2/referee`, `/app/auth/login/v2/player` | Must match the path |
| Existing admin client | `/admin/auth/login` | admin only |

The two app routes share accounts, sessions and downstream permissions. Use a test
environment for registration and email tests. A separate URL does not isolate data.

## Website registration

- POST `/client/homepage/register` uses `LEGACY_REGISTRATION_WEB_BASE_URL` (default https://www.oekfb.eu). Only https://www.oekfb.eu, https://oekfb.eu and local development hosts are accepted for legacy links. Other HTTPS destinations fall back to https://www.oekfb.eu. Existing records without a version and legacy account verification also use this host.
- POST `/client/homepage/register/v2` uses `REGISTRATION_WEB_BASE_URL` (Pulse). Both routes accept the existing registration payload.
- The server remembers the original route for document links, payment notices, approvals and resends. A repeated submission with the same team, state and primary email does not change the original destination. Use distinct test registrations.
- Existing emails keep their original URLs. Review affected records and resend through the admin portal after deployment where appropriate.
