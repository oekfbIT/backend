# Base44 prompt · ÖKFB team balance and Stripe top-ups

Build a responsive, German-language finance page for the ÖKFB team portal. Show the selected team's current balance, a “Guthaben aufladen” form, the status of any saved payment attempt, and a paginated “Zahlungsverlauf”. Use the existing ÖKFB backend and Stripe-hosted Checkout for card entry and bank authentication.

## Environment and authentication

- Stripe is currently in **sandbox**. Show “Testmodus – keine echte Abbuchung” while the backend reports `stripe_mode: "sandbox"` and `livemode: false`. For this sandbox build, keep top-up creation disabled if the API unexpectedly reports live mode. Stripe mode is selected by the backend.
- Make the API base URL configurable. Use the designated ÖKFB sandbox backend. The documented ÖKFB API host is `https://api.oekfb.eu`. Confirm the configured host reports sandbox mode before testing.
- Reuse the signed-in user's ÖKFB session. If the page needs its own ÖKFB login, send HTTPS `POST /app/auth/login?role=team` with HTTP Basic authentication using email and password. The response contains `token`, `user`, and `teams`. Select a team from this list using `teams[].id`, the team UUID.
- Send `Authorization: Bearer <ÖKFB token>` on authenticated calls and `Content-Type: application/json` on JSON requests. Team users can access their own teams and ÖKFB admins can access any team. Use the user's own token for every team request. Keep credentials and tokens out of URLs and logs.

## Endpoint inventory

Paths are relative to the configured ÖKFB API base URL. JSON fields use snake_case.

| Method | Path | Authentication | Behavior |
| --- | --- | --- | --- |
| GET | `/payments/config` | ÖKFB bearer token | Returns `payments_enabled`, `checkout_enabled`, `stripe_mode`, `livemode`, `currency`, `minimum_amount_minor`, `maximum_amount_minor`, `credit_policy`, estimated fee fields, and `publishable_key`. |
| POST | `/payments/teams/{teamID}/top-ups/checkout` | ÖKFB bearer token | Creates or resumes hosted Checkout. Use the response's `id` and optional `checkout_url`. |
| POST | `/payments/teams/{teamID}/top-ups` | ÖKFB bearer token | Creates or resumes a PaymentIntent for a Stripe SDK integration. Returns `id` and, when available, `client_secret`. This page uses the hosted Checkout endpoint. |
| GET | `/payments/top-ups/{topUpID}` | ÖKFB bearer token | Reads a saved attempt. A readable record returns HTTP 200 even if payment is pending. Inspect `status`. |
| GET | `/payments/top-ups/{topUpID}/confirmation` | ÖKFB bearer token | Checks payment and balance credit. Use the HTTP status and response details below. |
| GET | `/payments/teams/{teamID}/invoices?page=1&per=20` | ÖKFB bearer token | Lists newest receipts first. Optional `source=stripe` or `source=manual`. Returns `items` and `metadata` with `page`, `per`, and `total`. Maximum `per` is 100. |
| GET | `/payments/checkout/return` | Public | Built-in informational page for Stripe redirects. For this integration, configure the backend to redirect to the Base44 return page described below. |
| POST | `/payments/stripe/webhook` | Stripe signature | Stripe calls this endpoint directly. ÖKFB verifies Stripe events, credits the balance, records the receipt, and handles email. |
| GET | `/app/team/{teamID}/balance` | ÖKFB bearer token | Returns the current balance as a JSON number in euros. Balances can be negative. |
| POST | `/app/auth/login?role=team` | HTTP Basic | Optional session entry point for this page. Returns the ÖKFB token and the user's teams. |

## Create and resume a top-up

1. Load config, balance, and history. Enable new top-ups only when `payments_enabled` and `checkout_enabled` are true, `credit_policy` is `stripe_net`, and the expected sandbox mode is confirmed. Keep balance and history visible when Checkout is unavailable.
2. Accept a EUR amount with up to two decimal places. Convert it to integer cents and validate against the limits in config. The current minimum for net-credit payments is €10. Show the gross payment, estimated Stripe fee, and estimated net credit before submitting. In cents, the estimate is `round(amount_minor * estimated_fee_basis_points / 10000) + estimated_fee_fixed_minor`. Label the fee and net credit as estimates.
3. On a deliberate new attempt, generate a UUID idempotency key and persist it with the account/team, amount, policy, API base URL, and Checkout endpoint before sending the request. Disable duplicate submits. Send this body to the hosted Checkout endpoint, substituting the selected amount and generated key.

   ```json
   {
     "amount_minor": 10000,
     "credit_policy": "stripe_net",
     "idempotency_key": "<generated UUID>"
   }
   ```

4. Persist the response's `id` as the ÖKFB `topUpID`. Navigate to `checkout_url` if present. Use the ÖKFB `id` for status calls. Stripe session and PaymentIntent IDs serve as payment references.
5. If creation returns `creating` without a URL, times out, or returns a transient server error, retry the same POST with the same saved key, amount, policy, team, backend, and endpoint. If creation reports `credited`, fetch confirmation to display the confirmed result. If Checkout closes or the user returns via the cancel URL, check the attempt state and offer to reopen its link if still open. Generate a fresh key only for a deliberate new attempt.
6. Add a Base44 return route such as `/finanzen/zahlung-rueckkehr`. Both Stripe success and cancel can use this route. The ÖKFB backend appends `top_up_id`. Restore the user's session, then check confirmation using that ID or the saved attempt ID. Base confirmed success on the authenticated confirmation response. Configure `STRIPE_CHECKOUT_SUCCESS_URL` and `STRIPE_CHECKOUT_CANCEL_URL` on the ÖKFB backend with the published HTTPS Base44 return URL. For direct browser requests, the ÖKFB backend must allow the actual Base44 origin and the authorization and content headers through CORS. If using a Base44 server-side proxy, forward the user's ÖKFB token to the configured API host.

## Confirmation and receipt

Check `GET /payments/top-ups/{topUpID}/confirmation` about every three seconds while the status view is open. Honor `Retry-After` when available. After about a minute, show “Zahlung wird noch verarbeitet”, slow polling, and let the user leave and resume later.

| Result | Page behavior |
| --- | --- |
| HTTP 200 with `status: "credited"` | Show “Guthaben aufgeladen”. Display actual gross `amount_minor`, actual `fee_minor`, and actual net `credited_amount_minor`. Refresh current balance and history. |
| HTTP 202 | Show pending, even when Stripe reports `succeeded`. ÖKFB may still be verifying the fee or applying the credit. |
| HTTP 402 | Show payment failure and allow retry via the same link if it is still open. |
| HTTP 410 | Show expired or canceled. Offer a deliberate new attempt. |
| HTTP 409 | Show “Zahlung wird geprüft” and direct the user to ÖKFB support. Preserve the attempt for review. |
| HTTP 401 | Reauthenticate, then resume checking the saved attempt. |
| HTTP 403 or 404 | Show the permission or missing-record error. |

For creation errors, handle HTTP 400 as invalid input, 409 as a conflict requiring the backend's `reason`, and 503 as unavailable configuration. Preserve the saved attempt when handling uncertain failures.

Show history with date, receipt number, amount, payment status, and source. Use `payment_source` to label Stripe and manual entries, treating a missing source as manual. Stripe receipts use `status: "bezahlt"`, and `stripe_deposit` can include gross amount, fee, net credit, and payment date. Balance and invoice `summ` are euros. Fields ending in `_minor` are cents. Treat `balance_after` as the balance immediately after that top-up and use the balance endpoint for the current value. Stripe deposits are read-only in the page. ÖKFB handles balance changes, receipts, and confirmation email.

## Sandbox acceptance check

Use an authorized test team on the sandbox backend. Confirm the page displays test mode, creates an open Checkout link, and shows pending before payment. Complete Checkout with Stripe's test card `4242 4242 4242 4242`, any future expiry, and any CVC. Confirm that the return page eventually shows the actual credited amount, the team balance changes once, and one Stripe receipt appears. Reload or retry the same saved attempt to verify the page resumes it.
