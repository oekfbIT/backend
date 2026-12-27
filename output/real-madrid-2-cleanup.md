Production test on 2026-12-27 in oekfb_database

- Added teams 193E3114-E800-4FF5-9D0F-DCB7CA0EB526 (Real Madrid 2), league AEC016F6-0720-4698-A53A-4E2F4D51DEA8 (Nationalteam), with the original manager.
- Added players C257057A-7E04-4E1F-B999-757244049C14. No new user or player_accounts record.
- Set previously absent playerIdentityID on original 7979FE03-C617-41C8-B4AC-E8F28C019927 to its own ID. Both registrations use that identity.

Before cleanup check for new matches, roster members, links, financial records and other dependencies. If unchanged, remove only the added player and team by their exact IDs in a transaction. Unset the original playerIdentityID only if unchanged and no other linked registrations remain. Preserve the original player, login, team and league. Never delete by SID 668956, which is also used by unrelated players.
