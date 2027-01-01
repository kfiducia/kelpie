# kelpie-push: the Herdr push relay

A Cloudflare Worker that lets Macs push to a Herdr phone without holding Apple's APNs keys.
The API it implements is in [CONTRACT.md](CONTRACT.md).

## What it is, in plain words

Until now every Mac that sent Herdr notifications needed the app's APNs `.p8` signing key. That's
fine for one person, but it means nobody else can run the app with their own Macs. The relay
moves the `.p8` keys into one place (this Worker's secrets) and hands out narrow permissions
instead:

1. A phone proves it is a genuine copy of the Herdr app on a real iPhone using **Apple App
   Attest** (`POST /v1/challenge`, then `POST /v1/devices`).
2. The relay gives that phone a **send token**: a random 32-byte secret that can do exactly one
   thing, send a push to *that* phone. The phone publishes the token to its owner's Macs.
3. A Mac sends `POST /v1/push` with the token. The relay checks the rate limits, signs an APNs
   request with the `.p8` key, and forwards it to Apple.
4. The phone can later change its APNs or Live Activity token, rotate the send token, or delete
   itself, with requests signed by its App Attest key (`POST /v1/devices/{id}`). A phone that
   sends no signed update for 60 days is forgotten (see "Storage").

## Threat model

**What the relay sees.** The phone's APNs token and Live Activity token, the environment
(sandbox or production), the name the phone gives itself, the App Attest public key, the
client IP, and the *counts* in Live Activity updates (agents needing you / working / done).
It never sees notification text: alerts carry a sealed blob (`h`, ML-KEM-1024 + AES-GCM) that
only the phone's notification service extension can open. It never stores a send token, only
its SHA-256.

**What it logs.** The stored logs (Workers Logs) contain only the relay's own one-line JSON
events: an event name (`registered`, `push`, `rotated`, `revoked`, `register_rejected`,
`update_rejected`, `misconfigured`, `internal_error`, `activity_report`, `activity_sum`,
`activity_sum_failed`, `apns_gone_ignored`, `admin_revoked`, `admin_rejected`), and for pushes the kind, environment,
APNs status and APNs reason; `activity_sum` adds the three counts sent, the priority and `src`; registrations add the environment; rejections, configuration
problems and unexpected errors add an error message (the error's name and text, never request
data). No tokens, send tokens, payloads, keys, device names or IPs. Cloudflare's per-request "invocation logs",
which would store request headers and the client IP, are switched off in `wrangler.jsonc`
(`observability.logs.invocation_logs: false`). `npx wrangler tail` is a live view, not storage,
and shows Cloudflare's request metadata as well.

**What a leaked send token can do.** Push to that one phone, within its rate limits (alerts:
30 per minute and 300 per hour; Live Activity: 1 per 10 seconds and 400 per hour). It can't
choose what the phone shows: the relay builds the visible alert itself ("Kelpie" / "An agent
needs you"), so the worst case is a phone buzzing with notifications that don't decrypt, plus
Live Activity counts that are wrong until the next real update (with a Mac's own token, only
that Mac's share of the summed counts, each capped at 1000, until it reports again, drops out 10
minutes later, or the phone revokes that token, which removes its counts at once). It can't read anything, can't
reach other phones, and can't change the phone's registration (that needs the phone's App
Attest key, which never leaves the Secure Enclave). The phone ends it by rotating or revoking.

**What a stolen phone registration can't do.** Without the App Attest private key an attacker
can't sign updates; replaying an old signed update fails because each one needs a fresh
single-use challenge *and* a higher assertion counter.

**What the relay trusts.** Apple's App Attest root certificate (pinned in
`src/appattest.ts`, with its SHA-256 fingerprint checked by a test) and Cloudflare. Anyone who
controls the Cloudflare account controls the relay, including its `.p8` keys.

**Known limits.**
- App Attest proves "a genuine Herdr app on a genuine iPhone", not "your phone": anyone who
  installs the app can register and push to *their own* phone. That's the point.
- App Attest proves a genuine app, not ownership of the APNs token: a genuine app could
  register any APNs token it knows. It would only let that app's send token push to the
  token's phone, within the limits, with the fixed text, and only for this app's topic.
- The attestation receipt is not sent to Apple for a fraud-risk metric.
- The `apple_validation_category_01` / `apple_bundle_version_01` values that newer iOS adds to
  attestations are parsed but not enforced (Apple added them in 2026; older iOS omits them).
- Per-IP limits are per address for IPv4 and per /64 for IPv6.
- A Live Activity push is not end-to-end encrypted (APNs needs the content state in the
  clear), which is why the relay accepts only counts there.

## How it works

- `src/index.ts`: routing, input checks, and the request flows.
- `src/appattest.ts`: attestation and assertion checks, following Apple's
  [Validating apps that connect to your server](https://developer.apple.com/documentation/devicecheck/validating-apps-that-connect-to-your-server).
- `src/trust.ts`: the trust anchors (Apple's root only).
- `src/challenge.ts`: stateless HMAC-signed challenges.
- `src/x509.ts`, `src/der.ts`, `src/cbor.ts`: minimal, strict parsers for what App Attest
  uses (hand-written, so the relay has **no runtime dependencies**; all crypto is WebCrypto).
- `src/apns.ts`: the APNs provider token and request.
- `src/validate.ts`: strict body validation and the APNs payloads.
- `src/objects.ts`: the Durable Objects.

### Storage: Durable Objects (SQLite-backed)

| Object | One per | Holds |
|---|---|---|
| `Device` | phone (device id) | public key, assertion counter, APNs + activity tokens (with when the phone last sent each, for the dead-token rule) and their dead flags, environment, name, SHA-256 of the send token, the per-token rate limit log; for the summed Live Activity, each Mac's latest counts by labelled token (at most one row per label; the original token can't report), the counts Macs report for other machines by owner id (at most 64) and what was last sent, with its alarm for the next send or a Mac dropping out |
| `Pointer` | lookup key: `tok:<sha256(send token)>`, `key:<App Attest key id>` | the device id it points to, and when |
| `Challenge` | *consumed* challenge | a "used" marker, deleted by an alarm a minute after the challenge expires |
| `IpLimiter` | client IP (IPv6: /64) | the per-IP rate limit log (deletes itself when idle) |
| `ApnsToken` | APNs environment | the current APNs provider token (JWT) |

Why Durable Objects rather than D1 or KV: the assertion counter, single-use challenges and rate
limits all need a read-check-write that two simultaneous requests can't both pass. A Durable
Object runs one request at a time, and its SQLite calls are synchronous, so each check-and-write
is atomic without locks. One object per device (not one global object) means no bottleneck, and
KV's eventual consistency would let a used challenge or a revoked token work again for a while.

**Challenges** are stateless: `rand(16) ‖ expiry ‖ HMAC-SHA256(CHALLENGE_HMAC_KEY, …)`. Issuing
one stores nothing, so `/v1/challenge` can't be used to fill storage; only a consumed challenge
leaves a short-lived marker.

**Pointers and crash safety.** The `Device` is the authority; pointers only find it. A push
hashes the token, looks up `tok:<hash>`, then the `Device` compares the hash in constant time,
so a stale pointer can only lead to a refusal. Rotation claims the new pointer, then commits the
new hash on the `Device`, then drops the old pointer. Revocation makes the `Device` a tombstone,
drops its pointers, then deletes it (the tombstone's alarm finishes the job after a crash). A
`key:` pointer to a revoked or missing device, older than a minute, is taken over by the next
registration of that key, so a crash never leaves a key that can't re-register.

**Expiry.** Each `Device` has an alarm: it deletes the device and its pointers 60 days after the
last registration or signed update, or 14 days after APNs called its token dead. Pushes don't
count, so the app needs to send a signed update at least every 60 days. Each per-Mac (labelled)
send token also expires on its own, 90 days after the phone last renewed it (`renew_tokens`,
sent when the phone reaches that Mac); the same alarm, set to whichever comes first, deletes it
and releases its pointer. A Mac's pushes never renew it. See CONTRACT.md "Labelled token expiry".

**Rate limits** are kept on the `Device`, so "per send token" is in practice "per phone":
rotating the token doesn't reset them.

**APNs provider token.** Apple wants one token per key reused for up to an hour, and answers
`429 TooManyProviderTokenUpdates` when a key's token changes too often. So one `ApnsToken`
object per environment is the only signer: it refreshes every 40 minutes, and concurrent
requests share one signing; its `iat` comes from the object's own clock. Each isolate keeps a
copy of the token until it's 40 minutes old, so the object is asked about once per isolate per
40 minutes. If APNs answers `403 ExpiredProviderToken` or `InvalidProviderToken`, the isolate
drops its copy and the object discards the stored token, so the next push signs a new one; that
forced re-sign happens at most once per 20 minutes per environment.

**Expiry vs. updates.** When a `Device`'s expiry alarm decides to delete it, it first turns the
device into a tombstone (synchronously, before anything else can run), then releases the
pointers, then deletes. An update arriving in between gets 404, never a 200 that the deletion
would then undo.

### Dependencies

Runtime: none. Dev only: `wrangler` (build, types, dry-run deploy), `vitest` and
`@cloudflare/vitest-plugin` (tests in the real Workers runtime; the successor of
`@cloudflare/vitest-pool-workers`, which is deprecated), `typescript`. Versions are pinned
exactly; `npm audit` is clean.

## Tests

```sh
npm --prefix relay install
npm --prefix relay test
npm --prefix relay run typecheck
```

What they cover: Apple's own published sample attestation (a **real** App Attest chain to the
**real** pinned Apple root) passes, and every way of changing it fails; a throwaway test root
(`test/fixtures.ts`) issues chains with each field broken, so every rejection path is exercised
with real signatures; assertions (signature, counter, replay); challenges (signature, expiry,
single use under concurrency, marker cleanup); registration, update, rotation, revocation,
and crashes between their steps; concurrent updates; device expiry; the shared provider token;
alert and Live Activity payloads; every rate limit; APNs answers (410 and BadDeviceToken →
gone, and the dead-token timestamp rule) with APNs mocked; the kill switch; the operator's revoke.

**Not tested here:** a real iPhone's attestation against the deployed relay, real APNs delivery,
and the Workers runtime talking HTTP/2 to APNs. Do those once after the first deploy.

**The test root never reaches the deployed Worker.** Production code imports its trust anchors
from `src/trust.ts` (Apple's root only). `vitest.config.ts` aliases that one module to
`test/trust-with-test-root.ts` for the tests; `wrangler deploy` doesn't read that config.

## Deploying

From a checkout of this repo:

```sh
cd relay
npm install
npx wrangler login   # or, without a browser: export CLOUDFLARE_API_TOKEN=<token>
```

For the token route, use a scoped, short-lived Cloudflare API token (Workers Scripts Write and
Account Settings Read) in place of `wrangler login`.

1. **App Attest capability.** In the Apple Developer portal → Certificates, Identifiers &
   Profiles → Identifiers → `com.kfiducia.kelpie`, enable **App Attest**, then regenerate the
   provisioning profiles. The app's entitlement is
   `com.apple.developer.devicecheck.appattest-environment` (`development` for debug builds,
   `production` for release); that part is in the app PR.
2. **Secrets** (seven). Keep the two APNs `.p8` keys in a secrets manager and pipe each one in:
   `wrangler secret put` reads the value from stdin, so nothing lands on disk or in argv
   (`<read-secret>` is your secrets manager's command that prints a stored value):

   ```sh
   <read-secret> <apns-sandbox-p8> |
     npx wrangler secret put APNS_KEY_SANDBOX_P8
   <read-secret> <apns-production-p8> |
     npx wrangler secret put APNS_KEY_PRODUCTION_P8
   openssl rand -base64 32 |
     npx wrangler secret put CHALLENGE_HMAC_KEY
   npx wrangler secret put APNS_KEY_SANDBOX_ID
   npx wrangler secret put APNS_KEY_PRODUCTION_ID
   npx wrangler secret put APNS_TEAM_ID
   npx wrangler secret put APNS_TOPIC
   ```

   The last four prompt for the value: the sandbox and production APNs key IDs (from the Apple
   Developer portal), the Apple team ID and the app's bundle ID. `CHALLENGE_HMAC_KEY` needn't be kept anywhere else: changing it only
   invalidates challenges issued in the last 5 minutes. (Setting secrets before the first
   deploy creates the Worker; that's fine.)
3. **Deploy.**

   ```sh
   npx wrangler deploy
   ```

   It serves at `https://kelpie-push.<account-subdomain>.workers.dev`. That's the value for
   `PushRelay.baseURL` in HerdrKit.

**Never add `routes` or a custom domain** to `wrangler.jsonc`: a hostname on kfiducia.com would
get its own certificate, which is published forever in Certificate Transparency logs. The
`workers.dev` hostname uses Cloudflare's certificate.

**Operating it** (health, the kill switch, revoking one phone, rotating the APNs key and the
other secrets): see `RUNBOOK.md`, kept in the development repository and not published.

After deploying, check with a real phone: register (sandbox build), push an alert and a Live
Activity update from a Mac, rotate, revoke. `npx wrangler tail` shows the logs live.
