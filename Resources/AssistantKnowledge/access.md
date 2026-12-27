# Backend access rules

Enforce before inference. Default to public help only. The model has no credentials, database connection, arbitrary URL fetch or write tools.

| Request | Allowed source | Return |
|---|---|---|
| How to use the app | Reviewed mobile Help Center guides | Steps and guide ID |
| Rules, fines, dates and fees | Current published sections from GET /legal/ligaordnung, /legal/regeln or /legal/bund via the existing service | Applicable section title and ID. Verify season, region and effective date. If unclear or conflicting, refer to administration. |
| Lost code, SID or email | Guided choices on the device | Open existing player-account/access with selfService or manual. Enter sensitive details only in the form. |
| Personal eligibility, balances, suspensions, records or identity | No assistant lookup | Direct to authenticated screens or administration. Never confirm a person exists. |
| Scores or fixtures | No live tool in this starter | Show navigation instructions only. |

Use the app's Help Center for official document navigation. Public instructions about private workflows are safe to explain. They never authorize access to records.

Keep personal cases local. Never send raw account questions, IDs, names, email, phone, passwords, codes, documents, tokens, private records or prior transcripts to the model. For ambiguous input use fixed choices. Send only an approved generic question or intent plus reviewed public excerpts. Disable body logging and external conversation storage. Cloud transcription exposes original audio before filtering and requires a separate disclosure and opt-in.
