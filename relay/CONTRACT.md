# Herdr push relay: shared contract (2026-12-12)

**Goal:** anyone can run Herdr mobile with their own Macs. The APNs `.p8` keys live only in the relay. A phone gets a **send token** that reaches that phone only, and it publishes that token to the user's own machines. Their Macs push through the relay with it. Rate limits are per token.

**Decisions:**
- The relay is a **Cloudflare Worker**, on a **`workers.dev` hostname** (no custom domain).
- Phones register with **Apple App Attest from the start**.
- The sender uses the relay when a phone's record has a relay entry, and falls back to direct APNs (`push.json` plus `.p8`) otherwise.

## Repo and layout

- **Relay code:** `relay/` inside **kfiducia/herdr-mobile**. Its own `package.json`, `wrangler.jsonc` and TypeScript, with tests via vitest and `@cloudflare/vitest-pool-workers`.
- **Storage:** a Durable Object, or D1. The relay agent chooses and documents why. Per-token rate limiting needs strong consistency: a DO per device, or a DO rate limiter.
- **Name:** `kelpie-push`. The URL will be `https://kelpie-push.<account-subdomain>.workers.dev`. The phone reads the base URL from a constant in `HerdrKit` (`PushRelay.baseURL`), overridable through `UserDefaults` for testing.
- **Secrets (Worker secrets, never in git):**
  - `APNS_KEY_SANDBOX_P8` and `APNS_KEY_SANDBOX_ID` (the sandbox key's ID);
  - `APNS_KEY_PRODUCTION_P8` and `APNS_KEY_PRODUCTION_ID` (the production key's ID);
  - `APNS_TEAM_ID` = 98HL9432XR;
  - `APNS_TOPIC` = com.kfiducia.kelpie;
  - `CHALLENGE_HMAC_KEY`: base64 of 32 random bytes (`openssl rand -base64 32`), signs challenges (added after review, 2026-12-12).
- **Deploying the Worker and setting its secrets is the operator's call.** It is not part of building it.

## HTTP API (JSON, `/v1`)

All bodies are JSON. Errors are `{ "error": "<kind>", "message": "<words>" }` with a proper status. Every endpoint is unauthenticated except as described below.

### `POST /v1/challenge`
The body is empty or `{}` (it is ignored).

→ `200 {"challenge": "<base64url, 75 characters>", "expires_ms": …}`, where `expires_ms` is the expiry time in Unix milliseconds.

The challenge is stateless (changed after review, 2026-12-12): `base64url(rand(16) ‖ expiry ‖ HMAC-SHA256(CHALLENGE_HMAC_KEY, rand ‖ expiry))`, with `expiry` as a big-endian u64 of Unix milliseconds, so 56 bytes and 75 characters without padding. Issuing one stores nothing. Consuming one checks the MAC and the expiry, then records a single-use marker that is deleted a minute after the challenge expires (challenges are accepted up to a minute of clock skew late, so the marker must outlive that). Clients treat it as an opaque string.

The challenge is single-use and valid for 5 minutes. It is rate-limited per IP.

### `POST /v1/devices` (register a phone, with App Attest)

Body:
```json
{"key_id": "<base64 App Attest key id>", "attestation": "<base64 CBOR attestation object>",
 "challenge": "<from /v1/challenge>",
 "apns_token": "<hex>", "environment": "sandbox" | "production", "name": "Kyle's iPhone"}
```

The relay verifies the attestation per Apple's "Validating apps that connect to your server":
- the certificate chain to the **Apple App Attest Root CA**;
- the nonce: `SHA256(authData ‖ clientDataHash)`, where `clientDataHash = SHA256(UTF-8 of the challenge string)`, must equal the credCert extension `1.2.840.113635.100.8.2`;
- the key id equals `SHA256` of the public key;
- `rpIdHash == SHA256("98HL9432XR.com.kfiducia.kelpie")`;
- the counter is 0;
- the aaguid is `appattestdevelop` for `environment: "sandbox"` and `appattest` (with zero padding) for production;
- the challenge is consumed.

It stores the device as: device id (random), the attested public key and counter, the APNs token, the environment, the name, `send_token_hash = SHA256(send_token)` (of the token's 32 decoded bytes), the creation time, and an optional activity token.

→ `201 {"device_id": "<random>", "send_token": "<base64url, 32 random bytes>"}`. The send token is shown only once.

### `POST /v1/devices/{device_id}` (update, rotate or revoke; signed by the phone)

Header `X-Herdr-Assertion: <base64 CBOR App Attest assertion>`, over `clientDataHash = SHA256(raw request body bytes)`. The relay verifies:
- the signature with the stored public key;
- `rpIdHash`;
- that the counter is greater than the stored one, then stores the new counter.

Body (all fields optional):
```json
{"challenge": "<fresh from /v1/challenge>",
 "apns_token": "<hex>", "activity_token": "<hex>" | null, "rotate": true, "revoke": true}
```

The challenge is required and consumed; it guards against replay together with the counter.
- `rotate` → `200 {"send_token": "<new>"}`. The old token stops working.
- `revoke` → `200 {}`. The device is deleted.
- otherwise → `200 {}`.

**Crash safety** (added after review): a rotation first points the new token's hash at the device, then commits the new hash on the device (the moment the new token starts working and the old one stops), then removes the old pointer. A revoke first turns the device into a tombstone that refuses everything, then removes its pointers, then deletes it. A crash between steps leaves only pointers to a device that refuses them; a `key:` pointer to a revoked or missing device, older than a minute, is taken over by the next registration of that key, so a re-register isn't refused with 409.

**Expiry** (added after review): a device is deleted, with its pointers, 60 days after its last registration or signed update, or 14 days after APNs called its APNs token dead (unless the phone updates it first). Pushes don't count as activity, so the phone must send a signed update (even an empty one) at least every 60 days to keep its registration.

**Errors** (clarified 2026-12-12; the phone, PR #51, relies on them):
- **400** for a missing, expired or already-used challenge, a counter that isn't greater than the stored one, a missing or malformed assertion, or a malformed body;
- **401** only for an assertion signature that doesn't verify (the phone treats 401 as "rotate once, then re-register", so it never means a stale challenge);
- **404** for an unknown device id.

On `POST /v1/devices` (registration), a used or expired challenge and a failed attestation are also 400, and an App Attest key that is already registered is 409. On `/v1/push`, 401 stays "unknown or revoked send token".

### `POST /v1/push` (a Mac sends, with a send token)

Header `Authorization: Bearer <send_token>`. The body is one of:

```json
{"kind": "alert", "sealed": {"v": 1, "ct": "<b64>", "box": "<b64>"},
 "category": "HERDR_PERMISSION|HERDR_QUESTION|HERDR_INFO|", "thread": "<≤64 of [A-Za-z0-9._-]>", "priority": 10 | 5}
```
- For `kind: "alert"`, **the relay builds `aps` itself**: a fixed visible alert `{"title":"Kelpie","body":"An agent needs you"}`, `mutable-content: 1`, `sound: default`, plus the given category and thread-id. `sealed` goes in as `h`. An empty category or thread is left out. `thread` may only use `A-Z a-z 0-9 . _ -` (at most 64), so a sender's `core/terminal` thread ids need mapping (added after review).
- So a token holder can't put arbitrary visible text on the phone. The notification service extension decrypts `h` and shows the real text.
- `sealed` must have `v == 1`, `ct` must be base64 of exactly 1568 bytes, `box` must be base64 of at most 3000 bytes, and the whole payload must be at most 4096 bytes.

```json
{"kind": "activity", "event": "update" | "end",
 "content_state": {"needsYou": 0, "working": 0, "done": 0, "top": null, "updatedMs": 0},
 "stale_date": <unix s>, "dismissal_date": <unix s, end only>, "priority": 5 | 10}
```
- For `kind: "activity"`, the relay uses the device's stored activity token. If there is none it returns `409 {"error": "no_activity"}`.
- `content_state` must contain exactly those keys: `needsYou`, `working` and `done` are integers 0–10000, `top` is null, and `updatedMs` is epoch milliseconds (the 0–10000 range doesn't apply to it), and must be within 24 hours of the relay's clock, or it's a 400 (added after review; the phone sends `Date()` in ms and the sender sends now). Live Activity pushes aren't end-to-end encrypted, so the relay enforces counts only.
- The topic is `<APNS_TOPIC>.push-type.liveactivity`.

**Response:** `200 {"apns": 200}` when delivered. Otherwise:
- `{"apns": <status>, "reason": "<APNs reason>"}`, with the HTTP status mirroring the class (4xx or 5xx);
- `401` for an unknown or revoked token;
- `429` with `Retry-After` when rate-limited.

On APNs 410, or 400 BadDeviceToken, the relay marks that APNs or activity token dead, and returns `410 {"error": "gone"}` from then on, until the phone updates it.

**Rate limits per send token:**
- alerts: at most 30 per minute and 300 per hour;
- activity: at most 1 per 10 s and 400 per hour.

Per IP: 1200 per hour across all tokens. `/v1/challenge` and `/v1/devices` are limited per IP to 30 per hour (each its own budget; `/v1/devices` includes signed updates). IPv6 counts per /64.

**Server errors:** a relay configuration problem (missing or bad secrets) is a generic `500 {"error": "internal", "message": "internal error"}`; the detail goes only to the relay's log.

## Phone (herdr-mobile)

- **Capability:** App Attest needs the App Attest entitlement (`com.apple.developer.devicecheck.appattest-environment`: `development` for debug, `production` for release) and the App Attest capability on the app ID. That capability is a portal step: tell Kyle, or do it through the portal.
- **Registering:** once a push token exists, the app runs `DCAppAttestService`:
  1. `generateKey`;
  2. `attestKey` with `SHA256(challenge)`;
  3. `POST /v1/devices`.

  It stores `device_id`, `send_token` and the App Attest key id in the Keychain (this device only), and re-registers on a new APNs token with a signed update.
- **Updates:** a Live Activity token change goes to the relay as an update signed with `generateAssertion`, and also to the device record in the doc as today.
- **Device record** (`herdr-mobile-devices`, `DeviceRecord`) gains an optional `relay: {"url": "<base>", "send_token": "<token>"}`. It's written alongside today's fields. The raw APNs token stays, for direct-mode Macs.
- **Simulator:** it has no App Attest, so the relay path is skipped there. A failure never blocks connecting.

## Sender (kfiducia/herdr-app fork, `src/push.rs`, base pane-rects)

When a device record has `relay.url` and `relay.send_token`, alerts and Live Activity pushes go to `POST {url}/v1/push` with the bearer token, using the bodies above. The sealing, mute, snooze, final-answer and presence logic is unchanged.
- The response maps onto the existing `Outcome`: 200 Delivered; 410 or `gone` Dead; 401 Dead (the token was revoked or rotated); 429 Retry after `Retry-After`; 5xx Retry at the gap.
- With no relay entry, direct APNs is used as today, when `push.json` exists.
- The token never appears in argv. Use the same curl config-on-stdin approach as `apns_post`, or a small HTTP helper.
- Note that `src/push.rs` is shared with the fork session's PR #20 (desktop presence). Coordinate, and merge pane-rects in before opening the PR.
