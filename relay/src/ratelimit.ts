// Sliding-window rate limits over a Durable Object's SQLite storage. Each allowed request is
// one row; a bucket is limited by every window given (e.g. 30/minute and 300/hour).

export interface Limit {
  windowMs: number;
  max: number;
}

export type Taken = { ok: true } | { ok: false; retryAfterS: number };

export function ensureHitsTable(sql: SqlStorage): void {
  sql.exec("CREATE TABLE IF NOT EXISTS hits (bucket TEXT NOT NULL, at INTEGER NOT NULL)");
  sql.exec("CREATE INDEX IF NOT EXISTS hits_bucket_at ON hits (bucket, at)");
}

/**
 * Records one hit in `bucket` if every limit allows it. Synchronous, so it's atomic inside a
 * Durable Object: no other request can interleave between the check and the insert.
 */
export function take(sql: SqlStorage, bucket: string, limits: Limit[], now: number): Taken {
  return takeAll(sql, [[bucket, limits]], now);
}

/**
 * One hit in every bucket, only if every bucket's limits allow it (all or nothing): e.g. a
 * token's own budget and the device-wide one. Synchronous, so atomic inside a Durable Object.
 */
export function takeAll(sql: SqlStorage, buckets: [string, Limit[]][], now: number): Taken {
  let retryAfterMs = 0;
  for (const [bucket, limits] of buckets) retryAfterMs = Math.max(retryAfterMs, wait(sql, bucket, limits, now));
  if (retryAfterMs > 0) return { ok: false, retryAfterS: Math.max(1, Math.ceil(retryAfterMs / 1000)) };
  for (const [bucket] of buckets) sql.exec("INSERT INTO hits (bucket, at) VALUES (?, ?)", bucket, now);
  return { ok: true };
}

/** How long until `bucket` allows one more hit (0: now). Drops hits older than its longest window. */
function wait(sql: SqlStorage, bucket: string, limits: Limit[], now: number): number {
  const longest = Math.max(...limits.map((l) => l.windowMs));
  sql.exec("DELETE FROM hits WHERE bucket = ? AND at <= ?", bucket, now - longest);
  let retryAfterMs = 0;
  for (const limit of limits) {
    const since = now - limit.windowMs;
    const count = sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM hits WHERE bucket = ? AND at > ?", bucket, since).one().n;
    if (count >= limit.max) {
      // The hit whose expiry brings the count back under the limit.
      const row = sql
        .exec<{ at: number }>("SELECT at FROM hits WHERE bucket = ? AND at > ? ORDER BY at ASC LIMIT 1 OFFSET ?", bucket, since, count - limit.max)
        .one();
      retryAfterMs = Math.max(retryAfterMs, row.at + limit.windowMs - now);
    }
  }
  return retryAfterMs;
}

/** Drops hits older than `olderThanMs`; returns how many remain. */
export function prune(sql: SqlStorage, now: number, olderThanMs: number): number {
  sql.exec("DELETE FROM hits WHERE at <= ?", now - olderThanMs);
  return sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM hits").one().n;
}
