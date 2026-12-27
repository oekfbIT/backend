# Event tickets

Deploy the API and worker with the same database and Stripe configuration, publish the Pulse checkpoint and ship a native app build including expo-crypto. Older mobile builds using PUT attendance need the new build. Legacy RSVPs have no named holder or email and do not issue tickets.

## Orders

Missing or empty ticket_types defaults to free Standard adult tickets. Close registration to stop new orders. App visibility is independent of web registration when app_visible is set. The optional visible_from and visible_until form a half-open listing window. Existing buyers retain access to manage active orders when the event is hidden. The admin summary reports Stripe configuration and maximum charge without making a payment. Pulse configures name, cents (EUR), group (flat order price), and limit (people per order). Every attendee gets a unique UUID and a separate random bearer URL. Keep these links private and redact /app/events/pass/* from access logs. The buyer manages tickets with their login or device-specific guest key. Switching identity or losing a guest key prevents management from that identity.

POST /app/events/:id/tickets with action reserve, offer and quantity. The server matches the current offer and shares capacity with the web guest list. A free draft holds seats for 15 minutes. A paid order uses Stripe Checkout and waits for verified payment. Deliver checkout.session.completed and checkout.session.expired events to the existing signed Stripe webhook. Owner GET also reconciles pending sessions. Configure SMTP as for existing notifications. POST action issue with order id and guests (name, email) once ready. Delivery failures leave valid passes available to share. For action cancel supply order id and individual code for an issued pass. Cancellation releases that seat without refund. Previously exported copies are static. A future scanner must check the issued order, event, individual code and revoked flag online before admission.

## Rendering and credentials

The Docker image installs the renderer dependencies. For local builds set TICKET_PYTHON to an interpreter with Pillow, qrcode, reportlab and cryptography. TICKET_ORIGIN defaults to https://api.oekfb.eu without a trailing slash. Keep the origin stable because issued links are stored.

The online ticket provides PDF download and displays wallet links only for configured providers. Mount credentials read-only outside public files and repository paths.

* Apple Wallet uses PASS_ID (pass type identifier), PASS_TEAM (Apple team ID), PASS_CERT (PEM pass certificate path), PASS_KEY (PEM private key path) and PASS_WWDR (corresponding intermediate PEM path).
* Google Wallet uses WALLET_ACCOUNT (service account JSON path), WALLET_CLASS (existing authorized generic class ID including issuer prefix) and WALLET_LOGO (public HTTPS ÖKFB logo URL).

Before selling tickets, verify sandbox checkout and expiry, email receipt, PDF download, Wallet import, and revocation on devices. Confirm one group charge for five holders, five independent QR codes and four valid links after cancelling one. No scanner or push updates for exported passes are included.
