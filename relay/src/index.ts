// Kelpie push relay. The HTTP API is specified in CONTRACT.md; the design is in README.md.
// Nothing here logs tokens, send tokens, payloads or keys.

import { AttestError, verifyAttestation } from "./appattest";
import { providerToken, rejectProviderToken, sendToApns } from "./apns";
import { ChallengeConfigError, checkChallenge, issueChallenge } from "./challenge";
import { b64decode, b64urlDecode, b64urlEncode, hexEncode, randomBytes, sha256, timingSafeEqual, utf8 } from "./encoding";
import { IP_LIMITS, POINTER_SETTLE_MS, type Authorized } from "./objects";
import { PAUSED_RETRY_AFTER_S, relayPaused } from "./pause";
import { trustAnchors } from "./trust";
import * as validate from "./validate";
import { BadRequest } from "./validate";

export { ApnsToken, Challenge, Device, IpLimiter, Pointer } from "./objects";

const MAX_REGISTRATION_BODY = 32 * 1024;
const MAX_UPDATE_BODY = 8 * 1024;
const MAX_PUSH_BODY = 8 * 1024;
const MAX_ASSERTION_HEADER = 4096;
const MAX_ADMIN_BODY = 1024;
/** What a sender waits after a stale APNs 410 (the phone's newer token is used next time). */
const STALE_RETRY_AFTER_S = 60;
/** ADMIN_TOKEN shorter than this counts as unset (the admin endpoint doesn't exist). */
const MIN_ADMIN_TOKEN = 32;

type ErrorKind =
  | "bad_request"
  | "not_found"
  | "method_not_allowed"
  | "too_large"
  | "bad_challenge"
  | "attestation_failed"
  | "bad_assertion"
  | "bad_signature"
  | "key_in_use"
  | "unauthorized"
  | "token_expired"
  | "gone"
  | "no_activity"
  | "summed_elsewhere"
  | "too_many_tokens"
  | "rate_limited"
  | "paused"
  | "apns_stale"
  | "internal";

function json(status: number, body: unknown, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store", ...headers },
  });
}

function error(status: number, kind: ErrorKind, message: string, extra: Record<string, unknown> = {}, headers: Record<string, string> = {}): Response {
  return json(status, { error: kind, message, ...extra }, headers);
}

function log(event: string, fields: Record<string, string | number | boolean | undefined> = {}): void {
  console.log(JSON.stringify({ event, ...fields }));
}

/** A relay configuration problem: logged in detail, answered with a generic 500. */
class ConfigError extends Error {}

/** The client's IP for per-IP limits; IPv6 is limited per /64, since anyone gets a whole /64. */
export function ipKey(ip: string | null): string {
  if (!ip) return "unknown";
  if (!ip.includes(":")) return ip;
  const [head, tail] = ip.toLowerCase().split("::", 2) as [string, string | undefined];
  const left = head ? head.split(":") : [];
  const right = tail ? tail.split(":") : [];
  if (right.some((p) => p.includes(".")) || left.some((p) => p.includes("."))) return ip; // embedded IPv4: rare, keep whole
  const groups = tail === undefined ? left : [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right];
  return `${groups.slice(0, 4).map((g) => g.replace(/^0+(?=.)/, "")).join(":")}::/64`;
}

async function ipLimit(request: Request, env: Env, bucket: keyof typeof IP_LIMITS | (keyof typeof IP_LIMITS)[], now: number): Promise<Response | null> {
  const stub = env.IP_LIMITER.getByName(`ip:${ipKey(request.headers.get("cf-connecting-ip"))}`);
  const taken = await stub.take(bucket, now);
  if (taken.ok) return null;
  return error(429, "rate_limited", "too many requests from this address", {}, { "retry-after": String(taken.retryAfterS) });
}

/** True once for a genuine, unexpired challenge: checks its MAC, then records it as used. */
async function consumeChallenge(env: Env, challenge: string, now: number): Promise<boolean> {
  const expires = await checkChallenge(env.CHALLENGE_HMAC_KEY, challenge, now);
  if (expires === null) return false;
  return env.CHALLENGE.getByName(challenge).markUsed(expires);
}

/**
 * Points `name` at `deviceId`. A pointer already held by another device is taken over only if
 * it is stale: older than a minute (so not a registration still in progress) and its device is
 * gone or revoked. That's what makes a crash between steps of revoke/expiry harmless.
 */
async function claimPointer(env: Env, name: string, deviceId: string, now: number): Promise<boolean> {
  const pointer = env.POINTER.getByName(name);
  const claimed = await pointer.claim(deviceId, now);
  if (claimed.ok) return true;
  if (now - claimed.at < POINTER_SETTLE_MS) return false;
  if (await env.DEVICE.getByName(claimed.current).live()) return false;
  return pointer.replace(claimed.current, deviceId, now);
}

async function handleChallenge(request: Request, env: Env, now: number): Promise<Response> {
  const limited = await ipLimit(request, env, "challenge", now);
  if (limited) return limited;
  const { challenge, expires } = await issueChallenge(env.CHALLENGE_HMAC_KEY, now);
  return json(200, { challenge, expires_ms: expires });
}

async function handleRegister(request: Request, env: Env, now: number): Promise<Response> {
  const limited = await ipLimit(request, env, "devices", now);
  if (limited) return limited;
  const body = await validate.readBody(request, MAX_REGISTRATION_BODY);
  if (!body) return error(413, "too_large", "body too large");
  const reg = validate.registration(validate.parseObject(body));

  if (!(await consumeChallenge(env, reg.challenge, now))) return error(400, "bad_challenge", "unknown, used or expired challenge");

  let publicKey: Uint8Array;
  try {
    ({ publicKey } = await verifyAttestation({
      attestation: reg.attestation,
      keyId: reg.keyId,
      clientDataHash: await sha256(utf8(reg.challenge)),
      appId: env.APP_ID,
      environment: reg.environment,
      now,
      roots: trustAnchors(),
    }));
  } catch (e) {
    if (e instanceof AttestError) {
      log("register_rejected", { reason: e.message });
      return error(400, "attestation_failed", e.message);
    }
    throw e;
  }

  // Only a verified attestation counts against the address's registrations: junk requests can't
  // use them up for real phones behind the same address (they still count against `devices`).
  const registering = await ipLimit(request, env, "register", now);
  if (registering) return registering;

  const deviceId = b64urlEncode(randomBytes(16));
  const keyIdHex = hexEncode(reg.keyId);
  // Apple: make sure an attested key isn't already associated with another device.
  if (!(await claimPointer(env, `key:${keyIdHex}`, deviceId, now))) return error(409, "key_in_use", "this App Attest key is already registered");

  const sendToken = randomBytes(32);
  const sendTokenHash = await sha256(sendToken);
  try {
    // Pointer first, then the Device: until the Device exists the pointer leads nowhere.
    if (!(await env.POINTER.getByName(`tok:${hexEncode(sendTokenHash)}`).claim(deviceId, now)).ok) throw new Error("send token collision");
    const created = await env.DEVICE.getByName(deviceId).create({
      deviceId,
      keyIdHex,
      publicKey,
      apnsToken: reg.apnsToken,
      environment: reg.environment,
      name: reg.name,
      sendTokenHash,
      now,
    });
    if (!created) throw new Error("device id collision");
  } catch (e) {
    await env.POINTER.getByName(`tok:${hexEncode(sendTokenHash)}`).release(deviceId);
    await env.POINTER.getByName(`key:${keyIdHex}`).release(deviceId);
    throw e;
  }
  log("registered", { environment: reg.environment });
  return json(201, { device_id: deviceId, send_token: b64urlEncode(sendToken) });
}

async function handleUpdate(request: Request, env: Env, deviceId: string, now: number): Promise<Response> {
  const limited = await ipLimit(request, env, "devices", now);
  if (limited) return limited;
  const header = request.headers.get("x-herdr-assertion");
  const assertion = header && header.length <= MAX_ASSERTION_HEADER ? b64decode(header) : null;
  if (!assertion || assertion.length === 0) return error(400, "bad_assertion", "X-Herdr-Assertion must be a base64 assertion");
  const body = await validate.readBody(request, MAX_UPDATE_BODY);
  if (!body) return error(413, "too_large", "body too large");
  const change = validate.update(validate.parseObject(body));

  if (!(await consumeChallenge(env, change.challenge, now))) return error(400, "bad_challenge", "unknown, used or expired challenge");

  const device = env.DEVICE.getByName(deviceId);
  const refused = (result: { error: string; message: string }): Response => {
    if (result.error === "not_found") return error(404, "not_found", "unknown device");
    if (result.error === "too_many_tokens") return error(409, "too_many_tokens", result.message);
    log("update_rejected", { reason: result.message });
    // 401 only when the signature doesn't verify; a stale counter or malformed assertion is 400.
    if (result.error === "bad_signature") return error(401, "bad_signature", result.message);
    return error(400, "bad_assertion", result.message);
  };

  // Rotation or issued labels, step 1: point each new token's hash at the device before the
  // Device commits it. Only for a request whose assertion verifies, so a forged one creates no
  // pointer objects.
  const count = change.issueTokens?.length ?? (change.rotate && !change.revoke ? 1 : 0);
  if (count > 0) {
    const checked = await device.check(assertion, body, env.APP_ID);
    if (!checked.ok) return refused(checked);
  }
  const sendTokens = Array.from({ length: count }, () => randomBytes(32));
  const newHashes = await Promise.all(sendTokens.map((t) => sha256(t)));
  const newPointers = newHashes.map((h) => env.POINTER.getByName(`tok:${hexEncode(h)}`));
  const releaseNew = async () => {
    for (const p of newPointers) await p.release(deviceId);
  };
  for (const p of newPointers) {
    if (!(await p.claim(deviceId, now)).ok) {
      await releaseNew();
      throw new Error("send token collision");
    }
  }

  const { challenge: _, ...rest } = change;
  // Step 2: the Device verifies and commits (the new token works from here, the old one stops).
  let result: Awaited<ReturnType<typeof device.update>>;
  try {
    result = await device.update(assertion, body, env.APP_ID, rest, newHashes.length ? newHashes : null, now);
  } catch (e) {
    // Nobody will ever see the new tokens (this request fails), so their pointers can go. If the
    // Device did commit before the failure, the phone's next push gets 401 and it rotates again.
    await releaseNew();
    throw e;
  }
  if (!result.ok) {
    await releaseNew();
    return refused(result);
  }

  if (result.revoked) {
    await finishRevoke(env, deviceId, { oldTokenHash: result.oldTokenHash, ...result.revoked });
    log("revoked");
    return json(200, {});
  }
  // APNs called the phone's alert token dead and the relay deleted it: the phone fetches a fresh
  // one from iOS and sends it (even the same one), which brings its alerts back. Only when true.
  const dead = result.apnsDead ? { apns_token_dead: true } : {};
  // Step 3: drop the pointer of a token that stopped working (if this never happens, the Device
  // still rejects it).
  for (const hash of result.releasedHashes ?? []) await env.POINTER.getByName(`tok:${hash}`).release(deviceId);
  if (change.issueTokens !== undefined) {
    log("tokens_issued", { count: change.issueTokens.length, replaced: result.releasedHashes?.length ?? 0 });
    const issued: Record<string, string> = {};
    change.issueTokens.forEach((l, i) => (issued[l] = b64urlEncode(sendTokens[i]!)));
    return json(200, { send_tokens: issued, expires_ms: result.expires ?? {}, ...dead });
  }
  if (change.renewTokens !== undefined) {
    const renewed = result.found ?? {};
    log("tokens_renewed", { count: Object.values(renewed).filter(Boolean).length, expired: result.releasedHashes?.length ?? 0 });
    return json(200, { renewed, expires_ms: result.expires ?? {}, ...dead });
  }
  if (change.revokeTokens !== undefined) {
    log("tokens_revoked", { count: Object.values(result.found ?? {}).filter(Boolean).length });
    return json(200, { revoked: result.found ?? {}, ...dead });
  }
  if (sendTokens[0]) {
    await env.POINTER.getByName(`tok:${result.oldTokenHash}`).release(deviceId);
    log("rotated");
    return json(200, { send_token: b64urlEncode(sendTokens[0]), ...dead });
  }
  return json(200, { ...dead });
}

/**
 * After a Device became a tombstone (the phone's revoke, or the operator's): release its pointers,
 * then delete it. A crash in between leaves pointers to a dead device, which claimPointer replaces
 * and the tombstone's own alarm cleans up.
 */
async function finishRevoke(env: Env, deviceId: string, r: { oldTokenHash: string; keyIdHex: string; labelHashes: string[] }): Promise<void> {
  await env.POINTER.getByName(`tok:${r.oldTokenHash}`).release(deviceId);
  for (const hash of r.labelHashes) await env.POINTER.getByName(`tok:${hash}`).release(deviceId);
  await env.POINTER.getByName(`key:${r.keyIdHex}`).release(deviceId);
  await env.DEVICE.getByName(deviceId).finishRevoke();
}

/**
 * `POST /v1/admin/revoke` (RUNBOOK.md): the operator deletes one phone's registration, with every
 * send token it holds, given any of its send tokens (from a Mac's device record) or its device id.
 * Only with the optional ADMIN_TOKEN secret set; without it the endpoint doesn't exist (404). The
 * phone notices at its next signed update (404) and registers afresh.
 */
/** The configured ADMIN_TOKEN, trimmed, or null when it's unset or too short to count. */
function adminToken(env: Env): string | null {
  const secret = (env as Env & { ADMIN_TOKEN?: unknown }).ADMIN_TOKEN;
  return typeof secret === "string" && secret.trim().length >= MIN_ADMIN_TOKEN ? secret.trim() : null;
}

async function handleAdminRevoke(request: Request, env: Env, now: number): Promise<Response> {
  const secret = adminToken(env);
  if (!secret) return error(404, "not_found", "no such endpoint");
  const limited = await ipLimit(request, env, "admin", now);
  if (limited) return limited;
  const given = request.headers.get("authorization")?.match(/^Bearer (\S{1,512})$/)?.[1];
  // Hashes compared, so the lengths match and the comparison is constant time.
  if (!given || !timingSafeEqual(await sha256(utf8(given)), await sha256(utf8(secret)))) {
    log("admin_rejected");
    return error(401, "unauthorized", "admin token required");
  }
  const body = await validate.readBody(request, MAX_ADMIN_BODY);
  if (!body) return error(413, "too_large", "body too large");
  const target = validate.adminRevoke(validate.parseObject(body));
  let deviceId = target.deviceId;
  if (target.sendToken) deviceId = (await env.POINTER.getByName(`tok:${hexEncode(await sha256(b64urlDecode(target.sendToken)!))}`).get()) ?? undefined;
  if (!deviceId) return error(404, "not_found", "unknown device");
  const revoked = await env.DEVICE.getByName(deviceId).adminRevoke(now);
  if (!revoked) return error(404, "not_found", "unknown device");
  await finishRevoke(env, deviceId, revoked);
  log("admin_revoked", { tokens: revoked.labelHashes.length + 1 });
  return json(200, { revoked: true });
}

/** A push the Device refused, as the contract's answer. */
function refusedPush(refused: Extract<Authorized, { ok: false }>): Response {
  switch (refused.error) {
    case "unauthorized":
      return error(401, "unauthorized", "unknown or revoked send token");
    case "token_expired":
      // 401 like a revoked token, so a sender treats it the same (stop using it); the kind says why.
      return error(401, "token_expired", "this send token expired: the phone hasn't renewed it for 90 days");
    case "gone":
      return error(410, "gone", "the phone's push token is no longer valid");
    case "no_activity":
      return error(409, "no_activity", "the phone has no Live Activity token");
    case "summed_elsewhere":
      // Not terminal, and no `apns` field: the token and the activity are fine; this Mac's counts
      // join the sum once the phone gives it its own token.
      return error(409, "summed_elsewhere", "the phone's Live Activity is summed from per-Mac reports; the original send token can't send unsummed totals meanwhile");
    case "rate_limited":
      return error(429, "rate_limited", "too many pushes for this token", {}, { "retry-after": String(refused.retryAfterS) });
  }
}

async function handlePush(request: Request, env: Env, now: number): Promise<Response> {
  // The kill switch, before anything else: a paused relay does no work for a push at all.
  if (relayPaused(env)) {
    return error(503, "paused", "the relay is paused; nothing is sent to APNs for now", {}, { "retry-after": String(PAUSED_RETRY_AFTER_S) });
  }
  const auth = request.headers.get("authorization")?.match(/^Bearer ([A-Za-z0-9_-]{43})$/);
  const token = auth?.[1];
  if (!token || !validate.isSendToken(token)) return error(401, "unauthorized", "missing or malformed send token");
  const limited = await ipLimit(request, env, "push", now);
  if (limited) return limited;
  const body = await validate.readBody(request, MAX_PUSH_BODY);
  if (!body) return error(413, "too_large", "body too large");
  const push = validate.push(validate.parseObject(body), now);

  // send_token_hash = SHA-256 of the token's 32 bytes, as stored at registration and rotation.
  const tokenHash = await sha256(b64urlDecode(token)!);
  const deviceId = await env.POINTER.getByName(`tok:${hexEncode(tokenHash)}`).get();
  if (!deviceId) return error(401, "unauthorized", "unknown or revoked send token");
  const device = env.DEVICE.getByName(deviceId);

  if (push.report) {
    // One Mac's own counts: the device stores them under this token and sends the phone the sum.
    const reported = await device.report(tokenHash, push.report, now);
    if (!reported.ok && reported.error === "needs_own_token") {
      // herdr-app takes a 400 to a summed report as "send unsummed totals instead", as before.
      return error(400, "bad_request", "scope mac needs a per-Mac send token, not the original one");
    }
    if (!reported.ok) return refusedPush(reported);
    log("activity_report", { apns: reported.apns });
    return json(200, reported.apns === undefined ? { summed: true } : { summed: true, apns: reported.apns });
  }

  const granted = await device.authorize(tokenHash, push.kind, now);
  if (!granted.ok) return refusedPush(granted);

  if (!env.APNS_TOPIC) throw new ConfigError("APNS_TOPIC is not set");
  const jwt = await providerToken(env, granted.environment, now);
  if (!jwt) throw new ConfigError(`APNs ${granted.environment} key secrets are missing or invalid`);
  const result = await sendToApns(
    {
      environment: granted.environment,
      deviceToken: granted.token,
      topic: push.kind === "alert" ? env.APNS_TOPIC : `${env.APNS_TOPIC}.push-type.liveactivity`,
      pushType: push.kind === "alert" ? "alert" : "liveactivity",
      priority: push.priority,
      expiration: push.expiration,
      payload: push.payload,
    },
    jwt.jwt,
  );
  log("push", { kind: push.kind, environment: granted.environment, apns: result.status, reason: result.reason });

  if (result.status === 200) return json(200, { apns: 200 });
  const extra = { apns: result.status, reason: result.reason ?? "" };
  if (result.status === 410 || (result.status === 400 && result.reason === "BadDeviceToken")) {
    if (await device.markDead(push.kind, granted.token, result.timestamp, now)) {
      return error(410, "gone", "the phone's push token is no longer valid", extra);
    }
    // The phone stored this token value after APNs's verdict, or replaced it meanwhile: not dead,
    // so not 410 (a sender would stop for good). A 503 with Retry-After and an error kind, and no
    // `apns` field: herdr-app maps a body's `apns` status as APNs's own answer (410 would be Dead).
    log("apns_gone_ignored", { kind: push.kind });
    return error(503, "apns_stale", "APNs refused a token the phone has replaced since; try again later", {}, { "retry-after": String(STALE_RETRY_AFTER_S) });
  }
  if (result.status === 429) return json(429, extra, { "retry-after": "60" });
  if (result.status === 403 && (result.reason === "ExpiredProviderToken" || result.reason === "InvalidProviderToken")) {
    // Our token is stale or wrong (e.g. the key was rotated): drop it so the next push re-signs.
    const dropped = await rejectProviderToken(env, granted.environment, jwt.jwt);
    log("provider_token_rejected", { environment: granted.environment, reason: result.reason, dropped });
  }
  // 401/403 mean the relay's own provider token is wrong, and 0 that APNs was unreachable:
  // relay faults, so 502 and the sender retries. Other 4xx/5xx answers are mirrored as they are.
  if (result.status === 401 || result.status === 403 || result.status < 400 || result.status > 599) return json(502, extra);
  return json(result.status, extra);
}

const DEVICE_PATH = /^\/v1\/devices\/([^/]+)$/;

export default {
  async fetch(request, env): Promise<Response> {
    const url = new URL(request.url);
    const now = Date.now();
    try {
      if (url.pathname === "/v1/health") {
        // No storage, no Durable Object: safe to poll. Says whether the kill switch is on.
        if (request.method !== "GET") return error(405, "method_not_allowed", "use GET", {}, { allow: "GET" });
        return json(200, { ok: true, paused: relayPaused(env) });
      }
      const route =
        url.pathname === "/v1/challenge" ||
        url.pathname === "/v1/devices" ||
        url.pathname === "/v1/push" ||
        url.pathname === "/v1/admin/revoke" ||
        DEVICE_PATH.test(url.pathname);
      if (!route) return error(404, "not_found", "no such endpoint");
      // Without a usable ADMIN_TOKEN the admin endpoint doesn't exist, whatever the method: a 405
      // would say it does.
      if (url.pathname === "/v1/admin/revoke" && !adminToken(env)) return error(404, "not_found", "no such endpoint");
      if (request.method !== "POST") return error(405, "method_not_allowed", "use POST", {}, { allow: "POST" });
      if (url.pathname === "/v1/challenge") return await handleChallenge(request, env, now);
      if (url.pathname === "/v1/devices") return await handleRegister(request, env, now);
      if (url.pathname === "/v1/push") return await handlePush(request, env, now);
      if (url.pathname === "/v1/admin/revoke") return await handleAdminRevoke(request, env, now);
      const id = url.pathname.match(DEVICE_PATH)![1]!;
      if (!validate.DEVICE_ID.test(id)) return error(404, "not_found", "unknown device");
      return await handleUpdate(request, env, id, now);
    } catch (e) {
      if (e instanceof BadRequest) return error(400, "bad_request", e.message);
      if (e instanceof ConfigError || e instanceof ChallengeConfigError) {
        log("misconfigured", { detail: e.message });
      } else {
        log("internal_error", { name: e instanceof Error ? e.name : "unknown", message: e instanceof Error ? e.message : undefined });
      }
      return error(500, "internal", "internal error");
    }
  },
} satisfies ExportedHandler<Env>;
