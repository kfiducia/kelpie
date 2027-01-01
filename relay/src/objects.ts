// The relay's Durable Objects (all SQLite-backed). See README "Storage" for why it's split this way.

import { DurableObject } from "cloudflare:workers";
import { AttestError, verifyAssertion, type Environment } from "./appattest";
import {
  ApnsConfigError,
  apnsKeyFromEnv,
  keyFingerprint,
  providerToken,
  rejectProviderToken,
  sendToApns,
  signProviderToken,
  type ApnsResult,
  type ProviderToken,
} from "./apns";
import { hexEncode, randomBytes, timingSafeEqual } from "./encoding";
import { PAUSED_GLANCE_RETRY_MS, relayPaused } from "./pause";
import { ensureHitsTable, prune, take, takeAll, type Limit } from "./ratelimit";
import { ACTIVITY_EXPIRY_S, activityPayload, LEGACY_LABEL, MAX_OWNERS, type Counts, type Report, type Update } from "./validate";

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

/** At most this many labelled send tokens per device (the original `legacy` one not counted). */
export const MAX_LABELLED_TOKENS = 32;

/**
 * A labelled (per-Mac) send token stops working this long after it was issued or last renewed.
 * Only the phone renews (`renew_tokens`, after it reached that Mac); a Mac's own pushes never do,
 * so a lost phone or a Mac the phone never reaches again stops getting alerts.
 */
export const TOKEN_IDLE_MS = 90 * DAY;
/** A renewal this soon after the last one is accepted but changes nothing: the stored time stays day-coarse. */
export const TOKEN_RENEW_MIN_MS = 20 * HOUR;

/** Per send token limits, from the contract: each labelled token has its own budget. */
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

/**
 * Per device, across all its tokens: three times the per-token budget, so one phone with many
 * Macs can't be flooded by all of them at once.
 */
export const DEVICE_TOTAL_LIMITS: Record<"alert" | "activity", Limit[]> = {
  alert: [
    { windowMs: MINUTE, max: 90 },
    { windowMs: HOUR, max: 900 },
  ],
  activity: [
    { windowMs: 10_000, max: 3 },
    { windowMs: HOUR, max: 1200 },
  ],
};

/**
 * Per device, for Macs' own reports (`scope: "mac"`), instead of `DEVICE_TOTAL_LIMITS`: it grows
 * with the number of Macs (each within its own `DEVICE_LIMITS.activity`), up to all 32 of them.
 */
export const REPORT_TOTAL_LIMITS: Limit[] = [
  { windowMs: 10_000, max: MAX_LABELLED_TOKENS },
  { windowMs: HOUR, max: MAX_LABELLED_TOKENS * 400 },
];

// ---- Live Activity summing (CONTRACT.md, "Summed Live Activity"). Each Mac reports its own
// counts (`scope: "mac"`) with its own token; the device keeps the latest per token label and
// sends the phone one activity with the sum, paced like herdr-app's own sender was.

/**
 * A Mac that hasn't reported for this long drops out of the sum, and the phone gets the reduced
 * total. herdr-app reports on every change and every `3 minutes` while it has anything to count,
 * so this is three missed heartbeats plus slack. (A Mac whose counts are all zero needn't
 * report: dropping out changes nothing.)
 */
export const GLANCE_EXPIRY_MS = 10 * MINUTE;
/** A changed sum goes at most this often, unless more agents need you, or none do any more. */
export const GLANCE_GAP_MS = 30_000;
/** An unchanged non-zero sum is sent again this often, with a fresh stale date. */
export const GLANCE_REFRESH_MS = 10 * MINUTE;
/** A sum that has been zero this long ends the activity. */
export const GLANCE_END_MS = 2 * MINUTE;
/** An ended activity leaves the lock screen this long after. */
const GLANCE_DISMISS_S = 60;
/** A failed send is tried again after this (APNs's 429: after `GLANCE_THROTTLED_MS`). */
const GLANCE_RETRY_MS = 30_000;
const GLANCE_THROTTLED_MS = MINUTE;
/**
 * What the relay itself sends to one phone's activity: the per-token activity limits (1 per 10 s,
 * 400 per hour), so summing many Macs never sends the phone more than one Mac could.
 */
export const GLANCE_OUT_LIMITS: Limit[] = DEVICE_LIMITS.activity;
/**
 * How many of those go at priority 10, per activity token: Apple budgets them and throttles
 * silently. Beyond this a send still goes, at priority 5.
 */
export const GLANCE_PRIORITY_10_LIMITS: Limit[] = [
  { windowMs: MINUTE, max: 1 },
  { windowMs: HOUR, max: 30 },
];
/** The largest count sent: each Mac's is at most 10000, and so is the sum. */
const COUNT_MAX = 10_000;
/** The most of each count one Mac's report adds: a leaked per-Mac token can't swamp the sum. */
export const MAC_COUNT_MAX = 1000;

/** The latest counts from one Mac (by its token's label), on the relay's clock. */
interface GlanceRow extends Record<string, SqlStorageValue> {
  label: string;
  needs_you: number;
  working: number;
  done: number;
  reported_ms: number;
  /** A Mac's row: its own owner id, when it sent one. */
  owner: string | null;
}

/** A machine's counts as another Mac last reported them, by its owner id. */
interface OwnerRow extends GlanceRow {
  owner: string;
}

/** What was last sent to the activity, and when the relay should look again. */
interface GlanceState extends Record<string, SqlStorageValue> {
  /** The activity token it was sent to: a new token (a new activity) starts afresh. */
  token: string | null;
  needs_you: number;
  working: number;
  done: number;
  at_ms: number | null;
  ended: number;
  /** Since when the sum has been zero. */
  zero_since: number | null;
  /** A failed send waits until then. */
  retry_ms: number | null;
  /** When the alarm should look again (a held-back change, a refresh, an end, a Mac dropping out). */
  due_ms: number | null;
  /** Counts planned sends: a failed send puts its previous state back only if no later send was planned meanwhile. */
  gen: number;
}

export type GlanceStep = { step: "nothing" } | { step: "send"; priority: 5 | 10 } | { step: "at"; at: number } | { step: "end" };

const isZero = (c: Counts): boolean => c.needsYou === 0 && c.working === 0 && c.done === 0;
const sameCounts = (a: Counts, b: Counts): boolean => a.needsYou === b.needsYou && a.working === b.working && a.done === b.done;

/**
 * What to do with the sum now: herdr-app's `next` (src/push.rs), moved here. On change only, at
 * most every 30 s, except at once when more agents need you, or when the last of them stopped
 * needing you (or the lock screen keeps calling for someone nobody waits on). Only those two go at
 * priority 10 (not more done): Apple budgets priority-10 Live
 * Activity pushes and throttles them silently. Unchanged non-zero sums go again every 10 minutes at priority 5; a sum that has been
 * zero for 2 minutes ends the activity, and an ended one gets nothing more.
 */
export function glanceNext(last: { counts: Counts; atMs: number; ended: boolean } | null, sum: Counts, now: number, zeroSince: number | null): GlanceStep {
  if (last?.ended) return { step: "nothing" };
  // Nothing was sent to this activity yet: a zero sum has nothing to say, and nothing to end.
  if (!last && isZero(sum)) return { step: "nothing" };
  const endAt = zeroSince !== null && isZero(sum) ? zeroSince + GLANCE_END_MS : null;
  if (endAt !== null && now >= endAt) return { step: "end" };
  const before = last?.counts.needsYou ?? 0;
  const urgent = sum.needsYou > before || (before > 0 && sum.needsYou === 0);
  let update: GlanceStep;
  if (last && sameCounts(last.counts, sum)) {
    if (isZero(sum)) update = { step: "nothing" };
    else if (now >= last.atMs + GLANCE_REFRESH_MS) update = { step: "send", priority: 5 };
    else update = { step: "at", at: last.atMs + GLANCE_REFRESH_MS };
  } else if (urgent) {
    update = { step: "send", priority: 10 };
  } else if (last && now < last.atMs + GLANCE_GAP_MS) {
    update = { step: "at", at: last.atMs + GLANCE_GAP_MS };
  } else {
    update = { step: "send", priority: 5 };
  }
  if (endAt === null) return update;
  if (update.step === "nothing") return { step: "at", at: endAt };
  if (update.step === "at") return { step: "at", at: Math.min(update.at, endAt) };
  return update;
}

/** A planned send of the sum: what goes, and the state to put back if it fails. */
interface GlancePlan {
  token: string;
  environment: Environment;
  event: "update" | "end";
  priority: 5 | 10;
  sum: Counts;
  updatedMs: number;
  previous: GlanceState;
  /** The `gen` this plan wrote. */
  gen: number;
}

export type Reported = { ok: true; apns?: number } | Extract<Authorized, { ok: false }> | { ok: false; error: "needs_own_token" };

/** Per client IP limits, from the contract. */
export const IP_LIMITS: Record<"push" | "challenge" | "devices" | "admin" | "register", Limit[]> = {
  push: [{ windowMs: HOUR, max: 1200 }],
  challenge: [{ windowMs: HOUR, max: 30 }],
  devices: [{ windowMs: HOUR, max: 30 }],
  // The operator's revoke (`/v1/admin/revoke`): its own budget, so guessing the admin token is
  // slow and never uses up a phone's updates behind the same address.
  admin: [{ windowMs: HOUR, max: 10 }],
  // New registrations on top of `devices`, charged only once the attestation verified (junk can't
  // use them up for real phones behind the same address): each one is a Device and two pointers that live for 60
  // days, and one genuine iPhone can attest any number of App Attest keys. A phone registers once
  // (again only after a reinstall or a lost key), so this bounds what one address can make to
  // 30 devices a day instead of 720.
  register: [
    { windowMs: HOUR, max: 10 },
    { windowMs: DAY, max: 30 },
  ],
};
/** The longest IP window: an IpLimiter keeps its hits this long. */
const IP_LONGEST_MS = Math.max(...Object.values(IP_LIMITS).flatMap((ls) => ls.map((l) => l.windowMs)));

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
  /** When the phone last sent its APNs token (registration or an update carrying it). Null in rows from before this column: `updated_ms` stands in. */
  apns_token_ms: number | null;
  /** The same for the Live Activity token. */
  activity_token_ms: number | null;
  environment: string;
  send_token_hash: ArrayBuffer;
  created_ms: number;
  updated_ms: number;
  revoked: number;
}

export type Authorized =
  | { ok: true; environment: Environment; token: string }
  | { ok: false; error: "unauthorized" | "gone" | "no_activity" | "token_expired" | "summed_elsewhere" }
  | { ok: false; error: "rate_limited"; retryAfterS: number };

export type Updated =
  | {
      ok: true;
      /** The original (`legacy`) token's hash before this update. */
      oldTokenHash: string;
      /** Token hashes this update made unusable (re-issued or revoked labels): their pointers can go. */
      releasedHashes?: string[];
      /** For revoke_tokens: whether each label existed. For renew_tokens: whether each was live (and is renewed). */
      found?: Record<string, boolean>;
      /** For issue_tokens and renew_tokens: when each live label's token expires (ms). */
      expires?: Record<string, number>;
      revoked?: { keyIdHex: string; labelHashes: string[] };
      /** APNs called the device's alert token dead (the relay deleted it): the phone should send a fresh one. */
      apnsDead?: boolean;
    }
  | { ok: false; error: "not_found" | "bad_signature" | "rejected" | "too_many_tokens"; message: string };

interface TokenRow extends Record<string, SqlStorageValue> {
  label: string;
  hash: ArrayBuffer;
  /** When it was issued or last renewed; its 90 days run from here. */
  renewed_ms: number;
}

/** When a labelled token stops working. */
const tokenExpiry = (t: TokenRow): number => t.renewed_ms + TOKEN_IDLE_MS;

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

  /** Whether this instance already made sure the device table has the token time columns. */
  private columnsMigrated = false;

  private row(): DeviceRow | null {
    if (!this.exists()) return null;
    const sql = this.ctx.storage.sql;
    if (!this.columnsMigrated) {
      // A device from before the token times gets the columns here.
      const columns = sql.exec<{ name: string }>("PRAGMA table_info(device)").toArray();
      // Backfilled with the registration time: the earliest a stored token can date from, so an
      // APNs verdict is never wrongly taken as older than the token (it's never later than truth).
      if (!columns.some((c) => c.name === "apns_token_ms")) {
        sql.exec("ALTER TABLE device ADD COLUMN apns_token_ms INTEGER");
        sql.exec("UPDATE device SET apns_token_ms = created_ms");
      }
      if (!columns.some((c) => c.name === "activity_token_ms")) {
        sql.exec("ALTER TABLE device ADD COLUMN activity_token_ms INTEGER");
        sql.exec("UPDATE device SET activity_token_ms = created_ms WHERE activity_token IS NOT NULL");
      }
      this.columnsMigrated = true;
    }
    return sql.exec<DeviceRow>("SELECT * FROM device").toArray()[0] ?? null;
  }

  /** Whether this instance already made sure the token table has `renewed_ms`. */
  private tokensMigrated = false;

  /**
   * The labelled send tokens (none until the first is issued: the table is made then). A table
   * from before token expiry gets `renewed_ms` here, set to now for every token it holds: their
   * 90 days start when this relay version first touches them, so none expires at once.
   */
  private tokens(): TokenRow[] {
    const sql = this.ctx.storage.sql;
    if (sql.exec("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'token'").toArray().length === 0) return [];
    if (!this.tokensMigrated) {
      const columns = sql.exec<{ name: string }>("PRAGMA table_info(token)").toArray();
      if (!columns.some((c) => c.name === "renewed_ms")) {
        sql.exec("ALTER TABLE token ADD COLUMN renewed_ms INTEGER");
        sql.exec("UPDATE token SET renewed_ms = ? WHERE renewed_ms IS NULL", Date.now());
        // The alarm isn't re-armed here, and needn't be: authorize checks each token's time itself,
        // and the device's own alarm (60 days, shorter than 90) or the next signed update re-arms it.
      }
      this.tokensMigrated = true;
    }
    return sql.exec<TokenRow>("SELECT label, hash, renewed_ms FROM token").toArray();
  }

  /** The next thing due: the device's own expiry, the first labelled token's, or the summed activity's. */
  private nextAlarm(row: DeviceRow): number {
    const due = expiry(row);
    if (row.revoked) return due;
    const glance = this.glanceState()?.due_ms;
    return Math.min(due, glance ?? Infinity, ...this.tokens().map(tokenExpiry));
  }

  private hasTable(name: string): boolean {
    return this.ctx.storage.sql.exec("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", name).toArray().length > 0;
  }

  /** The summed activity's state, or null before any Mac reported its own counts. */
  private glanceState(): GlanceState | null {
    if (!this.hasTable("glance_sent")) return null;
    return this.ctx.storage.sql.exec<GlanceState>("SELECT * FROM glance_sent").toArray()[0] ?? null;
  }

  /** Whether any Mac with its own token has reported counts that are still in the sum. */
  private summedNow(now: number): boolean {
    if (!this.hasTable("glance")) return false;
    return this.ctx.storage.sql.exec("SELECT 1 FROM glance WHERE reported_ms > ? LIMIT 1", now - GLANCE_EXPIRY_MS).toArray().length > 0;
  }

  private ensureGlance(): void {
    const sql = this.ctx.storage.sql;
    sql.exec(`CREATE TABLE IF NOT EXISTS glance (label TEXT PRIMARY KEY,
      needs_you INTEGER NOT NULL, working INTEGER NOT NULL, done INTEGER NOT NULL, reported_ms INTEGER NOT NULL)`);
    // A table from before owner ids gets the column here.
    if (!sql.exec<{ name: string }>("PRAGMA table_info(glance)").toArray().some((c) => c.name === "owner")) {
      sql.exec("ALTER TABLE glance ADD COLUMN owner TEXT");
    }
    // One row per owner and reporting token, so one that stops reporting leaves the others' rows.
    sql.exec(`CREATE TABLE IF NOT EXISTS glance_owner (owner TEXT NOT NULL, label TEXT NOT NULL,
      needs_you INTEGER NOT NULL, working INTEGER NOT NULL, done INTEGER NOT NULL, reported_ms INTEGER NOT NULL,
      PRIMARY KEY (owner, label))`);
    sql.exec(`CREATE TABLE IF NOT EXISTS glance_sent (k INTEGER PRIMARY KEY CHECK (k = 1),
      token TEXT, needs_you INTEGER NOT NULL DEFAULT 0, working INTEGER NOT NULL DEFAULT 0, done INTEGER NOT NULL DEFAULT 0,
      at_ms INTEGER, ended INTEGER NOT NULL DEFAULT 0, zero_since INTEGER, retry_ms INTEGER, due_ms INTEGER,
      gen INTEGER NOT NULL DEFAULT 0)`);
    sql.exec("INSERT OR IGNORE INTO glance_sent (k) VALUES (1)");
  }

  private saveGlance(s: GlanceState): void {
    this.ctx.storage.sql.exec(
      "UPDATE glance_sent SET token = ?, needs_you = ?, working = ?, done = ?, at_ms = ?, ended = ?, zero_since = ?, retry_ms = ?, due_ms = ?, gen = ?",
      s.token,
      s.needs_you,
      s.working,
      s.done,
      s.at_ms,
      s.ended,
      s.zero_since,
      s.retry_ms,
      s.due_ms,
      s.gen,
    );
  }

  /**
   * Forgets the counts of Macs whose token stopped working (revoked, re-issued, expired), so they
   * no longer add to the sum. A label that holds a token again (re-issued meanwhile) keeps its row
   * unless `always`. The caller re-plans the sum and arms the alarm.
   */
  private forgetGlance(labels: string[], always: boolean): void {
    if (labels.length === 0 || !this.hasTable("glance")) return;
    const sql = this.ctx.storage.sql;
    const live = new Set(this.tokens().map((t) => t.label));
    const owned = this.hasTable("glance_owner");
    for (const l of labels) {
      if (!always && live.has(l)) continue;
      sql.exec("DELETE FROM glance WHERE label = ?", l);
      if (owned) sql.exec("DELETE FROM glance_owner WHERE label = ?", l);
    }
  }

  /**
   * Synchronous (so atomic in the object): drops Macs that stopped reporting, sums the rest, and
   * decides. When the sum should go now, takes the outbound budget and records it as sent before
   * the caller awaits APNs, so a report arriving meanwhile sees it and doesn't send it again.
   * Always leaves `due_ms` at the next moment worth looking again.
   */
  private planGlance(now: number, maySend = true): GlancePlan | null {
    const row = this.row();
    if (!row || row.revoked || !this.hasTable("glance_sent")) return null;
    const sql = this.ctx.storage.sql;
    sql.exec("DELETE FROM glance WHERE reported_ms <= ?", now - GLANCE_EXPIRY_MS);
    const macs = sql.exec<GlanceRow>("SELECT * FROM glance").toArray();
    // A machine reporting for itself supersedes what others say about it.
    const selves = new Set(macs.map((r) => r.owner));
    let others: OwnerRow[] = [];
    if (this.hasTable("glance_owner")) {
      sql.exec("DELETE FROM glance_owner WHERE reported_ms <= ?", now - GLANCE_EXPIRY_MS);
      // Per owner the latest report counts (a later row wins a tie).
      const latest = new Map<string, OwnerRow>();
      for (const r of sql.exec<OwnerRow>("SELECT * FROM glance_owner ORDER BY reported_ms, rowid").toArray()) latest.set(r.owner, r);
      others = [...latest.values()].filter((r) => !selves.has(r.owner));
    }
    const rows: GlanceRow[] = [...macs, ...others];
    const add = (k: "needs_you" | "working" | "done") => Math.min(COUNT_MAX, rows.reduce((n, r) => n + r[k], 0));
    const sum: Counts = { needsYou: add("needs_you"), working: add("working"), done: add("done") };
    // The counts are as old as the oldest report that adds to them. (A Mac with nothing counted
    // doesn't heartbeat, so its report may be minutes old without the sum being stale.)
    const counted = rows.filter((r) => r.needs_you + r.working + r.done > 0);
    const updatedMs = counted.length ? Math.min(...counted.map((r) => r.reported_ms)) : now;
    // A Mac with something counted drops out of the sum then: look again at that moment.
    const drops = counted.map((r) => r.reported_ms + GLANCE_EXPIRY_MS);
    const s = this.glanceState()!;
    const token = row.activity_dead ? null : row.activity_token;
    if (token && s.token !== token) {
      // A new activity token is a new activity: nothing was sent to it, nothing is waiting to be
      // retried, and its sum hasn't been zero for any time yet.
      Object.assign(s, { token, needs_you: 0, working: 0, done: 0, at_ms: null, ended: 0, zero_since: null, retry_ms: null });
      sql.exec("DELETE FROM hits WHERE bucket = 'out:p10'");
    }
    const previous = { ...s };
    s.zero_since = isZero(sum) ? (s.zero_since ?? now) : null;
    let plan: GlancePlan | null = null;
    let at: number | null = null;
    if (token) {
      // A new activity token is a new activity: nothing was sent to it yet.
      const last = s.at_ms !== null ? { counts: { needsYou: s.needs_you, working: s.working, done: s.done }, atMs: s.at_ms, ended: s.ended === 1 } : null;
      const step: GlanceStep = s.retry_ms !== null && now < s.retry_ms ? { step: "at", at: s.retry_ms } : glanceNext(last, sum, now, s.zero_since);
      if (step.step === "at") at = step.at;
      if ((step.step === "send" || step.step === "end") && !maySend) {
        at = now;
      } else if (step.step === "send" || step.step === "end") {
        const taken = take(sql, "out:activity", GLANCE_OUT_LIMITS, now);
        if (!taken.ok) {
          at = now + taken.retryAfterS * 1000;
        } else {
          const end = step.step === "end";
          const sent = end ? { needsYou: 0, working: 0, done: 0 } : sum;
          const gen = s.gen + 1;
          let priority: 5 | 10 = step.step === "send" ? step.priority : 5;
          if (priority === 10 && !take(sql, "out:p10", GLANCE_PRIORITY_10_LIMITS, now).ok) priority = 5;
          plan = { token, environment: row.environment as Environment, event: end ? "end" : "update", priority, sum: sent, updatedMs: end ? now : updatedMs, previous, gen };
          Object.assign(s, { token, needs_you: sent.needsYou, working: sent.working, done: sent.done, at_ms: now, ended: end ? 1 : 0, retry_ms: null, gen });
          // Looked at again by the caller once the answer is in.
        }
      }
    }
    const next = Math.min(at ?? Infinity, ...(plan ? [] : drops));
    s.due_ms = Number.isFinite(next) ? Math.max(next, now + 1000) : null;
    this.saveGlance(s);
    return plan;
  }

  /** Sends a planned sum to APNs. Returns its status, and whether APNs refused the activity token for good (with its 410 timestamp). */
  private async sendGlance(plan: GlancePlan, now: number): Promise<{ status: number; gone: boolean; timestamp?: number; paused?: boolean }> {
    // The kill switch: nothing goes to APNs. The send counts as failed and is retried, slowly.
    if (relayPaused(this.env)) return { status: 503, gone: false, paused: true };
    if (!this.env.APNS_TOPIC) throw new Error("APNS_TOPIC is not set");
    const jwt = await providerToken(this.env, plan.environment, now);
    if (!jwt) throw new Error(`APNs ${plan.environment} key secrets are missing or invalid`);
    const nowS = Math.floor(now / 1000);
    const payload = activityPayload(
      plan.event,
      plan.sum,
      plan.updatedMs,
      nowS,
      plan.event === "end" ? { dismissal: nowS + GLANCE_DISMISS_S } : { stale: nowS + ACTIVITY_EXPIRY_S },
      { src: "sum", sentMs: now },
    );
    const result: ApnsResult = await sendToApns(
      {
        environment: plan.environment,
        deviceToken: plan.token,
        topic: `${this.env.APNS_TOPIC}.push-type.liveactivity`,
        pushType: "liveactivity",
        priority: plan.priority,
        expiration: nowS + ACTIVITY_EXPIRY_S,
        payload,
      },
      jwt.jwt,
    );
    // Counts only: what the lock screen was told, so a wrong number can be traced back.
    const { needsYou, working, done } = plan.sum;
    console.log(
      JSON.stringify({ event: "activity_sum", environment: plan.environment, apns: result.status, reason: result.reason, end: plan.event === "end", needsYou, working, done, priority: plan.priority, src: "sum" }),
    );
    const gone = result.status === 410 || (result.status === 400 && result.reason === "BadDeviceToken");
    if (result.status === 403 && (result.reason === "ExpiredProviderToken" || result.reason === "InvalidProviderToken")) {
      await rejectProviderToken(this.env, plan.environment, jwt.jwt);
    }
    return { status: result.status, gone, timestamp: result.timestamp };
  }

  /**
   * Plans and, when due, sends the summed activity; then arms the alarm for whatever's next. A
   * failed send puts the last-sent state back and is retried by the alarm.
   */
  private async flushGlance(now: number, arm = true): Promise<{ apns?: number; gone?: boolean }> {
    const plan = this.planGlance(now);
    let out: { apns?: number; gone?: boolean } = {};
    if (plan) {
      let answer: { status: number; gone: boolean; timestamp?: number; paused?: boolean };
      try {
        answer = await this.sendGlance(plan, now);
      } catch (e) {
        // A relay fault (missing APNs secrets, say): the report is kept and the relay retries
        // the send itself, so the Mac isn't told to resend. Logged without any token.
        console.log(JSON.stringify({ event: "activity_sum_failed", message: e instanceof Error ? e.message : "unknown" }));
        answer = { status: 0, gone: false };
      }
      // Synchronous from here: the answer and the state change together. A refused token is
      // deleted only under deadNow's rule; one the phone sent after APNs's verdict is a plain
      // failure, retried.
      const refused = answer.gone;
      if (refused) answer.gone = this.deadNow("activity", plan.token, answer.timestamp, now);
      const s = this.glanceState();
      // Put the state from before this send back, unless a later send was planned while this one
      // was in flight (a report that raised needsYou): that one's state is the newer truth, and
      // undoing it would send the same sum twice or lose its pacing. `gen` stays, so it never repeats.
      if (s && answer.status !== 200 && s.gen === plan.gen) {
        const wait = answer.paused ? PAUSED_GLANCE_RETRY_MS : answer.status === 429 ? GLANCE_THROTTLED_MS : GLANCE_RETRY_MS;
        const retry = answer.gone ? {} : { retry_ms: now + wait };
        Object.assign(s, { ...plan.previous, zero_since: s.zero_since, gen: s.gen, due_ms: s.due_ms, ...retry });
        this.saveGlance(s);
      }
      // A stale refusal (APNs's verdict is older than the stored token) leaves `apns` out, as the
      // plain push path's `503 apns_stale` does: a sender reads a body's `apns` as APNs's own
      // answer, and 410 there would mean the phone's activity is dead when it isn't.
      out = refused && !answer.gone ? {} : { apns: answer.status, gone: answer.gone };
      // What's next after this send (the refresh, the gap, a Mac dropping out). Only planned here:
      // anything due now goes from the alarm a second later.
      this.planGlance(now, false);
    }
    // The alarm handler arms the alarm itself, once, when it's done.
    const row = this.row();
    if (arm && row && !row.revoked) await this.ctx.storage.setAlarm(this.nextAlarm(row));
    return out;
  }

  /**
   * One Mac's own counts (`scope: "mac"`), with its token: stored under the token's label, then
   * the sum goes to the phone when it's due. The token's own activity rate limits apply to these
   * reports, and `REPORT_TOTAL_LIMITS` per device. The counts it gives for other machines
   * (`others`) replace what this label gave before; of an owner's rows the latest counts. All of
   * one report adds at most `MAC_COUNT_MAX` of each count. The original (`legacy`) token can't report: every Mac that
   * still holds it would share one slot, and a Mac that later got its own token would count twice.
   * It's refused (400 to the Mac), and herdr-app then sends its totals unsummed, as before.
   */
  async report(tokenHash: Uint8Array, report: Report, now: number): Promise<Reported> {
    const granted = this.grant(tokenHash, "activity", now, false, true);
    if (!granted.ok) return granted;
    if (granted.label === LEGACY_LABEL) return { ok: false, error: "needs_own_token" };
    this.ensureGlance();
    const sql = this.ctx.storage.sql;
    const left: Counts = { needsYou: MAC_COUNT_MAX, working: MAC_COUNT_MAX, done: MAC_COUNT_MAX };
    const capped = (c: Counts): [number, number, number] => {
      const out: [number, number, number] = [Math.min(left.needsYou, c.needsYou), Math.min(left.working, c.working), Math.min(left.done, c.done)];
      left.needsYou -= out[0];
      left.working -= out[1];
      left.done -= out[2];
      return out;
    };
    sql.exec(
      "INSERT OR REPLACE INTO glance (label, needs_you, working, done, reported_ms, owner) VALUES (?, ?, ?, ?, ?, ?)",
      granted.label,
      ...capped(report),
      now,
      report.owner ?? null,
    );
    sql.exec("DELETE FROM glance_owner WHERE label = ?", granted.label);
    for (const o of report.others ?? []) {
      sql.exec(
        "INSERT OR REPLACE INTO glance_owner (owner, label, needs_you, working, done, reported_ms) VALUES (?, ?, ?, ?, ?, ?)",
        o.owner,
        granted.label,
        ...capped(o),
        now,
      );
    }
    // Over the cap, the owners longest unreported go: at most 64 owners, so 64 rows per token.
    sql.exec(
      "DELETE FROM glance_owner WHERE owner NOT IN (SELECT owner FROM glance_owner GROUP BY owner ORDER BY MAX(reported_ms) DESC, MAX(rowid) DESC LIMIT ?)",
      MAX_OWNERS,
    );
    const flushed = await this.flushGlance(now);
    if (flushed.gone) return { ok: false, error: "gone" };
    return flushed.apns === undefined ? { ok: true } : { ok: true, apns: flushed.apns };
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
      apns_token_ms INTEGER, activity_token_ms INTEGER,
      environment TEXT NOT NULL, name TEXT NOT NULL, send_token_hash BLOB NOT NULL,
      created_ms INTEGER NOT NULL, updated_ms INTEGER NOT NULL, revoked INTEGER NOT NULL DEFAULT 0)`);
    ensureHitsTable(sql);
    sql.exec(
      `INSERT INTO device (k, device_id, key_id, public_key, counter, apns_token, apns_token_ms, environment, name, send_token_hash, created_ms, updated_ms)
       VALUES (1, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?)`,
      d.deviceId,
      d.keyIdHex,
      toBuffer(d.publicKey),
      d.apnsToken,
      d.now,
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
    const granted = this.grant(tokenHash, kind, now, true);
    if (!granted.ok) return granted;
    return { ok: true, environment: granted.environment, token: granted.token };
  }

  /**
   * `authorize`, synchronous, with the token's label (`legacy` for the original token).
   * `unsummed`: a Live Activity push passed on as it is (no `scope`), which the original token may
   * not send while the phone's activity is being summed (`summedNow`).
   */
  private grant(
    tokenHash: Uint8Array,
    kind: "alert" | "activity",
    now: number,
    unsummed = false,
    report = false,
  ): Extract<Authorized, { ok: false }> | { ok: true; environment: Environment; token: string; label: string } {
    const row = this.row();
    if (!row || row.revoked) return { ok: false, error: "unauthorized" };
    // The original token keeps its old buckets; a labelled one has its own.
    let bucket: string | null = timingSafeEqual(new Uint8Array(row.send_token_hash), tokenHash) ? kind : null;
    let labelled: TokenRow | null = null;
    for (const t of this.tokens()) {
      if (timingSafeEqual(new Uint8Array(t.hash), tokenHash)) {
        bucket = `${kind}:${t.label}`;
        labelled = t;
      }
    }
    if (bucket === null) return { ok: false, error: "unauthorized" };
    // The phone hasn't renewed this Mac's token for 90 days. The alarm deletes it; until then it's refused.
    if (labelled && now >= tokenExpiry(labelled)) return { ok: false, error: "token_expired" };
    let token: string;
    if (kind === "alert") {
      if (row.apns_dead) return { ok: false, error: "gone" };
      token = row.apns_token;
    } else {
      if (!row.activity_token) return { ok: false, error: "no_activity" };
      if (row.activity_dead) return { ok: false, error: "gone" };
      token = row.activity_token;
      // A Mac still on the original token can't report its own counts, so it sends its unsummed
      // totals; while other Macs' counts are summed, those would replace the sum on the lock screen
      // (the number flips, or counts twice). The sum wins: refused before any budget is taken.
      if (unsummed && !labelled && this.summedNow(now)) return { ok: false, error: "summed_elsewhere" };
    }
    const total: [string, Limit[]] = report ? ["total:report", REPORT_TOTAL_LIMITS] : [`total:${kind}`, DEVICE_TOTAL_LIMITS[kind]];
    const taken = takeAll(this.ctx.storage.sql, [[bucket, DEVICE_LIMITS[kind]], total], now);
    if (!taken.ok) return { ok: false, error: "rate_limited", retryAfterS: taken.retryAfterS };
    return { ok: true, environment: row.environment as Environment, token, label: labelled?.label ?? LEGACY_LABEL };
  }

  /**
   * APNs refused `token` for good (410, or 400 BadDeviceToken). Synchronous, so the check and the
   * write are atomic. Signal's rule: the stored token is marked dead (never sent again until the
   * phone sends a token) only when it is still the same token and, when APNs gave a 410
   * `timestamp`, only when that is later than when this token *value* was first stored. Re-sending
   * the same value doesn't move that time, so a phone re-sending a dead token can't keep it alive:
   * the next 410 kills it again. Only a value stored after APNs's verdict (the phone got a new token
   * and, say, came back to an old one) makes the answer stale. The value itself is kept, so a
   * re-send can be recognized as the same; the device goes 14 days after its token died. Returns
   * whether `kind`'s token is dead now (the sender gets `gone`); false means "try again".
   */
  private deadNow(kind: "alert" | "activity", token: string, apnsTimestamp: number | undefined, now: number): boolean {
    const row = this.row();
    if (!row || row.revoked) return false;
    const sql = this.ctx.storage.sql;
    if (kind === "alert") {
      if (row.apns_dead) return true;
      if (row.apns_token !== token) return false;
      if (apnsTimestamp !== undefined && apnsTimestamp <= (row.apns_token_ms ?? row.created_ms)) return false;
      sql.exec("UPDATE device SET apns_dead = 1, apns_dead_ms = ?", now);
      return true;
    }
    if (row.activity_dead) return true;
    if (row.activity_token !== token) return false;
    if (apnsTimestamp !== undefined && apnsTimestamp <= (row.activity_token_ms ?? row.created_ms)) return false;
    sql.exec("UPDATE device SET activity_dead = 1");
    return true;
  }

  /** `deadNow` for a push the Worker sent; re-arms the alarm (a dead APNs token shortens the device's life). */
  async markDead(kind: "alert" | "activity", token: string, apnsTimestamp: number | undefined, now: number): Promise<boolean> {
    const before = this.row();
    const dead = this.deadNow(kind, token, apnsTimestamp, now);
    if (dead && kind === "alert" && before && !before.apns_dead) await this.ctx.storage.setAlarm(this.nextAlarm(this.row()!));
    return dead;
  }

  /**
   * Checks a signed update's assertion without committing anything (the counter isn't stored), so
   * the Worker can refuse a forged or stale request before it creates any token pointers. `update`
   * verifies it again and commits.
   */
  async check(assertion: Uint8Array, clientData: Uint8Array, appId: string): Promise<{ ok: true } | Extract<Updated, { ok: false }>> {
    const row = this.row();
    if (!row || row.revoked) return { ok: false, error: "not_found", message: "unknown device" };
    try {
      await verifyAssertion({ assertion, clientData, publicKey: new Uint8Array(row.public_key), appId, storedCounter: row.counter });
    } catch (e) {
      if (e instanceof AttestError) return { ok: false, error: e.kind === "signature" ? "bad_signature" : "rejected", message: e.message };
      throw e;
    }
    return { ok: true };
  }

  /**
   * A signed update from the phone (the caller has already consumed the challenge). For a
   * rotation or issued labels the caller has already pointed each `tok:<newTokenHash>` here, so
   * committing the new hash is the moment the new token starts working (and, for a rotation or a
   * re-issued label, the old one stops).
   */
  async update(
    assertion: Uint8Array,
    clientData: Uint8Array,
    appId: string,
    change: Omit<Update, "challenge">,
    newTokenHashes: Uint8Array[] | null,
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
    const labelled = this.tokens();

    if (change.revoke) {
      // A tombstone: from now on pushes and updates are refused. The Worker releases the
      // pointers and then calls finishRevoke(); if it never does, the alarm finishes the job.
      sql.exec("UPDATE device SET counter = ?, revoked = 1", counter);
      await this.ctx.storage.setAlarm(now + TOMBSTONE_MS);
      return { ok: true, oldTokenHash, revoked: { keyIdHex: row.key_id, labelHashes: labelled.map((t) => hexEncode(new Uint8Array(t.hash))) } };
    }
    const issue = change.issueTokens;
    if (issue !== undefined && newTokenHashes) {
      const added = issue.filter((l) => !labelled.some((t) => t.label === l)).length;
      if (labelled.length + added > MAX_LABELLED_TOKENS) {
        return { ok: false, error: "too_many_tokens", message: `at most ${MAX_LABELLED_TOKENS} labelled send tokens` };
      }
    }
    sql.exec("UPDATE device SET counter = ?, updated_ms = ?", counter, now);
    // A token sent clears its dead flag (the phone may have good reason to think it works). Its time
    // moves only when the value changes: re-sending the same value keeps when it was first stored,
    // so APNs's next 410 for it still counts (deadNow).
    if (change.apnsToken !== undefined) {
      const since = change.apnsToken === row.apns_token ? (row.apns_token_ms ?? row.created_ms) : now;
      sql.exec("UPDATE device SET apns_token = ?, apns_dead = 0, apns_dead_ms = NULL, apns_token_ms = ?", change.apnsToken, since);
    }
    if (change.activityToken !== undefined) {
      const since = change.activityToken === null ? null : change.activityToken === row.activity_token ? (row.activity_token_ms ?? row.created_ms) : now;
      sql.exec("UPDATE device SET activity_token = ?, activity_dead = 0, activity_token_ms = ?", change.activityToken, since);
    }
    const releasedHashes: string[] = [];
    /** Labels whose token this update replaced or removed: their counts leave the sum. */
    const forgotten: string[] = [];
    let found: Record<string, boolean> | undefined;
    let expires: Record<string, number> | undefined;
    if (issue !== undefined && newTokenHashes) {
      sql.exec(
        "CREATE TABLE IF NOT EXISTS token (label TEXT PRIMARY KEY, hash BLOB NOT NULL, created_ms INTEGER NOT NULL, renewed_ms INTEGER)",
      );
      expires = {};
      issue.forEach((l, i) => {
        const previous = labelled.find((t) => t.label === l);
        if (previous) {
          releasedHashes.push(hexEncode(new Uint8Array(previous.hash)));
          forgotten.push(l);
        }
        sql.exec("INSERT OR REPLACE INTO token (label, hash, created_ms, renewed_ms) VALUES (?, ?, ?, ?)", l, toBuffer(newTokenHashes[i]!), now, now);
        expires![l] = now + TOKEN_IDLE_MS;
      });
    } else if (change.renewTokens !== undefined) {
      // The phone reached these Macs: their 90 days start again. One already expired is deleted
      // (as the alarm would) and answered false, so the phone issues that Mac a fresh token.
      found = {};
      expires = {};
      for (const l of change.renewTokens) {
        const t = labelled.find((x) => x.label === l);
        if (!t) {
          found[l] = false;
          continue;
        }
        if (now >= tokenExpiry(t)) {
          sql.exec("DELETE FROM token WHERE label = ?", l);
          releasedHashes.push(hexEncode(new Uint8Array(t.hash)));
          forgotten.push(l);
          found[l] = false;
          continue;
        }
        // At most about once a day: a sooner renewal keeps the stored time (a clock set back too).
        const renewed = now - t.renewed_ms >= TOKEN_RENEW_MIN_MS ? now : t.renewed_ms;
        if (renewed !== t.renewed_ms) sql.exec("UPDATE token SET renewed_ms = ? WHERE label = ?", renewed, l);
        found[l] = true;
        expires[l] = renewed + TOKEN_IDLE_MS;
      }
    } else if (change.revokeTokens !== undefined) {
      found = {};
      for (const l of change.revokeTokens) {
        if (l === LEGACY_LABEL) {
          // The original token can't be deleted (the row needs a hash): replace it with 32 random
          // bytes, which no token hashes to. (No await here: the writes stay atomic.)
          sql.exec("UPDATE device SET send_token_hash = ?", toBuffer(randomBytes(32)));
          releasedHashes.push(oldTokenHash);
          found[l] = true;
          continue;
        }
        const previous = labelled.find((t) => t.label === l);
        found[l] = previous !== undefined;
        if (previous) {
          sql.exec("DELETE FROM token WHERE label = ?", l);
          releasedHashes.push(hexEncode(new Uint8Array(previous.hash)));
          forgotten.push(l);
        }
      }
    } else if (newTokenHashes?.[0]) {
      sql.exec("UPDATE device SET send_token_hash = ?", toBuffer(newTokenHashes[0]));
    }
    // A Mac whose token went leaves the sum; a new activity token starts the activity afresh. Either
    // way the sum is planned again, and anything due goes from the alarm a second later.
    this.forgetGlance(forgotten, true);
    // A label that no longer holds a token (revoked, or found expired) leaves its rate-limit rows
    // behind otherwise: nothing would ever take from those buckets again to prune them.
    if (change.issueTokens === undefined) this.dropLabelHits(forgotten);
    this.planGlance(now, false);
    const after = this.row()!;
    await this.ctx.storage.setAlarm(this.nextAlarm(after));
    return { ok: true, oldTokenHash, releasedHashes, found, expires, apnsDead: after.apns_dead === 1 };
  }

  /** Deletes the per-token rate-limit rows of labels whose token is gone. */
  private dropLabelHits(labels: string[]): void {
    if (labels.length === 0 || !this.hasTable("hits")) return;
    const sql = this.ctx.storage.sql;
    for (const l of labels) sql.exec("DELETE FROM hits WHERE bucket = ? OR bucket = ?", `alert:${l}`, `activity:${l}`);
  }

  /**
   * The operator's revoke (`POST /v1/admin/revoke`, RUNBOOK.md): the same tombstone as the phone's
   * own signed `revoke`, without an assertion. The Worker then releases the pointers and calls
   * finishRevoke(), as for the phone's. Null when there's no live device.
   */
  async adminRevoke(now: number): Promise<{ oldTokenHash: string; keyIdHex: string; labelHashes: string[] } | null> {
    const row = this.row();
    if (!row || row.revoked) return null;
    const labelHashes = this.tokens().map((t) => hexEncode(new Uint8Array(t.hash)));
    this.ctx.storage.sql.exec("UPDATE device SET revoked = 1");
    await this.ctx.storage.setAlarm(now + TOMBSTONE_MS);
    return { oldTokenHash: hexEncode(new Uint8Array(row.send_token_hash)), keyIdHex: row.key_id, labelHashes };
  }

  /** Deletes a revoked device once its pointers are released. */
  async finishRevoke(): Promise<void> {
    if (this.row()?.revoked) await this.ctx.storage.deleteAll();
  }

  /**
   * Deletes the device when it's stale (or a leftover tombstone), releasing its pointers first.
   * Otherwise releases labelled tokens past their 90 days: their pointers first, then the rows
   * (they already stopped working at 90 days; see below for why this order).
   */
  override async alarm(): Promise<void> {
    const row = this.row();
    if (!row) {
      await this.ctx.storage.deleteAll();
      return;
    }
    const now = Date.now();
    if (expiry(row) > now) {
      // The summed activity first: a held-back change, a refresh, an end, or a Mac dropping out.
      // (flushGlance doesn't throw: a failed send is retried from its own state.)
      await this.flushGlance(now, false);
      const expired = this.tokens().filter((t) => tokenExpiry(t) <= now);
      // Pointers first: if a release fails, the alarm retries with the rows still there to find
      // them, so no pointer is orphaned. Until its row goes, an expired token is refused anyway
      // (authorize checks the time). Each row is deleted only if it still holds that hash: an
      // issue_tokens during the awaits may have re-issued the label.
      for (const t of expired) await this.env.POINTER.getByName(`tok:${hexEncode(new Uint8Array(t.hash))}`).release(row.device_id);
      for (const t of expired) this.ctx.storage.sql.exec("DELETE FROM token WHERE label = ? AND hash = ?", t.label, t.hash);
      // Their Macs leave the sum (unless re-issued meanwhile: that update already cleared the row).
      if (expired.length) {
        this.forgetGlance(expired.map((t) => t.label), false);
        const live = new Set(this.tokens().map((t) => t.label));
        this.dropLabelHits(expired.map((t) => t.label).filter((l) => !live.has(l)));
        this.planGlance(Date.now(), false);
      }
      const after = this.row();
      if (after) await this.ctx.storage.setAlarm(this.nextAlarm(after));
      return;
    }
    // Tombstone first, synchronously (no await since reading the row): an update or push that
    // arrives while the pointers are being released then gets "unknown device", not a 200 that
    // the deletion below would silently undo. If a release fails, the alarm retries; a
    // tombstone is always due.
    this.ctx.storage.sql.exec("UPDATE device SET revoked = 1");
    await this.env.POINTER.getByName(`tok:${hexEncode(new Uint8Array(row.send_token_hash))}`).release(row.device_id);
    for (const t of this.tokens()) await this.env.POINTER.getByName(`tok:${hexEncode(new Uint8Array(t.hash))}`).release(row.device_id);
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
  /** One hit in each bucket, only if every one allows it (all or nothing). */
  async take(buckets: keyof typeof IP_LIMITS | (keyof typeof IP_LIMITS)[], now: number): Promise<{ ok: true } | { ok: false; retryAfterS: number }> {
    ensureHitsTable(this.ctx.storage.sql);
    const list = Array.isArray(buckets) ? buckets : [buckets];
    const result = takeAll(this.ctx.storage.sql, list.map((b) => [b, IP_LIMITS[b]] as [string, Limit[]]), now);
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(now + HOUR + MINUTE);
    return result;
  }

  override async alarm(): Promise<void> {
    const now = Date.now();
    // Hits are kept for the longest window (a day, for registrations); the object goes once none are left.
    if (prune(this.ctx.storage.sql, now, IP_LONGEST_MS) === 0) await this.ctx.storage.deleteAll();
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
