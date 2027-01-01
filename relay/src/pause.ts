// The kill switch. When the optional Worker secret RELAY_PAUSED is set (to anything but
// "", "0", "false", "off" or "no"), the relay sends nothing to APNs: /v1/push answers 503 with
// Retry-After, and the summed Live Activity holds its sends. Registration, signed updates
// (renewals, revokes) and challenges keep working, so phones stay registered and can still
// revoke. Flip it with `wrangler secret put RELAY_PAUSED` / `wrangler secret delete RELAY_PAUSED`
// (RUNBOOK.md). It's a secret rather than a `vars` entry so that flipping it needs no code deploy
// and a later `wrangler deploy` doesn't silently undo it.

/** What a paused relay tells senders to wait (seconds). herdr-app backs off on any 5xx anyway. */
export const PAUSED_RETRY_AFTER_S = 300;

/** How long a paused Device waits before looking at its summed activity again. */
export const PAUSED_GLANCE_RETRY_MS = PAUSED_RETRY_AFTER_S * 1000;

export function relayPaused(env: Env): boolean {
  const v = (env as Env & { RELAY_PAUSED?: unknown }).RELAY_PAUSED;
  if (typeof v !== "string") return false;
  return !["", "0", "false", "off", "no"].includes(v.trim().toLowerCase());
}
