# VEO visibility for the Base44 homepage

The existing ÖKFB admin page **Transfer Einstellungen** includes a **VEO-Sichtbarkeit** card with independent switches for the old homepage and the Base44 dashboard. Both default to off until an administrator enables them. Synchronization and match administration continue while either switch is off.

## Dashboard integration

Read `GET /webClient/veo-visibility` from the ÖKFB API before rendering VEO navigation, match analysis, player/team clips or the league video page. The response has this shape:

```json
{
  "show_veo_on_old_homepage": false,
  "show_veo_on_new_dashboard": true
}
```

The Base44 dashboard uses `show_veo_on_new_dashboard`. Hide VEO when it is false, missing or the request fails. Fetch the setting again on navigation or focus, and clear cached video data when it is disabled. Guard direct video page navigation as well.

Use the following Base44-specific endpoints. They return the same payload shapes as the existing `/webClient` video endpoints, and return HTTP 404 when the new dashboard switch is off.

| Method | Path |
| --- | --- |
| GET | `/webClient/base44/match/:matchId/videos` |
| GET | `/webClient/base44/match/:matchId/clips` |
| GET | `/webClient/base44/player/:playerId/clips` |
| GET | `/webClient/base44/team/:id/clips` |
| GET | `/webClient/base44/videos/league/:code` |

Use the Base44 server-side API proxy if the site already uses one for ÖKFB API requests. For direct browser requests, configure the actual dashboard origin in the ÖKFB backend CORS allowlist. The old homepage uses its existing `/webClient` routes, independently gated by the old homepage switch.
