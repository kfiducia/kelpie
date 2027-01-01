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
  - Optional (added 2026-12-16, RUNBOOK.md): `RELAY_PAUSED`, the kill switch (see "Kill switch"); `ADMIN_TOKEN`, which turns on `POST /v1/admin/revoke` while it's set.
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

### `POST /v1/devices/{device_id}` (update, rotate, revoke, or issue/revoke a Mac's token; signed by the phone)

Header `X-Herdr-Assertion: <base64 CBOR App Attest assertion>`, over `clientDataHash = SHA256(raw request body bytes)`. The relay verifies:
- the signature with the stored public key;
- `rpIdHash`;
- that the counter is greater than the stored one, then stores the new counter.

Body (all fields optional):
```json
{"challenge": "<fresh from /v1/challenge>",
 "apns_token": "<hex>", "activity_token": "<hex>" | null, "rotate": true, "revoke": true,
 "issue_tokens": ["<label>", …], "revoke_tokens": ["<label>", …], "renew_tokens": ["<label>", …]}
```

The challenge is required and consumed; it guards against replay together with the counter.
Every `200` answer except a device `revoke` also carries `"apns_token_dead": true` when APNs called the device's alert token dead and the relay stopped sending to it (added 2026-12-16; see "Dead APNs tokens"); the phone then sends its APNs token again, even an unchanged one. The key is absent otherwise.
- `rotate` → `200 {"send_token": "<new>"}`. The old token stops working.
- `revoke` → `200 {}`. The device is deleted, with every labelled token.
- `issue_tokens` → `200 {"send_tokens": {"<label>": "<new>", …}, "expires_ms": {"<label>": <ms>, …}}`. A send token of its own for each Mac (added 2026-12-16). 1-16 unique labels per request, so a phone with many Macs needs few signed updates (they share the per-IP limit). Re-issuing a label replaces its token (the old one stops working). At most 32 labels per device (`409 too_many_tokens`, nothing issued); `legacy` can't be issued.
- `revoke_tokens` → `200 {"revoked": {"<label>": true|false, …}}` (whether each existed). Only those tokens stop working. `"legacy"` revokes the original token from registration/rotation.
- `renew_tokens` → `200 {"renewed": {"<label>": true|false, …}, "expires_ms": {"<label>": <ms>, …}}` (added 2026-12-16; see "Labelled token expiry"). `true`: the token is live and its 90 days run from now (`expires_ms` has its new expiry). `false`: there is no such label, or its token had expired (it's deleted now, as the alarm would); the phone issues that Mac a fresh token with `issue_tokens`. 1-16 unique labels; `legacy` can't be renewed (400), since it doesn't expire this way.
- otherwise → `200 {}`.

At most one of `issue_tokens`, `revoke_tokens` and `renew_tokens`, and none with `rotate` or `revoke` (400).

**Labelled send tokens** (added 2026-12-16): the phone gives each Mac its own token, so removing a Mac revokes only that one. A label is the phone's own random name for a Mac (1-64 of `A-Z a-z 0-9 . _ -`), never a hostname. The relay stores SHA-256 of each labelled token in the device (`token` table: label, hash, created) and points `tok:<hash>` at the device, exactly as for the original token; `/v1/push` accepts any live token of the device. Labelled tokens are deleted with the device, and each on its own 90 days after the phone last renewed it (see "Labelled token expiry"). The original token keeps working as label `legacy` until the phone revokes it, so phones and Macs from before this change work unchanged (migration needs no data change). Issuing a token is a signed update, so it counts as activity; pushes don't.

**Labelled token expiry** (added 2026-12-16, Kyle's decision): each labelled token stops working **90 days after it was issued or last renewed**, so a Mac stops getting this phone's alerts when the phone hasn't reached it for 90 days, even if the phone is lost or never opened again. The relay enforces it: the `token` table has `renewed_ms`; `/v1/push` with a token past it is `401 {"error": "token_expired"}` until the relay's cleanup removes it, and plain `401 {"error": "unauthorized"}` after that; both mean "dead" to a sender. The cleanup is the device's alarm (set to the earliest of the device's own expiry and its tokens'): it releases expired tokens' `tok:` pointers first, then deletes their rows, so a release that fails is retried with the rows still there and no pointer is orphaned.
- **Only the phone renews**, with a signed `renew_tokens` after it reached that Mac (connected and got its `hello`, which answering one of its alerts also needs). A Mac's pushes never renew its token. The phone batches renewals (up to 16 labels per update) and sends one per Mac at most about once a day. The relay keeps the stored time when a renewal comes less than 20 hours after the last one (and when its clock is behind the stored time), so `renewed_ms` stays day-coarse whatever a client sends; the answer then gives the unchanged expiry.
- **After expiry** the phone's next renewal for that Mac answers `false`, and the phone issues a fresh token under the existing `issue_tokens` path and writes it into that Mac's record.
- **Warnings are the phone's**: it keeps each token's `expires_ms` and shows a line about 7 days before. No relay work.
- **Older tokens:** a `token` table from before this change has no `renewed_ms`. The relay adds the column the first time it touches that device and sets it to that moment for every token there, so tokens issued before the change get their full 90 days from the deploy, never expire at once. The original (`legacy`) token is not affected; it lives as long as the device (60 days without a signed update).

**Crash safety** (added after review): a rotation first points the new token's hash at the device, then commits the new hash on the device (the moment the new token starts working and the old one stops), then removes the old pointer. `issue_tokens` (and `rotate`) verify the assertion before claiming any pointer, so a forged or stale request creates none; then they follow the rotation's order (new pointers, commit, old pointers of re-issued labels; a refused request releases its new pointers). `revoke_tokens` first deletes the labels in the device (the token stops working), then their pointers. A revoke first turns the device into a tombstone that refuses everything, then removes its pointers (labelled ones included), then deletes it. A crash between steps leaves only pointers to a device that refuses them; a `key:` pointer to a revoked or missing device, older than a minute, is taken over by the next registration of that key, so a re-register isn't refused with 409.

**Expiry** (added after review): a device is deleted, with its pointers, 60 days after its last registration or signed update, or 14 days after APNs called its APNs token dead (unless the phone updates it first). Pushes don't count as activity, so the phone must send a signed update (even an empty one) at least every 60 days to keep its registration.

**Errors** (clarified 2026-12-12; the phone, PR #51, relies on them):
- **400** for a missing, expired or already-used challenge, a counter that isn't greater than the stored one, a missing or malformed assertion, or a malformed body;
- **401** only for an assertion signature that doesn't verify (the phone treats 401 as "rotate once, then re-register", so it never means a stale challenge);
- **404** for an unknown device id.

On `POST /v1/devices` (registration), a used or expired challenge and a failed attestation are also 400, and an App Attest key that is already registered is 409. On `/v1/push`, 401 stays "unknown or revoked send token", with `error: "token_expired"` for a labelled token past its 90 days (added 2026-12-16).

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
 "stale_date": <unix s>, "dismissal_date": <unix s, end only>, "priority": 5 | 10,
 "scope": "mac" (optional, added 2026-12-16),
 "owner": "<32 hex>", "others": [{"owner": "<32 hex>", "needsYou": 0, "working": 0, "done": 0}]
 (both optional, only with scope, added 2026-12-19)}
```
- With `"scope": "mac"` the counts are **this Mac's own** and the relay sums them with the phone's other Macs instead of passing them on (see "Summed Live Activity" below). `scope` must be `"mac"` when present, only with `event: "update"` (no `dismissal_date`); `stale_date` and `priority` are accepted and ignored. Only a labelled (per-Mac) token may report: the original token gets `400 bad_request` and nothing is stored. The answer is `200 {"summed": true}`, with `"apns": <status>` when this report made the relay send now. Without `scope`, the push is passed on as described here (unchanged).
- For `kind: "activity"`, the relay uses the device's stored activity token. If there is none it returns `409 {"error": "no_activity"}`.
- Without `scope`, the **original (`legacy`) token** gets `409 {"error": "summed_elsewhere"}` while the phone's activity is being summed (any per-Mac report in the last 10 minutes; added 2026-12-16, see "Summed Live Activity"). Nothing is sent and no rate limit is taken. Not terminal: no `apns` field, the token and the activity stay. Alerts with the original token, and pushes with labelled tokens, are unaffected.
- `content_state` must contain exactly those keys: `needsYou`, `working` and `done` are integers 0–10000, `top` is null, and `updatedMs` is epoch milliseconds (the 0–10000 range doesn't apply to it), and must be within 24 hours of the relay's clock, or it's a 400 (added after review; the phone sends `Date()` in ms and the sender sends now). Live Activity pushes aren't end-to-end encrypted, so the relay enforces counts only.
- The `content-state` the relay sends to the phone adds two keys of its own (added 2026-12-19): `src`, `"sum"` for the relay's summed counts or `"mac"` for a push passed on without `scope`, and `sentMs`, the relay's clock when it sent. A sender can't set them (the five keys above, exactly). The phone uses them only to log where a number came from; an app that doesn't know them ignores them, and a push straight to APNs has neither.
- The topic is `<APNS_TOPIC>.push-type.liveactivity`.

**Response:** `200 {"apns": 200}` when delivered. Otherwise:
- `{"apns": <status>, "reason": "<APNs reason>"}`, with the HTTP status mirroring the class (4xx or 5xx);
- `401` for an unknown or revoked token (`unauthorized`), or a labelled token the phone hasn't renewed for 90 days (`token_expired`);
- `429` with `Retry-After` when rate-limited.

On APNs 410, or 400 BadDeviceToken, the relay marks that APNs or activity token dead and returns `410 {"error": "gone"}` from then on, until the phone sends a token again (see "Dead APNs tokens").

- `503 {"error": "paused"}` with `Retry-After: 300` while the kill switch is on (below).

### Dead APNs tokens (added 2026-12-16, Signal's rule)

When APNs refuses a token for good (410, or 400 `BadDeviceToken`), the relay marks it dead (never sent to again until the phone sends a token) only if it is **still the stored token** and, when APNs's 410 carries a `timestamp` (ms), only if that is **later than when that token value was first stored** (at registration, or by an update that changed it). Re-sending the same value clears the dead flag but keeps that time, so APNs's next 410 for it counts again: a phone can't keep a dead token alive by re-sending it. Otherwise the answer is stale (the value was stored after APNs's verdict, or the phone replaced it meanwhile) and is ignored: the sender gets `503 {"error": "apns_stale"}` with `Retry-After: 60` and no `apns` field (herdr-app maps a body's `apns` status as APNs's own answer, and 410 would mean dead), and the token stays. A 410 without a timestamp, and `BadDeviceToken`, mark it dead as before. The same rule applies to the relay's own summed Live Activity sends (an ignored answer is a failed send, retried). The value is kept (to recognize a re-send); a device whose alert token stays dead is deleted 14 days later. A device stored before this change gets the time columns on first touch, backfilled with its registration time.

The phone hears about a dead alert token from `apns_token_dead` on its next signed update, asks iOS for its token and sends it again (`PushRepair` in HerdrKit, at most once a day for this; its own missed-alert guess at most once a week).

### Kill switch (added 2026-12-16)

With the Worker secret `RELAY_PAUSED` set (anything but empty, `0`, `false`, `off`, `no`), `/v1/push` answers `503 {"error": "paused"}` with `Retry-After: 300` before any other check, and the relay's own summed Live Activity sends wait (retried every 5 minutes without calling APNs). Challenges, registration and signed updates keep working. Senders treat it as any 5xx. How to flip it: RUNBOOK.md.

### `GET /v1/health` (added 2026-12-16)

→ `200 {"ok": true, "paused": <bool>}`. No storage, no limits. Any other method is 405.

### `POST /v1/admin/revoke` (added 2026-12-16, operator only)

Exists only while the `ADMIN_TOKEN` secret is set (32+ characters); otherwise `404`. Header `Authorization: Bearer <ADMIN_TOKEN>` (else `401`); body `{"send_token": "<any of the device's tokens>"}` or `{"device_id": "<id>"}` (exactly one, else `400`). Deletes that device with every send token, as its own `revoke` would, → `200 {"revoked": true}`, or `404` when there's no such live device. Limited to 10 attempts per hour per IP, on its own budget. The phone gets `404` on its next signed update and registers afresh.

### Summed Live Activity (added 2026-12-16, Kyle's design)

**Why:** Macs used to elect one sender, which pushed the counts it could see. A person's Macs can form groups that don't link to each other; each group elected its own sender and the phone's Live Activity flipped between the groups' numbers. Now each Mac sends only its own counts and the relay adds them up.

- **Per Mac:** an activity push with `"scope": "mac"` stores its three counts, each capped at 1000, under the send token's label (the phone's per-Mac label), with the relay's receive time. At most one row per label, so at most 32 per device. The token's own activity rate limits (1 per 10 s, 400 per hour) apply to these reports. They don't use the device-wide activity budget (3 per 10 s, 1200 per hour); since 2026-12-19 reports have their own, which grows with the number of Macs: 32 per 10 s and 12800 per hour per device (32 tokens at the per-token rate). The per-IP limit still applies. `409 no_activity`, `410 gone`, `401` and `429` answer as above, and a refused report is not stored.
- **Owner ids** (added 2026-12-19): a machine is named by 32 hex characters, the first 16 bytes of `SHA-256("kelpie.owner.v1" ‖ core id)`. A report's `content_state` is the reporting Mac's agents (and those of machines it can't name), `owner` its own id, and `others` the machines it reports for, one entry each (at most 64), so a machine that two unlinked groups of Macs report is counted once. Each report replaces the entries this token gave before. The relay keeps one entry per owner and token; the latest unexpired one counts, so when its Mac stops reporting that owner another Mac's entry takes over. A Mac's own row supersedes every entry with its `owner`. Entries expire after the same 10 minutes, go when the token that gave them stops working, and at most 64 owners are kept per device (the longest unreported go; so at most 64 entries per token). All of one report adds at most 1000 of each count. Entries carry counts and the hash only: no name, secret, age or sequence number.
- **The original token can't report** (`400 bad_request`, after its rate limits are taken; nothing stored). Every Mac still on it would share one slot, and a Mac that later got its own token would count twice, under both. herdr-app takes the 400 as "this relay won't sum" and sends that phone unsummed totals from its election for 10 minutes, then tries again.
- **A Mac's counts leave the sum** when its token stops working: revoked (`revoke_tokens`), replaced (`issue_tokens` for a label that exists), found expired by a renewal (`renew_tokens`) or by the alarm. The relay then plans the reduced total at once (sent from the alarm a second later, within the pacing below). A re-issued Mac comes back with its next report, on its new token.
- **Heartbeat and expiry:** a Mac reports on every change and again every 3 minutes while any of its counts is non-zero (herdr-app). A Mac with no report for **10 minutes** (`GLANCE_EXPIRY_MS`: three missed heartbeats plus slack) drops out of the sum, and the phone gets the reduced total. A Mac whose counts are all zero needn't heartbeat: dropping out changes nothing. Expiry is the Device's alarm, set to the moment the first Mac with something counted would drop out; nothing polls.
- **Sum:** each count summed over the Macs still in and the `others` entries no Mac supersedes, capped at 10000. `top` stays null (the phone fills it in). `updatedMs` is the **oldest** report among the Macs with something counted (relay clock), so it says how old the counts may be (at most about 3 minutes while every Mac heartbeats); with nothing counted, and for an end, it's the send time.
- **Pacing** (herdr-app's old sender rules, now at the relay; `glanceNext` in `objects.ts`): the sum goes on change only, at most every 30 s, except at once when more agents need you, or when none do any more (from more than none; added 2026-12-19, so the lock screen doesn't keep calling for someone nobody waits on). Priority 10 only for a needs-you change (more need you, or none do any more), else 5 (more done too, since 2026-12-19), since Apple budgets priority-10 Live Activity pushes and throttles silently. An unchanged non-zero sum is sent again every 10 minutes (priority 5) with a fresh `stale-date` (15 minutes). On top, what the relay sends to one phone's activity is held to the per-token activity limits (1 per 10 s, 400 per hour), so many Macs never send the phone more than one Mac could. Of those, at most 1 a minute and 30 an hour per activity token go at priority 10 (added 2026-12-19); a send beyond that still goes, at priority 5. Anything held back goes from the Device's alarm.
- **End:** when the sum has been zero for 2 minutes the relay sends `event: "end"` with `dismissal-date` 60 s later. Nothing more goes to that activity token. A new activity token (the phone started a new activity and sent a signed update) starts afresh: nothing counts as sent to it, a retry waiting for the old token is dropped, and its zero clock starts again. An activity token that was never sent anything gets no end (and no zero sum) at all.
- **Failures:** a send that APNs refuses for the token (410, 400 BadDeviceToken) marks the activity token dead, and the reporting Mac gets `410 gone` (later reports too, until the phone updates the token). A refusal that is stale under "Dead APNs tokens" (the phone stored that token value after APNs's verdict) is a failed send, retried, and the Mac gets `200 {"summed": true}` with **no** `apns` field, as the plain path's `503 apns_stale` has none (an `apns: 410` would read as a dead activity). Any other failure (5xx, unreachable, 429, a relay fault) keeps the report, answers the Mac `200 {"summed": true, "apns": <status>}` (0: unreachable, no answer within 10 s, or a relay fault), and the relay retries from its alarm after 30 s (60 s after an APNs 429). A send is recorded as sent before the relay awaits APNs, so reports arriving meanwhile don't send it twice; if it then fails, the state from before it is put back only when no later send was planned in the meantime (a generation counter), so a failure never undoes a newer send.
- **Backward compatibility:** an activity push **without** `scope` (herdr-app before this change, which sends the elected Mac's pre-summed totals; or any token) is passed on exactly as before, and touches no stored counts. So an old herdr-app against this relay behaves as it did. While a person's Macs are mid-upgrade (some old, some new), the phone can still alternate between an old Mac's totals and the relay's sum, as it did between groups before; it settles once every Mac runs the new herdr-app. A new herdr-app on a Mac whose record still holds the original token (the phone hasn't issued that Mac its own yet) is refused (above) and sends unsummed totals, as an old one does, until the phone gives it its own token.
- **The original token's unsummed totals yield to the sum** (added 2026-12-16, after the security review): while any Mac's own counts are in the sum (a report in the last 10 minutes), an activity push without `scope` sent with the original token is refused with `409 summed_elsewhere` (nothing sent, no budget taken). Otherwise that Mac's unsummed totals and the relay's sum would both reach the activity, and the lock-screen number would flip between them or count some agents twice. So, by design, the agents of a Mac still on the original token are left out of the Live Activity until the phone issues it its own token (its alerts still go). herdr-app (fork `epic/pairing-hardening`) takes the 409 as a plain failure and tries again after 30 s, never as a dead token. Once no per-Mac report is left in the sum, the original token's unsummed pushes pass again. A labelled token's unsummed pushes (an older herdr-app that has its own token) are not refused.
- **Owner ids and older versions:** an older herdr-app sends neither field, and counts as before; a Mac it reports for another may still be counted twice where a newer Mac reports it too, as before. A relay from before owner ids refuses them (`400`, `unexpected field owner`); herdr-app then sends the same report as one sum, without them, for 10 minutes before trying again.
- **Deploy order:** the relay first. An older relay refuses `scope` (400); a new herdr-app then falls back to unsummed totals from its election, and tries summing again every 10 minutes.

**Rate limits per send token** (each labelled token has its own budget; the original token keeps the device's old one):
- alerts: at most 30 per minute and 300 per hour;
- activity: at most 1 per 10 s and 400 per hour.

Per device, across all its tokens (added 2026-12-16): at most 3x the per-token numbers (alerts 90 per minute and 900 per hour; activity 3 per 10 s and 1200 per hour; Macs' own reports, `scope: "mac"`, have their own budget instead, above). A push refused by either limit uses neither budget.

Per IP: 1200 per hour across all tokens. This sits below the combined device caps above (alerts 900/h plus activity 1200/h), so one client IP can't use a device's whole budget, and a Mac behind a shared IP (NAT, a VPN exit) shares the 1200/h with every other device behind it. `/v1/challenge` and `/v1/devices` are limited per IP to 30 per hour (each its own budget; `/v1/devices` includes signed updates). New registrations (`POST /v1/devices`) are also limited to 10 per hour and 30 per day per IP, counted only once the attestation verified (added 2026-12-16): each one makes a device record that lives 60 days, and one iPhone can attest any number of App Attest keys. IPv6 counts per /64.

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
- The response maps onto the existing `Outcome`: 200 Delivered; 410 or `gone` Dead; 401 Dead (the token was revoked, rotated or expired; the phone writes a fresh one into the record when it next reaches that Mac); 429 Retry after `Retry-After`; 5xx Retry at the gap.
- With no relay entry, direct APNs is used as today, when `push.json` exists.
- The token never appears in argv. Use the same curl config-on-stdin approach as `apns_post`, or a small HTTP helper.
- Note that `src/push.rs` is shared with the fork session's PR #20 (desktop presence). Coordinate, and merge pane-rects in before opening the PR.
- **Live Activity** (changed 2026-12-16): through the relay, every Mac sends its **own** counts (agents on its own core) with `"scope": "mac"`, on change (at most every 2 minutes since 2026-12-19, at once when more need you or none do any more) and every 3 minutes while any is non-zero; no Mac is elected and no Mac sends `end` (the relay sums and ends). A Mac that reports says so in the `herdr-app-activity-sum` doc on its core; linked machines without a live one (a core-only box, a Mac whose app is off or doesn't push) are reported by the first-named reporting Mac linked to them, each as an `others` entry (before 2026-12-19, added to its own). A 429 waits at most 5 minutes, whatever `Retry-After` says, so a Mac never waits past the 10-minute drop-out. A 400 means this relay won't sum (an older relay, or the original token): that phone gets unsummed totals from the election for 10 minutes. Straight to APNs (no relay entry) there is nothing to sum at, so the old election still picks one Mac, which sends what its core sees. A Mac writes the election's `herdr-app-push-sender` doc only while it takes part in the election, so older builds don't step aside for a Mac that sends them nothing unsummed.
