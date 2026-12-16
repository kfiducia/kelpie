// Stateless challenges: rand(16) ‖ expiry (u64 big-endian, epoch ms) ‖ HMAC-SHA256(key, rand ‖ expiry),
// base64url without padding (56 bytes → 75 characters). Issuing stores nothing; consuming checks
// the MAC and expiry, then records a single-use "used" marker (the Challenge Durable Object).

import { b64decode, b64urlDecode, b64urlEncode, concat, randomBytes } from "./encoding";

export const CHALLENGE_TTL_MS = 5 * 60 * 1000;
export const CHALLENGE_BYTES = 16 + 8 + 32;
export const CHALLENGE_LENGTH = 75;

export class ChallengeConfigError extends Error {}

async function hmacKey(secret: string | undefined): Promise<CryptoKey> {
  const raw = secret ? b64decode(secret.trim()) : null;
  if (!raw || raw.length < 32) throw new ChallengeConfigError("CHALLENGE_HMAC_KEY must be base64 of at least 32 bytes");
  return crypto.subtle.importKey("raw", raw, { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
}

function expiryBytes(ms: number): Uint8Array {
  const out = new Uint8Array(8);
  new DataView(out.buffer).setBigUint64(0, BigInt(ms));
  return out;
}

export async function issueChallenge(secret: string | undefined, now: number): Promise<{ challenge: string; expires: number }> {
  const key = await hmacKey(secret);
  const expires = now + CHALLENGE_TTL_MS;
  const body = concat(randomBytes(16), expiryBytes(expires));
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", key, body));
  return { challenge: b64urlEncode(concat(body, mac)), expires };
}

/** The challenge's expiry if it is genuine and unexpired, else null. Does not mark it used. */
export async function checkChallenge(secret: string | undefined, challenge: string, now: number): Promise<number | null> {
  const key = await hmacKey(secret);
  const bytes = challenge.length === CHALLENGE_LENGTH ? b64urlDecode(challenge) : null;
  if (!bytes || bytes.length !== CHALLENGE_BYTES) return null;
  // crypto.subtle.verify compares the MAC in constant time.
  if (!(await crypto.subtle.verify("HMAC", key, bytes.subarray(24), bytes.subarray(0, 24)))) return null;
  const expires = Number(new DataView(bytes.buffer, bytes.byteOffset + 16, 8).getBigUint64(0));
  // A minute of slack for clock differences between Cloudflare locations.
  if (expires < now || expires > now + CHALLENGE_TTL_MS + 60_000) return null;
  return expires;
}
