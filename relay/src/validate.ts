// Strict validation of every request body, and the APNs payloads built from them.
// Unknown keys are rejected everywhere so a client can't smuggle fields through.

import type { Environment } from "./appattest";
import { CHALLENGE_BYTES, CHALLENGE_LENGTH } from "./challenge";
import { b64decode, b64urlDecode, hexDecode } from "./encoding";

export class BadRequest extends Error {}

type Json = Record<string, unknown>;

/** Reads at most `max` bytes of body; null when it's larger. */
export async function readBody(request: Request, max: number): Promise<Uint8Array | null> {
  const declared = request.headers.get("content-length");
  if (declared !== null && (!/^\d+$/.test(declared) || Number(declared) > max)) return null;
  if (!request.body) return new Uint8Array(0);
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > max) {
      await reader.cancel();
      return null;
    }
    chunks.push(value);
  }
  const out = new Uint8Array(total);
  let o = 0;
  for (const c of chunks) {
    out.set(c, o);
    o += c.byteLength;
  }
  return out;
}

export function parseObject(bytes: Uint8Array): Json {
  let value: unknown;
  try {
    value = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes));
  } catch {
    throw new BadRequest("body is not valid JSON");
  }
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new BadRequest("body must be a JSON object");
  return value as Json;
}

function onlyKeys(obj: Json, allowed: string[], where: string): void {
  for (const k of Object.keys(obj)) if (!allowed.includes(k)) throw new BadRequest(`unexpected field ${where}${k}`);
}

function str(obj: Json, key: string): string {
  const v = obj[key];
  if (typeof v !== "string") throw new BadRequest(`${key} must be a string`);
  return v;
}

/** A /v1/challenge value: base64url (no padding) of exactly 56 bytes (see challenge.ts). */
export function challenge(obj: Json): string {
  const v = str(obj, "challenge");
  if (v.length !== CHALLENGE_LENGTH || b64urlDecode(v)?.length !== CHALLENGE_BYTES) throw new BadRequest("challenge is malformed");
  return v;
}

/** A send token: base64url of exactly 32 bytes. */
export function isSendToken(v: string): boolean {
  return v.length === 43 && b64urlDecode(v)?.length === 32;
}

export const DEVICE_ID = /^[A-Za-z0-9_-]{22}$/;

function pushToken(obj: Json, key: string): string {
  const v = str(obj, key);
  // Device tokens are 32 bytes today and Live Activity tokens longer; Apple says not to hardcode
  // the size, so accept 16..256 bytes of hex.
  if (v.length < 32 || v.length > 512 || !hexDecode(v)) throw new BadRequest(`${key} must be hex`);
  return v.toLowerCase();
}

function environment(obj: Json): Environment {
  const v = obj.environment;
  if (v !== "sandbox" && v !== "production") throw new BadRequest("environment must be sandbox or production");
  return v;
}

const CONTROL = /[\u0000-\u001f\u007f-\u009f\u2028\u2029]/;

export interface Registration {
  keyId: Uint8Array;
  attestation: Uint8Array;
  challenge: string;
  apnsToken: string;
  environment: Environment;
  name: string;
}

export function registration(obj: Json): Registration {
  onlyKeys(obj, ["key_id", "attestation", "challenge", "apns_token", "environment", "name"], "");
  const keyId = b64decode(str(obj, "key_id"));
  if (keyId?.length !== 32) throw new BadRequest("key_id must be base64 of 32 bytes");
  const attestation = b64decode(str(obj, "attestation"));
  if (!attestation || attestation.length === 0 || attestation.length > 16384) throw new BadRequest("attestation must be base64 (at most 16 KiB)");
  const name = obj.name === undefined ? "" : str(obj, "name");
  if ([...name].length > 64 || CONTROL.test(name)) throw new BadRequest("name must be at most 64 printable characters");
  return {
    keyId,
    attestation,
    challenge: challenge(obj),
    apnsToken: pushToken(obj, "apns_token"),
    environment: environment(obj),
    name,
  };
}

/** A labelled send token's label: the phone's own opaque name for one Mac (never a hostname). */
export const TOKEN_LABEL = /^[A-Za-z0-9._-]{1,64}$/;
/** The device's original send token (from registration or `rotate`), as a label to revoke. */
export const LEGACY_LABEL = "legacy";

export interface Update {
  challenge: string;
  apnsToken?: string;
  /** null clears the stored activity token. */
  activityToken?: string | null;
  rotate: boolean;
  revoke: boolean;
  /** Issue (or re-issue, replacing the old one) the send token for each label. */
  issueTokens?: string[];
  /** Revoke the send token for each label (`legacy`: the original one). */
  revokeTokens?: string[];
  /** Restart each label's 90 days: the phone reached that Mac (`legacy` never expires, so can't be renewed). */
  renewTokens?: string[];
}

/** At most this many labels in one issue_tokens, revoke_tokens or renew_tokens. */
export const MAX_LABELS_PER_UPDATE = 16;

function labels(obj: Json, key: string): string[] {
  const v = obj[key];
  if (!Array.isArray(v) || v.length === 0 || v.length > MAX_LABELS_PER_UPDATE) {
    throw new BadRequest(`${key} must be an array of 1-${MAX_LABELS_PER_UPDATE} labels`);
  }
  for (const l of v) if (typeof l !== "string" || !TOKEN_LABEL.test(l)) throw new BadRequest(`${key} labels must be 1-64 of [A-Za-z0-9._-]`);
  if (new Set(v).size !== v.length) throw new BadRequest(`${key} labels must be unique`);
  return v as string[];
}

export function update(obj: Json): Update {
  onlyKeys(obj, ["challenge", "apns_token", "activity_token", "rotate", "revoke", "issue_tokens", "revoke_tokens", "renew_tokens"], "");
  const out: Update = { challenge: challenge(obj), rotate: false, revoke: false };
  if (obj.apns_token !== undefined) out.apnsToken = pushToken(obj, "apns_token");
  if (obj.activity_token === null) out.activityToken = null;
  else if (obj.activity_token !== undefined) out.activityToken = pushToken(obj, "activity_token");
  for (const k of ["rotate", "revoke"] as const) {
    if (obj[k] !== undefined && typeof obj[k] !== "boolean") throw new BadRequest(`${k} must be a boolean`);
    out[k] = obj[k] === true;
  }
  if (obj.issue_tokens !== undefined) {
    out.issueTokens = labels(obj, "issue_tokens");
    if (out.issueTokens.includes(LEGACY_LABEL)) throw new BadRequest(`issue_tokens can't include ${LEGACY_LABEL}; use rotate`);
  }
  if (obj.revoke_tokens !== undefined) out.revokeTokens = labels(obj, "revoke_tokens");
  if (obj.renew_tokens !== undefined) {
    out.renewTokens = labels(obj, "renew_tokens");
    if (out.renewTokens.includes(LEGACY_LABEL)) throw new BadRequest(`renew_tokens can't include ${LEGACY_LABEL}; it doesn't expire`);
  }
  // One labelled-token operation per request, and not with rotate or revoke: each answers
  // differently. (rotate with revoke stays allowed, as before: revoke wins.)
  const labelled = [out.issueTokens, out.revokeTokens, out.renewTokens].filter((l) => l !== undefined).length;
  if (labelled > 1 || (labelled === 1 && (out.rotate || out.revoke))) {
    throw new BadRequest("at most one of rotate, revoke, issue_tokens, revoke_tokens and renew_tokens");
  }
  return out;
}

/** `POST /v1/admin/revoke`: exactly one of a send token (any of the device's) or a device id. */
export function adminRevoke(obj: Json): { sendToken?: string; deviceId?: string } {
  onlyKeys(obj, ["send_token", "device_id"], "");
  if ((obj.send_token === undefined) === (obj.device_id === undefined)) throw new BadRequest("give exactly one of send_token and device_id");
  if (obj.send_token !== undefined) {
    const t = str(obj, "send_token");
    if (!isSendToken(t)) throw new BadRequest("send_token must be base64url of 32 bytes");
    return { sendToken: t };
  }
  const id = str(obj, "device_id");
  if (!DEVICE_ID.test(id)) throw new BadRequest("device_id is malformed");
  return { deviceId: id };
}

const CATEGORIES = ["HERDR_PERMISSION", "HERDR_QUESTION", "HERDR_INFO", ""];
const CT_BYTES = 1568; // ML-KEM-1024 ciphertext
const BOX_MAX = 3000;
const PAYLOAD_MAX = 4096; // APNs limit for alerts and Live Activity updates
/** Visible text the relay always uses; the notification service extension replaces it. */
export const ALERT_TEXT = { title: "Kelpie", body: "An agent needs you" } as const;

/** A Live Activity's three counts (the content-state without `top` and `updatedMs`). */
export interface Counts {
  needsYou: number;
  working: number;
  done: number;
}

/** `scope` on an activity push: these are one Mac's own counts, for the relay to sum (CONTRACT.md). */
export const SCOPE_MAC = "mac";

/** The most entries in one report's `others`, and the most the relay keeps per phone. */
export const MAX_OWNERS = 64;

/** A machine's owner id: 32 hex characters of a hash the sender computes (CONTRACT.md). */
const OWNER_ID = /^[0-9a-f]{32}$/;

/** What one Mac reports: its own counts, its owner id, and those of machines it reports for. */
export interface Report extends Counts {
  owner?: string;
  others?: (Counts & { owner: string })[];
}

function isCount(v: unknown): v is number {
  return typeof v === "number" && Number.isInteger(v) && v >= 0 && v <= 10000;
}

function ownerId(v: unknown, where: string): string {
  if (typeof v !== "string" || !OWNER_ID.test(v)) throw new BadRequest(`${where} must be 32 lowercase hex characters`);
  return v;
}

function otherCounts(v: unknown): Counts & { owner: string } {
  if (!v || typeof v !== "object" || Array.isArray(v)) throw new BadRequest("others must be a list of objects");
  const o = v as Json;
  onlyKeys(o, ["owner", "needsYou", "working", "done"], "others.");
  for (const k of ["needsYou", "working", "done"]) {
    if (!isCount(o[k])) throw new BadRequest(`others.${k} must be an integer 0-10000`);
  }
  return { owner: ownerId(o.owner, "others.owner"), needsYou: o.needsYou as number, working: o.working as number, done: o.done as number };
}

export interface Push {
  kind: "alert" | "activity";
  priority: 5 | 10;
  /** Unix seconds for apns-expiration. */
  expiration: number;
  payload: string;
  /**
   * `scope: "mac"`: one Mac's own counts. The relay stores them under that Mac's token and sends
   * the phone the sum over its Macs (Device.report) instead of passing `payload` on.
   */
  report?: Report;
}

/**
 * Who put these counts together (`sum`: the relay, over the phone's Macs; `mac`: one sender, passed
 * on) and when the relay sent them (ms), so the phone's log can say where a number came from.
 */
export interface Stamp {
  src: "sum" | "mac";
  sentMs: number;
}

/** The APNs payload of a Live Activity update or end. `top` is always null (counts only). */
export function activityPayload(
  event: "update" | "end",
  counts: Counts,
  updatedMs: number,
  nowS: number,
  dates: { stale?: number; dismissal?: number },
  stamp: Stamp,
): string {
  const aps: Json = {
    timestamp: nowS,
    event,
    "content-state": { needsYou: counts.needsYou, working: counts.working, done: counts.done, top: null, updatedMs, src: stamp.src, sentMs: stamp.sentMs },
  };
  if (dates.stale !== undefined) aps["stale-date"] = dates.stale;
  if (dates.dismissal !== undefined) aps["dismissal-date"] = dates.dismissal;
  return JSON.stringify({ aps });
}

function priority(obj: Json, fallback: 5 | 10): 5 | 10 {
  if (obj.priority === undefined) return fallback;
  if (obj.priority !== 5 && obj.priority !== 10) throw new BadRequest("priority must be 5 or 10");
  return obj.priority;
}

function unixSeconds(obj: Json, key: string): number | undefined {
  const v = obj[key];
  if (v === undefined) return undefined;
  if (typeof v !== "number" || !Number.isInteger(v) || v < 0 || v > 0xffffffff) throw new BadRequest(`${key} must be unix seconds`);
  return v;
}

/** content_state.updatedMs must be this close to the relay's clock. */
const UPDATED_WINDOW_MS = 24 * 60 * 60 * 1000;

/** How long APNs keeps an undelivered alert for an offline phone. */
const ALERT_EXPIRY_S = 24 * 60 * 60;
/** Same as the sender's ACTIVITY_STALE_S: an activity update older than this is stale. */
export const ACTIVITY_EXPIRY_S = 15 * 60;

export function push(obj: Json, nowMs: number): Push {
  const nowS = Math.floor(nowMs / 1000);
  if (obj.kind === "alert") {
    onlyKeys(obj, ["kind", "sealed", "category", "thread", "priority"], "");
    const sealed = obj.sealed;
    if (!sealed || typeof sealed !== "object" || Array.isArray(sealed)) throw new BadRequest("sealed must be an object");
    const s = sealed as Json;
    onlyKeys(s, ["v", "ct", "box"], "sealed.");
    if (s.v !== 1) throw new BadRequest("sealed.v must be 1");
    const ct = typeof s.ct === "string" ? b64decode(s.ct) : null;
    if (ct?.length !== CT_BYTES) throw new BadRequest(`sealed.ct must be base64 of ${CT_BYTES} bytes`);
    const box = typeof s.box === "string" ? b64decode(s.box) : null;
    if (!box || box.length === 0 || box.length > BOX_MAX) throw new BadRequest(`sealed.box must be base64 of at most ${BOX_MAX} bytes`);
    const category = obj.category === undefined ? "" : str(obj, "category");
    if (!CATEGORIES.includes(category)) throw new BadRequest("unknown category");
    const thread = obj.thread === undefined ? "" : str(obj, "thread");
    if (!/^[A-Za-z0-9._-]{0,64}$/.test(thread)) throw new BadRequest("thread must be at most 64 of A-Z a-z 0-9 . _ -");
    const aps: Json = { alert: { ...ALERT_TEXT }, "mutable-content": 1, sound: "default" };
    if (category) aps.category = category;
    if (thread) aps["thread-id"] = thread;
    const payload = JSON.stringify({ aps, h: { v: 1, ct: s.ct, box: s.box } });
    if (new TextEncoder().encode(payload).length > PAYLOAD_MAX) throw new BadRequest("payload larger than 4096 bytes");
    return { kind: "alert", priority: priority(obj, 10), expiration: nowS + ALERT_EXPIRY_S, payload };
  }
  if (obj.kind === "activity") {
    onlyKeys(obj, ["kind", "event", "content_state", "stale_date", "dismissal_date", "priority", "scope", "owner", "others"], "");
    const event = obj.event;
    if (event !== "update" && event !== "end") throw new BadRequest("event must be update or end");
    if (obj.scope !== undefined && obj.scope !== SCOPE_MAC) throw new BadRequest(`scope must be ${SCOPE_MAC}`);
    const own = obj.scope === SCOPE_MAC;
    // A Mac's own counts are never an end: the relay ends the activity when the sum stays zero.
    if (own && event !== "update") throw new BadRequest("scope mac is only for update");
    if (!own && (obj.owner !== undefined || obj.others !== undefined)) throw new BadRequest("owner and others are only for scope mac");
    const owner = obj.owner === undefined ? undefined : ownerId(obj.owner, "owner");
    let others: Report["others"];
    if (obj.others !== undefined) {
      if (!Array.isArray(obj.others) || obj.others.length > MAX_OWNERS) throw new BadRequest(`others must be a list of at most ${MAX_OWNERS}`);
      others = obj.others.map(otherCounts);
    }
    const cs = obj.content_state;
    if (!cs || typeof cs !== "object" || Array.isArray(cs)) throw new BadRequest("content_state must be an object");
    const c = cs as Json;
    const keys = ["needsYou", "working", "done", "top", "updatedMs"];
    if (Object.keys(c).length !== keys.length || !keys.every((k) => k in c)) {
      throw new BadRequest("content_state must have exactly needsYou, working, done, top, updatedMs");
    }
    for (const k of ["needsYou", "working", "done"]) {
      const v = c[k];
      if (typeof v !== "number" || !Number.isInteger(v) || v < 0 || v > 10000) throw new BadRequest(`content_state.${k} must be an integer 0-10000`);
    }
    if (c.top !== null) throw new BadRequest("content_state.top must be null");
    const updated = c.updatedMs;
    if (typeof updated !== "number" || !Number.isSafeInteger(updated) || Math.abs(updated - nowMs) > UPDATED_WINDOW_MS) {
      throw new BadRequest("content_state.updatedMs must be unix milliseconds within 24 hours of now");
    }
    const stale = unixSeconds(obj, "stale_date");
    const dismissal = unixSeconds(obj, "dismissal_date");
    if (dismissal !== undefined && event !== "end") throw new BadRequest("dismissal_date is only for end");
    const counts: Counts = { needsYou: c.needsYou as number, working: c.working as number, done: c.done as number };
    const payload = activityPayload(event, counts, updated, nowS, { stale, dismissal }, { src: "mac", sentMs: nowMs });
    if (new TextEncoder().encode(payload).length > PAYLOAD_MAX) throw new BadRequest("payload larger than 4096 bytes");
    const out: Push = { kind: "activity", priority: priority(obj, 5), expiration: nowS + ACTIVITY_EXPIRY_S, payload };
    if (own) out.report = { ...counts, owner, others };
    return out;
  }
  throw new BadRequest("kind must be alert or activity");
}
