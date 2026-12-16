// Kelpie push relay. The HTTP API is specified in CONTRACT.md; the design is in README.md.
// Nothing here logs tokens, send tokens, payloads or keys.

import { AttestError, verifyAttestation } from "./appattest";
import { providerToken, rejectProviderToken, sendToApns } from "./apns";
import { ChallengeConfigError, checkChallenge, issueChallenge } from "./challenge";
import { b64decode, b64urlDecode, b64urlEncode, hexEncode, randomBytes, sha256, utf8 } from "./encoding";
import { IP_LIMITS, POINTER_SETTLE_MS } from "./objects";
import { trustAnchors } from "./trust";
import * as validate from "./validate";
import { BadRequest } from "./validate";

export { ApnsToken, Challenge, Device, IpLimiter, Pointer } from "./objects";

const MAX_REGISTRATION_BODY = 32 * 1024;
const MAX_UPDATE_BODY = 8 * 1024;
const MAX_PUSH_BODY = 8 * 1024;
const MAX_ASSERTION_HEADER = 4096;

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
  | "gone"
  | "no_activity"
  | "rate_limited"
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

async function ipLimit(request: Request, env: Env, bucket: keyof typeof IP_LIMITS, now: number): Promise<Response | null> {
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

  // Rotation, step 1: point the new token's hash at the device before the Device commits it.
  const rotating = change.rotate && !change.revoke;
  const sendToken = rotating ? randomBytes(32) : null;
  const newHash = sendToken ? await sha256(sendToken) : null;
  const newPointer = newHash ? env.POINTER.getByName(`tok:${hexEncode(newHash)}`) : null;
  if (newPointer && !(await newPointer.claim(deviceId, now)).ok) throw new Error("send token collision");

  const { challenge: _, ...rest } = change;
  const device = env.DEVICE.getByName(deviceId);
  // Step 2: the Device verifies and commits (the new token works from here, the old one stops).
  let result: Awaited<ReturnType<typeof device.update>>;
  try {
    result = await device.update(assertion, body, env.APP_ID, rest, newHash, now);
  } catch (e) {
    // Nobody will ever see the new token (this request fails), so its pointer can go. If the
    // Device did commit before the failure, the phone's next push gets 401 and it rotates again.
    await newPointer?.release(deviceId);
    throw e;
  }
  if (!result.ok) {
    await newPointer?.release(deviceId);
    if (result.error === "not_found") return error(404, "not_found", "unknown device");
    log("update_rejected", { reason: result.message });
    // 401 only when the signature doesn't verify; a stale counter or malformed assertion is 400.
    if (result.error === "bad_signature") return error(401, "bad_signature", result.message);
    return error(400, "bad_assertion", result.message);
  }

  if (result.revoked) {
    // The Device is a tombstone now (refuses everything). Release its pointers, then delete it.
    // A crash in between leaves pointers to a dead device, which claimPointer replaces.
    await env.POINTER.getByName(`tok:${result.oldTokenHash}`).release(deviceId);
    await env.POINTER.getByName(`key:${result.revoked.keyIdHex}`).release(deviceId);
    await device.finishRevoke();
    log("revoked");
    return json(200, {});
  }
  if (sendToken) {
    // Step 3: drop the old pointer (if this never happens, the Device still rejects the old token).
    await env.POINTER.getByName(`tok:${result.oldTokenHash}`).release(deviceId);
    log("rotated");
    return json(200, { send_token: b64urlEncode(sendToken) });
  }
  return json(200, {});
}

async function handlePush(request: Request, env: Env, now: number): Promise<Response> {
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
  const granted = await device.authorize(tokenHash, push.kind, now);
  if (!granted.ok) {
    switch (granted.error) {
      case "unauthorized":
        return error(401, "unauthorized", "unknown or revoked send token");
      case "gone":
        return error(410, "gone", "the phone's push token is no longer valid");
      case "no_activity":
        return error(409, "no_activity", "the phone has no Live Activity token");
      case "rate_limited":
        return error(429, "rate_limited", "too many pushes for this token", {}, { "retry-after": String(granted.retryAfterS) });
    }
  }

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
    await device.markDead(push.kind, granted.token, now);
    return error(410, "gone", "the phone's push token is no longer valid", extra);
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
      const route =
        url.pathname === "/v1/challenge" || url.pathname === "/v1/devices" || url.pathname === "/v1/push" || DEVICE_PATH.test(url.pathname);
      if (!route) return error(404, "not_found", "no such endpoint");
      if (request.method !== "POST") return error(405, "method_not_allowed", "use POST", {}, { allow: "POST" });
      if (url.pathname === "/v1/challenge") return await handleChallenge(request, env, now);
      if (url.pathname === "/v1/devices") return await handleRegister(request, env, now);
      if (url.pathname === "/v1/push") return await handlePush(request, env, now);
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
