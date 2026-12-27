# One player, several leagues

## Rules for players and managers

1. A club has a designated primary team and one team per league. A manager can run several unrelated clubs. Only an explicit club assignment shares data.
2. One player login represents one confirmed person. Every league registration has its own player ID. Linked registrations share a reviewed identity and SID. A matching SID, email, name or manager alone never grants access.
3. Invitations, self-service activation and recovery use the existing account link, even when it belongs to a different registration. A player can register for the app after the club migration. Conflicting logins require staff review.
4. Adding a player creates one registration per configured league entry. The original login and registration invoice stay single. New IDs have no match appearances, goals, cards or assists.
5. The team hub shares chat, training, attendance, inventory and loans through the primary team. One player has one inventory holder ID within the club. The logo, cover, kits, coaching staff and president are shared. Management changes apply to all linked entries.
6. Each league keeps its own team ID, display name, standings, match dates, results, lineup and match history. The player can switch teams in Spielplan and Statistik. Selecting an archived registration shows its statistics without opening the former team's private area.
7. Leaving any entry ends active membership across the club. The selected player ID becomes unassigned. Other linked registrations freeze and point to the selected ID. The login continues to work.
8. An accepted transfer moves the selected ID with its existing data. The old sibling registrations freeze. The destination gets a fresh ID for every other league. A pending or declined request does not move anyone. The transfer window and prior transfer checks cover linked IDs.
9. Financial balances, invoices and competition sanctions remain attached to their existing records. Inventory stays with the issuing club. Completed match records are never copied or rewritten.

## Worked example

| Player ID | Before | After transfer to B2 |
|---|---|---|
| P1 | A1, active | B2, active, same ID and history |
| P2 | A2, active, login linked here | Frozen A2 history, login follows P1 |
| P3 | — | B1, active, zero statistics |
| P4 | — | B3, active, zero statistics |

A person who signs in through P2 can now open B1, B2 and B3. A1 and A2 no longer grant private access. The old club's training and equipment do not move.

## Configure or migrate a club

An administrator with teams.update, players.update and players.create submits `POST /admin/teams/<primary-team-uuid>/club`. Replace the placeholders below with real UUIDs. The primary team is included in the teams array.

```json
{
  "teams": ["<primary-team-uuid>", "<second-team-uuid>"],
  "players": [
    ["<person-1-in-first-league>", "<person-1-in-second-league>"],
    ["<person-2-in-first-league>"]
  ]
}
```

Each inner array is one reviewed person. Include every existing active registration exactly once. Use an empty players array for an empty club. In the example the server preserves both IDs for person 1 and creates the missing second registration for person 2. A later submission must include any newly generated IDs.

The primary team supplies the initial shared profile and private workspace. Check the manager, league IDs, roster and account links before submission. A secondary team with independent messages or inventory needs reconciliation first. The operation runs in a MongoDB transaction. A successful response is HTTP 204. A conflict leaves the previous setup intact. This endpoint supports adding entries, not silently detaching them.

For the Real Madrid test, SID 668956 also occurs on unrelated players. Only the two confirmed Mbappé records belong in the same inner array. Do not group the manager's other teams by account ownership.
