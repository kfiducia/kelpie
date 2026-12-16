// The relay's Durable Objects (all SQLite-backed). See README "Storage" for why it's split this way.

import { DurableObject } from "cloudflare:workers";
import { AttestError, verifyAssertion, type Environment } from "./appattest";
import { ApnsConfigError, apnsKeyFromEnv, keyFingerprint, signProviderToken, type ProviderToken } from "./apns";
import { hexEncode, timingSafeEqual } from "./encoding";
import { ensureHitsTable, prune, take, type Limit } from "./ratelimit";
import type { Update } from "./validate";

const MINUTE = 60 * 1000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;

/** A device nobody has updated for this long is deleted. */
export const DEVICE_IDLE_MS = 60 * DAY;
/** A device whose APNs token APNs called dead is deleted this long after, unless updated. */
export const DEVICE_DEAD_MS = 14 * DAY;
/** A revoked device's tombstone cleans itself up after this, if the Worker didn't finish. */
const TOMBSTONE_MS = MINUTE;
/** A pointer younger than this may belong to a registration that's still in progress. */
export const POINTER_SETTLE_MS = MINUTE;

/** Per send token (= per device) limits, from the contract. */
export const DEVICE_LIMITS: Record<"alert" | "activity", Limit[]> = {
  alert: [
    { windowMs: MINUTE, max: 30 },
    { windowMs: HOUR, max: 300 },
  ],
  activity: [
    { windowMs: 10_000, max: 1 },
    { windowMs: HOUR, max: 400 },
  ],
};

/** Per client IP limits, from the contract. */
export const IP_LIMITS: Record<"push" | "challenge" | "devices", Limit[]> = {
  push: [{ windowMs: HOUR, max: 1200 }],
  challenge: [{ windowMs: HOUR, max: 30 }],
  devices: [{ windowMs: HOUR, max: 30 }],
};

export interface NewDevice {
  deviceId: string;
  keyIdHex: string;
  publicKey: Uint8Array;
  apnsToken: string;
  environment: Environment;
  name: string;
  sendTokenHash: Uint8Array;
  now: number;
}

interface DeviceRow extends Record<string, SqlStorageValue> {
  device_id: string;
  key_id: string;
  public_key: ArrayBuffer;
  counter: number;
  apns_token: string;
  apns_dead: number;
  apns_dead_ms: number | null;
  activity_token: string | null;
  activity_dead: number;
  environment: string;
  send_token_hash: ArrayBuffer;
  updated_ms: number;
  revoked: number;
}

export type Authorized =
  | { ok: true; environment: Environment; token: string }
  | { ok: false; error: "unauthorized" | "gone" | "no_activity" }
  | { ok: false; error: "rate_limited"; retryAfterS: number };

export type Updated =
  | { ok: true; oldTokenHash: string; revoked?: { keyIdHex: string } }
  | { ok: false; error: "not_found" | "bad_signature" | "rejected"; message: string };

const toBuffer = (b: Uint8Array): ArrayBuffer => b.slice().buffer as ArrayBuffer;

/** When a device should be deleted, from its last update and its APNs token's death. */
function expiry(row: DeviceRow): number {
  if (row.revoked) return 0;
  const idle = row.updated_ms + DEVICE_IDLE_MS;
  return row.apns_dead && row.apns_dead_ms !== null ? Math.min(idle, row.apns_dead_ms + DEVICE_DEAD_MS) : idle;
}

/**
 * One per registered phone, named by its device id. Holds the attested public key, the
 * assertion counter, APNs/Live Activity tokens, the SHA-256 of the current send token, and the
 * send-token rate limits. Being one object per device makes the counter and limits strongly
 * consistent without a global bottleneck. Its alarm deletes it when it goes stale.
 */
export class Device extends DurableObject<Env> {
  private exists(): boolean {
    // Reading sqlite_master writes nothing, so probing an unknown device id leaves no storage behind.
    return this.ctx.storage.sql.exec("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'device'").toArray().length > 0;
  }

  private row(): DeviceRow | null {
    if (!this.exists()) return null;
    return this.ctx.storage.sql.exec<DeviceRow>("SELECT * FROM device").toArray()[0] ?? null;
  }

  /** Live = registered and not revoked. Used to tell a stale pointer from a real one. */
  async live(): Promise<boolean> {
    const row = this.row();
    return row !== null && !row.revoked;
  }

  async create(d: NewDevice): Promise<boolean> {
    if (this.row()) return false;
    const sql = this.ctx.storage.sql;
    sql.exec(`CREATE TABLE IF NOT EXISTS device (
      k INTEGER PRIMARY KEY CHECK (k = 1),
      device_id TEXT NOT NULL, key_id TEXT NOT NULL, public_key BLOB NOT NULL, counter INTEGER NOT NULL,
      apns_token TEXT NOT NULL, apns_dead INTEGER NOT NULL DEFAULT 0, apns_dead_ms INTEGER,
      activity_token TEXT, activity_dead INTEGER NOT NULL DEFAULT 0,
      environment TEXT NOT NULL, name TEXT NOT NULL, send_token_hash BLOB NOT NULL,
      created_ms INTEGER NOT NULL, updated_ms INTEGER NOT NULL, revoked INTEGER NOT NULL DEFAULT 0)`);
    ensureHitsTable(sql);
    sql.exec(
      `INSERT INTO device (k, device_id, key_id, public_key, counter, apns_token, environment, name, send_token_hash, created_ms, updated_ms)
       VALUES (1, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?)`,
      d.deviceId,
      d.keyIdHex,
      toBuffer(d.publicKey),
      d.apnsToken,
      d.environment,
      d.name,
      toBuffer(d.sendTokenHash),
      d.now,
      d.now,
    );
    await this.ctx.storage.setAlarm(d.now + DEVICE_IDLE_MS);
    return true;
  }

  /** Checks a send token's hash and the device's rate limits for one push of `kind`. */
  async authorize(tokenHash: Uint8Array, kind: "alert" | "activity", now: number): Promise<Authorized> {
    const row = this.row();
    if (!row || row.revoked || !timingSafeEqual(new Uint8Array(row.send_token_hash), tokenHash)) return { ok: false, error: "unauthorized" };
    let token: string;
    if (kind === "alert") {
      if (row.apns_dead) return { ok: false, error: "gone" };
      token = row.apns_token;
    } else {
      if (!row.activity_token) return { ok: false, error: "no_activity" };
      if (row.activity_dead) return { ok: false, error: "gone" };
      token = row.activity_token;
    }
    const taken = take(this.ctx.storage.sql, kind, DEVICE_LIMITS[kind], now);
    if (!taken.ok) return { ok: false, error: "rate_limited", retryAfterS: taken.retryAfterS };
    return { ok: true, environment: row.environment as Environment, token };
  }

  /** APNs said `token` is no longer valid; stop using it until the phone sends a new one. */
  async markDead(kind: "alert" | "activity", token: string, now: number): Promise<void> {
    const row = this.row();
    if (!row) return;
    // Only if it's still the stored token: the phone may have updated it meanwhile.
    if (kind === "alert" && row.apns_token === token && !row.apns_dead) {
      this.ctx.storage.sql.exec("UPDATE device SET apns_dead = 1, apns_dead_ms = ?", now);
      await this.ctx.storage.setAlarm(expiry(this.row()!));
    }
    if (kind === "activity" && row.activity_token === token) this.ctx.storage.sql.exec("UPDATE device SET activity_dead = 1");
  }

  /**
   * A signed update from the phone (the caller has already consumed the challenge). For a
   * rotation the caller has already pointed `tok:<newTokenHash>` here, so committing the new hash
   * is the moment the new token starts working and the old one stops.
   */
  async update(
    assertion: Uint8Array,
    clientData: Uint8Array,
    appId: string,
    change: Omit<Update, "challenge">,
    newTokenHash: Uint8Array | null,
    now: number,
  ): Promise<Updated> {
    const before = this.row();
    if (!before || before.revoked) return { ok: false, error: "not_found", message: "unknown device" };
    let counter: number;
    try {
      counter = await verifyAssertion({
        assertion,
        clientData,
        publicKey: new Uint8Array(before.public_key),
        appId,
        storedCounter: before.counter,
      });
    } catch (e) {
      if (e instanceof AttestError) return { ok: false, error: e.kind === "signature" ? "bad_signature" : "rejected", message: e.message };
      throw e;
    }

    // Verifying awaited WebCrypto, so another update may have landed meanwhile. Re-check the
    // counter now; from here to the writes everything is synchronous, so check-and-store is atomic.
    const row = this.row();
    if (!row || row.revoked) return { ok: false, error: "not_found", message: "unknown device" };
    if (counter <= row.counter) return { ok: false, error: "rejected", message: "assertion counter did not increase" };
    const sql = this.ctx.storage.sql;
    const oldTokenHash = hexEncode(new Uint8Array(row.send_token_hash));

    if (change.revoke) {
      // A tombstone: from now on pushes and updates are refused. The Worker releases the
      // pointers and then calls finishRevoke(); if it never does, the alarm finishes the job.
      sql.exec("UPDATE device SET counter = ?, revoked = 1", counter);
      await this.ctx.storage.setAlarm(now + TOMBSTONE_MS);
      return { ok: true, oldTokenHash, revoked: { keyIdHex: row.key_id } };
    }

    sql.exec("UPDATE device SET counter = ?, updated_ms = ?", counter, now);
    if (change.apnsToken !== undefined) sql.exec("UPDATE device SET apns_token = ?, apns_dead = 0, apns_dead_ms = NULL", change.apnsToken);
    if (change.activityToken !== undefined) sql.exec("UPDATE device SET activity_token = ?, activity_dead = 0", change.activityToken);
    if (newTokenHash) sql.exec("UPDATE device SET send_token_hash = ?", toBuffer(newTokenHash));
    await this.ctx.storage.setAlarm(expiry(this.row()!));
    return { ok: true, oldTokenHash };
  }

  /** Deletes a revoked device once its pointers are released. */
  async finishRevoke(): Promise<void> {
    if (this.row()?.revoked) await this.ctx.storage.deleteAll();
  }

  /** Deletes the device when it's stale (or a leftover tombstone), releasing its pointers first. */
  override async alarm(): Promise<void> {
    const row = this.row();
    if (!row) {
      await this.ctx.storage.deleteAll();
      return;
    }
    const due = expiry(row);
    if (due > Date.now()) {
      await this.ctx.storage.setAlarm(due);
      return;
    }
    // Tombstone first, synchronously (no await since reading the row): an update or push that
    // arrives while the pointers are being released then gets "unknown device", not a 200 that
    // the deletion below would silently undo. If a release fails, the alarm retries; a
    // tombstone is always due.
    this.ctx.storage.sql.exec("UPDATE device SET revoked = 1");
    await this.env.POINTER.getByName(`tok:${hexEncode(new Uint8Array(row.send_token_hash))}`).release(row.device_id);
    await this.env.POINTER.getByName(`key:${row.key_id}`).release(row.device_id);
    await this.ctx.storage.deleteAll();
  }
}

export type Claimed = { ok: true } | { ok: false; current: string; at: number };

/**
 * A pointer from a lookup key to a device id, named "tok:<sha256(send token) hex>" or
 * "key:<App Attest key id hex>". The Device stays authoritative: a stale pointer only leads to a
 * Device that rejects the token, or (for key:) one the Worker sees isn't live and replaces.
 */
export class Pointer extends DurableObject<Env> {
  async get(): Promise<string | null> {
    return (await this.ctx.storage.get<string>("target")) ?? null;
  }

  /** Points at `target` unless already pointing elsewhere. */
  async claim(target: string, now: number): Promise<Claimed> {
    const current = await this.ctx.storage.get<string>("target");
    if (current !== undefined && current !== target) return { ok: false, current, at: (await this.ctx.storage.get<number>("at")) ?? 0 };
    await this.ctx.storage.put({ target, at: now });
    return { ok: true };
  }

  /** Compare-and-set: repoint from `expected` to `target`. */
  async replace(expected: string, target: string, now: number): Promise<boolean> {
    if ((await this.ctx.storage.get<string>("target")) !== expected) return false;
    await this.ctx.storage.put({ target, at: now });
    return true;
  }

  async release(target: string): Promise<void> {
    if ((await this.ctx.storage.get<string>("target")) === target) await this.ctx.storage.deleteAll();
  }
}

/**
 * The "used" marker for one challenge, named by the challenge. Challenges themselves are
 * stateless (HMAC-signed, see challenge.ts); this object only exists once one is consumed, and
 * its alarm deletes it when the challenge would have expired anyway.
 */
export class Challenge extends DurableObject<Env> {
  /** True the first time only. Storage calls run under the input gate, so two can't both pass. */
  async markUsed(expiresMs: number): Promise<boolean> {
    if ((await this.ctx.storage.get<boolean>("used")) !== undefined) return false;
    await this.ctx.storage.put("used", true);
    // A minute past expiry: challenges are accepted up to a minute of clock skew late (see
    // challenge.ts), so the marker must outlive that.
    await this.ctx.storage.setAlarm(expiresMs + MINUTE);
    return true;
  }

  override async alarm(): Promise<void> {
    await this.ctx.storage.deleteAll();
  }
}

/** One per client IP (IPv6 per /64), for the per-IP limits. Cleans itself up when idle. */
export class IpLimiter extends DurableObject<Env> {
  async take(bucket: keyof typeof IP_LIMITS, now: number): Promise<{ ok: true } | { ok: false; retryAfterS: number }> {
    ensureHitsTable(this.ctx.storage.sql);
    const result = take(this.ctx.storage.sql, bucket, IP_LIMITS[bucket], now);
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(now + HOUR + MINUTE);
    return result;
  }

  override async alarm(): Promise<void> {
    const now = Date.now();
    if (prune(this.ctx.storage.sql, now, HOUR) === 0) await this.ctx.storage.deleteAll();
    else await this.ctx.storage.setAlarm(now + HOUR + MINUTE);
  }
}

/** Refresh the shared APNs provider token this often (Apple: valid 60 min, refresh ≥ 20 min apart). */
export const PROVIDER_TOKEN_TTL_MS = 40 * MINUTE;
/** At most one forced re-sign (after APNs rejected the token) this often, per environment. */
export const PROVIDER_TOKEN_FORCE_MS = 20 * MINUTE;

/**
 * One per APNs environment: the single signer of that environment's provider token, so every
 * isolate shares one token. Apple answers 429 TooManyProviderTokenUpdates when a key's token
 * changes too often; isolates each minting their own would risk that. Concurrent requests for
 * a token share one signing.
 */
export class ApnsToken extends DurableObject<Env> {
  private pending: Promise<ProviderToken | null> | null = null;
  /** How many tokens this instance signed (tests check the deduplication). */
  signed = 0;

  /** The current token, signing a new one when it's 40 minutes old (`iat` from this object's clock). */
  async token(environment: Environment): Promise<ProviderToken | null> {
    const key = apnsKeyFromEnv(this.env, environment);
    if (!key) return null;
    if (this.pending) return this.pending;
    this.pending = (async () => {
      const now = Date.now();
      const fingerprint = await keyFingerprint(key);
      const cached = await this.ctx.storage.get<ProviderToken & { fingerprint: string }>("token");
      if (cached && cached.fingerprint === fingerprint && now - cached.at < PROVIDER_TOKEN_TTL_MS && cached.at <= now) {
        return { jwt: cached.jwt, at: cached.at };
      }
      let fresh: ProviderToken;
      try {
        fresh = await signProviderToken(key, now);
      } catch (e) {
        if (e instanceof ApnsConfigError) return null;
        throw e;
      }
      this.signed++;
      await this.ctx.storage.put("token", { ...fresh, fingerprint });
      return fresh;
    })();
    try {
      return await this.pending;
    } finally {
      this.pending = null;
    }
  }

  /**
   * APNs rejected `jwt` (ExpiredProviderToken / InvalidProviderToken): drop it so the next
   * request signs a new one. Ignored when `jwt` is no longer the stored token (someone already
   * replaced it), or when a forced re-sign happened in the last 20 minutes (Apple's
   * TooManyProviderTokenUpdates). Returns whether it was dropped.
   */
  async invalidate(jwt: string): Promise<boolean> {
    const cached = await this.ctx.storage.get<ProviderToken>("token");
    if (!cached || cached.jwt !== jwt) return false;
    const now = Date.now();
    const last = await this.ctx.storage.get<number>("forced");
    if (last !== undefined && now - last < PROVIDER_TOKEN_FORCE_MS) return false;
    await this.ctx.storage.put("forced", now);
    await this.ctx.storage.delete("token");
    return true;
  }
}
