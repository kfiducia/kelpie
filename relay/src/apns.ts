// Sending to APNs: an ES256 provider token (JWT) per key, and one HTTP/2 POST per push.
// https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns
// https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns
//
// The provider token is signed only by the ApnsToken Durable Object (one per environment), so
// all isolates share one token; each isolate keeps a copy until it is 40 minutes old.

import type { Environment } from "./appattest";
import { b64decode, b64urlEncode, hexEncode, sha256, utf8 } from "./encoding";

const HOSTS: Record<Environment, string> = {
  sandbox: "https://api.sandbox.push.apple.com",
  production: "https://api.push.apple.com",
};

/** Same as the ApnsToken object's refresh: well inside Apple's 60 minutes. */
const TOKEN_TTL_MS = 40 * 60 * 1000;

/**
 * How long one APNs request may take before it's abandoned (answered as unreachable, status 0).
 * A hung connection would otherwise hold a sender's request, and for the summed activity the
 * Device's send state, open until the runtime gives up.
 */
export const APNS_TIMEOUT_MS = 10_000;

export interface ApnsKey {
  keyId: string;
  teamId: string;
  p8: string;
}

export interface ProviderToken {
  jwt: string;
  /** When it was signed (its `iat`), epoch ms. */
  at: number;
}

export class ApnsConfigError extends Error {}

export function apnsKeyFromEnv(env: Env, environment: Environment): ApnsKey | null {
  const p8 = environment === "sandbox" ? env.APNS_KEY_SANDBOX_P8 : env.APNS_KEY_PRODUCTION_P8;
  const keyId = environment === "sandbox" ? env.APNS_KEY_SANDBOX_ID : env.APNS_KEY_PRODUCTION_ID;
  if (!p8 || !keyId || !env.APNS_TEAM_ID) return null;
  return { p8, keyId, teamId: env.APNS_TEAM_ID };
}

/** Identifies a key configuration without keeping the key itself around. */
export async function keyFingerprint(key: ApnsKey): Promise<string> {
  return hexEncode(await sha256(utf8(`${key.teamId}\n${key.keyId}\n${key.p8}`)));
}

async function importP8(p8: string): Promise<CryptoKey> {
  const m = p8.match(/-----BEGIN PRIVATE KEY-----([\s\S]+?)-----END PRIVATE KEY-----/);
  const der = m ? b64decode(m[1]!.replace(/\s+/g, "")) : null;
  if (!der) throw new ApnsConfigError("APNs key is not a PKCS#8 PEM");
  try {
    return await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  } catch {
    throw new ApnsConfigError("APNs key is not a P-256 private key");
  }
}

export async function signProviderToken(key: ApnsKey, now: number): Promise<ProviderToken> {
  const header = b64urlEncode(utf8(JSON.stringify({ alg: "ES256", kid: key.keyId })));
  const claims = b64urlEncode(utf8(JSON.stringify({ iss: key.teamId, iat: Math.floor(now / 1000) })));
  const signingInput = `${header}.${claims}`;
  // WebCrypto ECDSA signatures are already r‖s (IEEE P1363), which is what JWS ES256 wants.
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, await importP8(key.p8), utf8(signingInput));
  return { jwt: `${signingInput}.${b64urlEncode(new Uint8Array(sig))}`, at: now };
}

// Per-isolate copies of the shared token. Only resolved strings are kept (never a promise),
// and they derive only from the Worker's secrets, so nothing request-scoped is shared.
const local = new Map<Environment, ProviderToken>();

/** The shared provider token for `environment`, or null when the APNs secrets are missing or bad. */
export async function providerToken(env: Env, environment: Environment, now: number): Promise<ProviderToken | null> {
  const hit = local.get(environment);
  if (hit && now - hit.at < TOKEN_TTL_MS && hit.at <= now) return hit;
  const fresh = await env.APNS_TOKEN.getByName(environment).token(environment);
  if (fresh) local.set(environment, fresh);
  return fresh;
}

/**
 * APNs said `jwt` is expired or invalid: forget this isolate's copy and ask the ApnsToken
 * object to drop it (it re-signs at most once per 20 minutes). Returns whether it was dropped.
 */
export async function rejectProviderToken(env: Env, environment: Environment, jwt: string): Promise<boolean> {
  if (local.get(environment)?.jwt === jwt) local.delete(environment);
  return env.APNS_TOKEN.getByName(environment).invalidate(jwt);
}

export interface ApnsRequest {
  environment: Environment;
  deviceToken: string;
  topic: string;
  pushType: "alert" | "liveactivity";
  priority: 5 | 10;
  /** Unix seconds; 0 means "deliver once or drop". */
  expiration: number;
  payload: string;
}

export interface ApnsResult {
  /** HTTP status from APNs, or 0 when APNs couldn't be reached. */
  status: number;
  reason?: string;
  /**
   * On a 410: when APNs found the token no longer valid for the topic (epoch ms, APNs's
   * `timestamp`). A token registered after this is newer than APNs's verdict (see Device.markDead).
   */
  timestamp?: number;
}

export async function sendToApns(req: ApnsRequest, jwt: string): Promise<ApnsResult> {
  let res: Response;
  try {
    res = await fetch(`${HOSTS[req.environment]}/3/device/${req.deviceToken}`, {
      method: "POST",
      headers: {
        authorization: `bearer ${jwt}`,
        "apns-topic": req.topic,
        "apns-push-type": req.pushType,
        "apns-priority": String(req.priority),
        "apns-expiration": String(req.expiration),
        "content-type": "application/json",
      },
      body: req.payload,
      signal: AbortSignal.timeout(APNS_TIMEOUT_MS),
    });
  } catch {
    return { status: 0, reason: "Unreachable" };
  }
  if (res.status === 200) {
    await res.body?.cancel();
    return { status: 200 };
  }
  // APNs error bodies are tiny JSON ({"reason": "..."}); cap what we keep anyway.
  let reason: string | undefined;
  let timestamp: number | undefined;
  try {
    const text = (await res.text()).slice(0, 512);
    const parsed: unknown = JSON.parse(text);
    if (parsed && typeof parsed === "object") {
      if ("reason" in parsed && typeof parsed.reason === "string") reason = parsed.reason.slice(0, 64);
      if ("timestamp" in parsed && typeof parsed.timestamp === "number" && Number.isSafeInteger(parsed.timestamp) && parsed.timestamp > 0) {
        timestamp = parsed.timestamp;
      }
    }
  } catch {
    // No usable reason; the status still says what happened.
  }
  return timestamp === undefined ? { status: res.status, reason } : { status: res.status, reason, timestamp };
}
