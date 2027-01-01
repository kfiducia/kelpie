import { listDurableObjectIds, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { env, exports } from "cloudflare:workers";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ChallengeConfigError, checkChallenge, issueChallenge } from "../src/challenge";
import { b64decode, b64encode, b64urlDecode, utf8 } from "../src/encoding";
import { TEST_APNS_P8 } from "./fixtures";
import { ipKey } from "../src/index";
import {
  DEVICE_DEAD_MS,
  DEVICE_IDLE_MS,
  GLANCE_END_MS,
  GLANCE_EXPIRY_MS,
  MAC_COUNT_MAX,
  GLANCE_GAP_MS,
  GLANCE_REFRESH_MS,
  glanceNext,
  TOKEN_IDLE_MS,
  TOKEN_RENEW_MIN_MS,
  type ApnsToken,
} from "../src/objects";
import { fakeAssertion, fakeAttestation, type AttestOptions } from "./helpers";

/** The test CHALLENGE_HMAC_KEY (vitest.config.ts). */
const HMAC_KEY = "dGVzdC1vbmx5LWNoYWxsZW5nZS1rZXktMzItYnl0ZXM=";
const DAY = 24 * 60 * 60 * 1000;

async function attemptRegistration(ch: string): Promise<Response> {
  const a = await fakeAttestation({ challenge: ch });
  return call("/v1/devices", { body: { key_id: a.keyId, attestation: a.attestation, challenge: ch, apns_token: APNS_TOKEN, environment: "sandbox", name: "x" } });
}

const hexOfB64 = (b64: string) => [...atob(b64)].map((c) => c.charCodeAt(0).toString(16).padStart(2, "0")).join("");

let ipCounter = 0;
/** A fresh client IP per test, so per-IP limits don't leak between tests. */
const freshIp = () => `198.51.${Math.floor(++ipCounter / 250)}.${ipCounter % 250}`;

async function call(path: string, init: { body?: string | object; headers?: Record<string, string>; ip?: string; method?: string } = {}): Promise<Response> {
  const body = init.body === undefined ? undefined : typeof init.body === "string" ? init.body : JSON.stringify(init.body);
  return exports.default.fetch(
    new Request(`https://kelpie-push.example.workers.dev${path}`, {
      method: init.method ?? "POST",
      body,
      headers: { "cf-connecting-ip": init.ip ?? freshIp(), "content-type": "application/json", ...init.headers },
    }),
  );
}

async function challenge(ip?: string): Promise<string> {
  const res = await call("/v1/challenge", { ip });
  expect(res.status).toBe(200);
  return ((await res.json()) as { challenge: string }).challenge;
}

const APNS_TOKEN = "a".repeat(64);

interface Registered {
  deviceId: string;
  sendToken: string;
  key: CryptoKey;
  keyPair: CryptoKeyPair;
  counter: number;
}

async function register(o: Partial<AttestOptions> & { environment?: "sandbox" | "production" } = {}): Promise<Registered> {
  const ch = await challenge();
  const a = await fakeAttestation({ challenge: ch, ...o });
  const res = await call("/v1/devices", {
    body: { key_id: a.keyId, attestation: a.attestation, challenge: ch, apns_token: APNS_TOKEN, environment: o.environment ?? "sandbox", name: "Test iPhone" },
  });
  expect(res.status, await res.clone().text()).toBe(201);
  const out = (await res.json()) as { device_id: string; send_token: string };
  return { deviceId: out.device_id, sendToken: out.send_token, key: a.keyPair.privateKey, keyPair: a.keyPair, counter: 0 };
}

/** A signed POST /v1/devices/{id}; bumps the device's counter. */
async function signedUpdate(dev: Registered, fields: object, opts: { counter?: number; ch?: string } = {}): Promise<Response> {
  const body = JSON.stringify({ challenge: opts.ch ?? (await challenge()), ...fields });
  const counter = opts.counter ?? ++dev.counter;
  const assertion = await fakeAssertion(dev.key, utf8(body), counter);
  return call(`/v1/devices/${dev.deviceId}`, { body, headers: { "x-herdr-assertion": assertion } });
}

const sealed = () => ({ v: 1, ct: b64encode(new Uint8Array(1568).fill(7)), box: b64encode(new Uint8Array(200).fill(9)) });
const alert = (extra: object = {}) => ({ kind: "alert", sealed: sealed(), category: "HERDR_PERMISSION", thread: "studio.t7", priority: 10, ...extra });
let counts = { needsYou: 2, working: 5, done: 1, top: null as null, updatedMs: 0 };
const activity = (extra: object = {}) => ({ kind: "activity", event: "update", content_state: counts, stale_date: 1_797_000_900, priority: 5, ...extra });

function push(dev: Registered | string, body: object, ip?: string): Promise<Response> {
  const token = typeof dev === "string" ? dev : dev.sendToken;
  return call("/v1/push", { body, headers: { authorization: `Bearer ${token}` }, ip });
}

let apns: ReturnType<typeof vi.fn>;
let apnsAnswer: () => Response;

beforeEach(() => {
  apnsAnswer = () => new Response(null, { status: 200, headers: { "apns-id": "x" } });
  apns = vi.fn(async (_input: RequestInfo | URL, _init?: RequestInit) => apnsAnswer());
  vi.spyOn(globalThis, "fetch").mockImplementation(apns as unknown as typeof fetch);
  counts = { needsYou: 2, working: 5, done: 1, top: null, updatedMs: Date.now() };
});
afterEach(() => vi.restoreAllMocks());

function lastApns(): { url: string; headers: Headers; body: Record<string, unknown> } {
  const [input, init] = apns.mock.calls.at(-1) as [string, RequestInit];
  return { url: String(input), headers: new Headers(init.headers), body: JSON.parse(String(init.body)) };
}

describe("routing", () => {
  it("404s unknown paths and 405s non-POST", async () => {
    expect((await call("/v1/nope")).status).toBe(404);
    expect((await call("/v1/challenge", { method: "GET" })).status).toBe(405);
    const res = await call("/v1/devices/not-a-device-id", { body: {} });
    expect(res.status).toBe(404);
    expect(await res.json()).toMatchObject({ error: "not_found" });
  });
});

describe("challenges", () => {
  it("accepts an empty body or {}", async () => {
    expect((await call("/v1/challenge")).status).toBe(200);
    expect((await call("/v1/challenge", { body: "{}" })).status).toBe(200);
  });

  it("issues a stateless, HMAC-signed challenge with a 5 minute expiry", async () => {
    const before = Date.now();
    const ids = (await listDurableObjectIds(env.CHALLENGE)).length;
    const res = await call("/v1/challenge");
    const out = (await res.json()) as { challenge: string; expires_ms: number };
    expect(out.challenge).toMatch(/^[A-Za-z0-9_-]{75}$/);
    expect(out.expires_ms).toBeGreaterThanOrEqual(before + 5 * 60_000);
    expect(out.expires_ms).toBeLessThanOrEqual(Date.now() + 5 * 60_000);
    expect(await checkChallenge(HMAC_KEY, out.challenge, Date.now())).toBe(out.expires_ms);
    // Issuing stores nothing.
    expect((await listDurableObjectIds(env.CHALLENGE)).length).toBe(ids);
  });

  it("rejects expired, forged and unissued challenges", async () => {
    const old = await issueChallenge(HMAC_KEY, Date.now() - 5 * 60_000 - 1000);
    expect(await checkChallenge(HMAC_KEY, old.challenge, Date.now())).toBeNull();
    const ok = await challenge();
    const forged = ok.slice(0, -2) + (ok.at(-2) === "A" ? "B" : "A") + ok.at(-1);
    expect(await checkChallenge(HMAC_KEY, forged, Date.now())).toBeNull();
    const otherKey = await issueChallenge(b64encode(new Uint8Array(32).fill(1)), Date.now());
    expect(await checkChallenge(HMAC_KEY, otherKey.challenge, Date.now())).toBeNull();
    for (const ch of [old.challenge, forged, otherKey.challenge, "A".repeat(75)]) {
      const res = await attemptRegistration(ch);
      expect(res.status).toBe(400);
      expect(await res.json()).toMatchObject({ error: "bad_challenge" });
    }
  });

  it("is single use, even under two simultaneous consumes", async () => {
    const ch = await challenge();
    const a = await fakeAttestation({ challenge: ch });
    const body = { key_id: a.keyId, attestation: a.attestation, challenge: ch, apns_token: APNS_TOKEN, environment: "sandbox", name: "x" };
    const results = await Promise.all([call("/v1/devices", { body }), call("/v1/devices", { body })]);
    expect(results.map((r) => r.status).sort()).toEqual([201, 400]);
  });

  it("keeps the used marker until expiry, then its alarm deletes it", async () => {
    const res = await call("/v1/challenge");
    const { challenge: ch, expires_ms } = (await res.json()) as { challenge: string; expires_ms: number };
    const stub = env.CHALLENGE.getByName(ch);
    expect(await stub.markUsed(expires_ms)).toBe(true);
    expect(await stub.markUsed(expires_ms)).toBe(false);
    expect(await runInDurableObject(stub, (_o, state) => state.storage.getAlarm())).toBe(expires_ms + 60_000);
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await runInDurableObject(stub, (_o, state) => state.storage.get("used"))).toBeUndefined();
  });

  it("answers a generic 500 (and logs why) when CHALLENGE_HMAC_KEY is unusable", async () => {
    await expect(issueChallenge(undefined, Date.now())).rejects.toBeInstanceOf(ChallengeConfigError);
    await expect(issueChallenge("c2hvcnQ=", Date.now())).rejects.toBeInstanceOf(ChallengeConfigError);
  });

  it("is limited to 30 per hour per IP", async () => {
    const ip = freshIp();
    for (let i = 0; i < 30; i++) expect((await call("/v1/challenge", { ip })).status).toBe(200);
    const res = await call("/v1/challenge", { ip });
    expect(res.status).toBe(429);
    expect(Number(res.headers.get("retry-after"))).toBeGreaterThan(3500);
    expect((await call("/v1/challenge")).status).toBe(200); // another IP is fine
  });

  it("limits IPv6 clients per /64", () => {
    expect(ipKey("2001:db8:1:2:aaaa::1")).toBe("2001:db8:1:2::/64");
    expect(ipKey("2001:0db8:0001:0002:ffff:0:0:9")).toBe("2001:db8:1:2::/64");
    expect(ipKey("2001:db8::1")).toBe("2001:db8:0:0::/64");
    expect(ipKey("203.0.113.9")).toBe("203.0.113.9");
  });
});

describe("registration", () => {
  it("registers a phone and returns a device id and send token", async () => {
    const dev = await register();
    expect(dev.deviceId).toMatch(/^[A-Za-z0-9_-]{22}$/);
    expect(dev.sendToken).toMatch(/^[A-Za-z0-9_-]{43}$/);
    expect((await push(dev, alert())).status).toBe(200);
  });

  it("registers a production phone", async () => {
    const dev = await register({ environment: "production" });
    expect((await push(dev, alert())).status).toBe(200);
    expect(lastApns().url).toBe(`https://api.push.apple.com/3/device/${APNS_TOKEN}`);
  });

  const attempt = async (o: Partial<AttestOptions>, env: "sandbox" | "production", patch: (b: Record<string, unknown>) => void = () => {}) => {
    const ch = await challenge();
    const a = await fakeAttestation({ challenge: ch, ...o });
    const body: Record<string, unknown> = { key_id: a.keyId, attestation: a.attestation, challenge: ch, apns_token: APNS_TOKEN, environment: env, name: "x" };
    patch(body);
    return call("/v1/devices", { body });
  };

  for (const tweak of ["keyId", "credId", "nonce", "aaguid", "intermediateNotCA", "wrongRoot", "expired", "coseKey"] as const) {
    it(`rejects an attestation with a bad ${tweak}`, async () => {
      const res = await attempt({ tweak }, "sandbox");
      expect(res.status).toBe(400);
      expect(await res.json()).toMatchObject({ error: "attestation_failed" });
    });
  }

  it("rejects a non-zero counter, a wrong app id, and a mismatched environment", async () => {
    for (const res of [
      await attempt({ counter: 5 }, "sandbox"),
      await attempt({ appId: "98HL9432XR.com.example.other" }, "sandbox"),
      await attempt({}, "production"),
    ]) {
      expect(res.status).toBe(400);
      expect(await res.json()).toMatchObject({ error: "attestation_failed" });
    }
  });

  it("rejects an attestation made for another challenge", async () => {
    const other = await challenge();
    const res = await attempt({}, "sandbox", (b) => (b.challenge = other));
    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ error: "attestation_failed", message: "nonce mismatch" });
  });

  it("consumes the challenge: the same registration can't be replayed", async () => {
    const ch = await challenge();
    const a = await fakeAttestation({ challenge: ch });
    const body = { key_id: a.keyId, attestation: a.attestation, challenge: ch, apns_token: APNS_TOKEN, environment: "sandbox", name: "x" };
    expect((await call("/v1/devices", { body })).status).toBe(201);
    const again = await call("/v1/devices", { body });
    expect(again.status).toBe(400);
    expect(await again.json()).toMatchObject({ error: "bad_challenge" });
  });

  /** Registers with an existing App Attest key (a fresh attestation of the same key). */
  const registerWithKey = async (key: CryptoKeyPair) => {
    const ch = await challenge();
    const a = await fakeAttestation({ challenge: ch, key });
    return { res: await call("/v1/devices", { body: { key_id: a.keyId, attestation: a.attestation, challenge: ch, apns_token: APNS_TOKEN, environment: "sandbox", name: "x" } }), keyId: a.keyId };
  };

  it("409s a key that is already registered to a live device", async () => {
    const dev = await register();
    const again = await registerWithKey(dev.keyPair);
    expect(again.res.status).toBe(409);
    expect(await again.res.json()).toMatchObject({ error: "key_in_use" });
    // Still 409 once the pointer is old: the device is live.
    await runInDurableObject(env.POINTER.getByName(`key:${hexOfB64(again.keyId)}`), (_o, state) => state.storage.put("at", Date.now() - 120_000));
    expect((await registerWithKey(dev.keyPair)).res.status).toBe(409);
  });

  it("re-registers a key whose old device crashed mid-revoke (tombstone, pointers left)", async () => {
    const dev = await register();
    // Simulate a crash after the Device became a tombstone but before the pointers were released.
    await runInDurableObject(env.DEVICE.getByName(dev.deviceId), (_o, state) => state.storage.sql.exec("UPDATE device SET revoked = 1"));
    const first = await registerWithKey(dev.keyPair);
    expect(first.res.status).toBe(409); // the pointer is under a minute old: maybe a registration in progress
    await runInDurableObject(env.POINTER.getByName(`key:${hexOfB64(first.keyId)}`), (_o, state) => state.storage.put("at", Date.now() - 120_000));
    const again = await registerWithKey(dev.keyPair);
    expect(again.res.status).toBe(201);
    expect((await push(dev, alert())).status).toBe(401); // the old token is dead
    expect((await push(((await again.res.json()) as { send_token: string }).send_token, alert())).status).toBe(200);
  });

  it("re-registers a key whose old device was deleted without releasing its pointer", async () => {
    const dev = await register();
    await runInDurableObject(env.DEVICE.getByName(dev.deviceId), (_o, state) => state.storage.deleteAll());
    const ptr = env.POINTER.getByName(`key:${hexOfB64((await registerWithKey(dev.keyPair)).keyId)}`);
    await runInDurableObject(ptr, (_o, state) => state.storage.put("at", Date.now() - 120_000));
    expect((await registerWithKey(dev.keyPair)).res.status).toBe(201);
  });

  it("validates every field strictly", async () => {
    const cases: Array<(b: Record<string, unknown>) => void> = [
      (b) => (b.extra = 1),
      (b) => (b.apns_token = "zz"),
      (b) => (b.apns_token = "abc"),
      (b) => (b.environment = "staging"),
      (b) => (b.key_id = "not base64!"),
      (b) => (b.key_id = b64encode(new Uint8Array(31))),
      (b) => (b.attestation = 5),
      (b) => (b.name = "a\nb"),
      (b) => (b.name = "x".repeat(65)),
      (b) => (b.challenge = "short"),
    ];
    for (const patch of cases) {
      const res = await attempt({}, "sandbox", patch);
      expect(res.status, JSON.stringify(patch.toString())).toBe(400);
      expect(await res.json()).toMatchObject({ error: "bad_request" });
    }
    expect((await call("/v1/devices", { body: "not json" })).status).toBe(400);
    expect((await call("/v1/devices", { body: "[]" })).status).toBe(400);
    expect((await call("/v1/devices", { body: "x".repeat(40_000) })).status).toBe(413);
  });

  it("is limited to 30 per hour per IP, failures included", async () => {
    const ip = freshIp();
    for (let i = 0; i < 30; i++) expect((await call("/v1/devices", { ip, body: "{}" })).status).toBe(400);
    expect((await call("/v1/devices", { ip, body: "{}" })).status).toBe(429);
  });

  /** A genuine registration from `ip` (the challenge comes from another address). */
  async function registerFrom(ip: string): Promise<Response> {
    const ch = await challenge();
    const a = await fakeAttestation({ challenge: ch });
    return call("/v1/devices", { ip, body: { key_id: a.keyId, attestation: a.attestation, challenge: ch, apns_token: APNS_TOKEN, environment: "sandbox", name: "x" } });
  }
  const registerHits = (ip: string) =>
    runInDurableObject(env.IP_LIMITER.getByName(`ip:${ip}`), (_o, state) =>
      state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM hits WHERE bucket = 'register'").one().n,
    );

  it("allows 10 new registrations per hour and 30 per day per IP; failed ones don't count", async () => {
    const ip = freshIp();
    // Junk and failed attestations from this address use none of its registrations.
    for (let i = 0; i < 5; i++) expect((await call("/v1/devices", { ip, body: "{}" })).status).toBe(400);
    expect((await attemptRegistrationFrom(ip, "nonce")).status).toBe(400);
    expect(await registerHits(ip)).toBe(0);
    for (let i = 0; i < 10; i++) expect((await registerFrom(ip)).status).toBe(201);
    expect(await registerHits(ip)).toBe(10);
    const res = await registerFrom(ip);
    expect(res.status).toBe(429);
    expect(Number(res.headers.get("retry-after"))).toBeGreaterThan(3500);
    // Signed updates from that address still have the rest of the shared 30 per hour (17 used).
    for (let i = 0; i < 13; i++) expect((await call(`/v1/devices/${"A".repeat(22)}`, { ip, body: "{}" })).status).toBe(400);
    expect((await call(`/v1/devices/${"A".repeat(22)}`, { ip, body: "{}" })).status).toBe(429);

    // 30 registrations earlier today, none in the last hour: still refused until the day's window moves.
    const ip2 = freshIp();
    await runInDurableObject(env.IP_LIMITER.getByName(`ip:${ip2}`), (_o, state) => {
      state.storage.sql.exec("CREATE TABLE IF NOT EXISTS hits (bucket TEXT NOT NULL, at INTEGER NOT NULL)");
      for (let i = 0; i < 30; i++) state.storage.sql.exec("INSERT INTO hits (bucket, at) VALUES ('register', ?)", Date.now() - 2 * 60 * 60 * 1000);
    });
    const day = await registerFrom(ip2);
    expect(day.status).toBe(429);
    expect(Number(day.headers.get("retry-after"))).toBeGreaterThan(20 * 3600);
    // The limiter keeps a day's hits: its alarm doesn't drop them after an hour.
    expect(await runDurableObjectAlarm(env.IP_LIMITER.getByName(`ip:${ip2}`))).toBe(true);
    expect((await registerFrom(ip2)).status).toBe(429);
  });

  async function attemptRegistrationFrom(ip: string, tweak: AttestOptions["tweak"]): Promise<Response> {
    const ch = await challenge();
    const a = await fakeAttestation({ challenge: ch, tweak });
    return call("/v1/devices", { ip, body: { key_id: a.keyId, attestation: a.attestation, challenge: ch, apns_token: APNS_TOKEN, environment: "sandbox", name: "x" } });
  }
});

describe("signed updates", () => {
  it("updates the APNs token", async () => {
    const dev = await register();
    expect((await signedUpdate(dev, { apns_token: "b".repeat(64) })).status).toBe(200);
    await push(dev, alert());
    expect(lastApns().url).toBe(`https://api.sandbox.push.apple.com/3/device/${"b".repeat(64)}`);
  });

  it("requires a fresh challenge (replaying a request fails)", async () => {
    const dev = await register();
    const body = JSON.stringify({ challenge: await challenge(), apns_token: "c".repeat(64) });
    const assertion = await fakeAssertion(dev.key, utf8(body), 1);
    const send = () => call(`/v1/devices/${dev.deviceId}`, { body, headers: { "x-herdr-assertion": assertion } });
    expect((await send()).status).toBe(200);
    const again = await send();
    expect(again.status).toBe(400);
    expect(await again.json()).toMatchObject({ error: "bad_challenge" });
  });

  it("requires the counter to increase (400, not 401)", async () => {
    const dev = await register();
    expect((await signedUpdate(dev, {}, { counter: 5 })).status).toBe(200);
    const res = await signedUpdate(dev, {}, { counter: 5 });
    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ error: "bad_assertion" });
    expect((await signedUpdate(dev, {}, { counter: 4 })).status).toBe(400);
    expect((await signedUpdate(dev, {}, { counter: 6 })).status).toBe(200);
  });

  it("401s only a signature that doesn't verify; a missing assertion is 400", async () => {
    const dev = await register();
    const other = await register();
    const ch = await challenge();
    const body = JSON.stringify({ challenge: ch });
    const wrongKey = await fakeAssertion(other.key, utf8(body), 1);
    const res = await call(`/v1/devices/${dev.deviceId}`, { body, headers: { "x-herdr-assertion": wrongKey } });
    expect(res.status).toBe(401);
    expect(await res.json()).toMatchObject({ error: "bad_signature" });

    const ch2 = await challenge();
    const signed = await fakeAssertion(dev.key, utf8(JSON.stringify({ challenge: ch2 })), 1);
    const tampered = JSON.stringify({ challenge: ch2, rotate: true });
    expect((await call(`/v1/devices/${dev.deviceId}`, { body: tampered, headers: { "x-herdr-assertion": signed } })).status).toBe(401);

    expect((await call(`/v1/devices/${dev.deviceId}`, { body: JSON.stringify({ challenge: await challenge() }) })).status).toBe(400);
    const garbage = await call(`/v1/devices/${dev.deviceId}`, { body: JSON.stringify({ challenge: await challenge() }), headers: { "x-herdr-assertion": b64encode(utf8("nope")) } });
    expect(garbage.status).toBe(400);
  });

  it("404s an unknown device", async () => {
    const dev = await register();
    const body = JSON.stringify({ challenge: await challenge() });
    const res = await call(`/v1/devices/${"Q".repeat(22)}`, { body, headers: { "x-herdr-assertion": await fakeAssertion(dev.key, utf8(body), 1) } });
    expect(res.status).toBe(404);
  });

  it("rotates the send token: the old one stops working", async () => {
    const dev = await register();
    const res = await signedUpdate(dev, { rotate: true });
    expect(res.status).toBe(200);
    const { send_token } = (await res.json()) as { send_token: string };
    expect(send_token).toMatch(/^[A-Za-z0-9_-]{43}$/);
    expect(send_token).not.toBe(dev.sendToken);
    expect((await push(dev, alert())).status).toBe(401);
    expect((await push(send_token, alert())).status).toBe(200);
  });

  it("revokes: the token stops working and the device is deleted", async () => {
    const dev = await register();
    const res = await signedUpdate(dev, { revoke: true });
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({});
    expect((await push(dev, alert())).status).toBe(401);
    expect((await signedUpdate(dev, {})).status).toBe(404);
  });

  it("validates update bodies strictly", async () => {
    const dev = await register();
    for (const fields of [{ extra: 1 }, { rotate: "yes" }, { activity_token: "xyz" }, { apns_token: 7 }]) {
      const res = await signedUpdate(dev, fields);
      expect(res.status).toBe(400);
    }
    const body = JSON.stringify({ apns_token: "d".repeat(64) }); // no challenge
    expect((await call(`/v1/devices/${dev.deviceId}`, { body, headers: { "x-herdr-assertion": await fakeAssertion(dev.key, utf8(body), 99) } })).status).toBe(400);
  });
});

describe("labelled send tokens", () => {
  async function issueAll(dev: Registered, labels: string[]): Promise<Record<string, string>> {
    const res = await signedUpdate(dev, { issue_tokens: labels });
    expect(res.status, await res.clone().text()).toBe(200);
    const out = (await res.json()) as { send_tokens: Record<string, string> };
    expect(Object.keys(out.send_tokens).sort()).toEqual([...labels].sort());
    for (const t of Object.values(out.send_tokens)) expect(t).toMatch(/^[A-Za-z0-9_-]{43}$/);
    return out.send_tokens;
  }
  const issue = async (dev: Registered, label: string) => (await issueAll(dev, [label]))[label]!;
  async function pointerOf(token: string): Promise<string | null> {
    const hash = await crypto.subtle.digest("SHA-256", b64urlDecode(token)!);
    const hex = [...new Uint8Array(hash)].map((x) => x.toString(16).padStart(2, "0")).join("");
    return env.POINTER.getByName(`tok:${hex}`).get();
  }
  const revoke = async (dev: Registered, labels: string[]) => {
    const res = await signedUpdate(dev, { revoke_tokens: labels });
    expect(res.status).toBe(200);
    return ((await res.json()) as { revoked: Record<string, boolean> }).revoked;
  };

  it("issues a token per label; each pushes, and the original keeps working", async () => {
    const dev = await register();
    const a = await issue(dev, "mac-a");
    const b = await issue(dev, "mac-b");
    expect(a).not.toBe(b);
    for (const token of [a, b, dev.sendToken]) expect((await push(token, alert())).status).toBe(200);
  });

  it("issues several labels in one signed update (one challenge, one per-IP hit)", async () => {
    const dev = await register();
    const labels = Array.from({ length: 16 }, (_, i) => `mac-${i}`);
    const tokens = await issueAll(dev, labels);
    expect(new Set(Object.values(tokens)).size).toBe(16);
    expect((await push(tokens["mac-15"]!, alert())).status).toBe(200);
  });

  it("revokes one label: only that token stops working, and its pointer goes", async () => {
    const dev = await register();
    const a = await issue(dev, "mac-a");
    const b = await issue(dev, "mac-b");
    expect(await revoke(dev, ["mac-a"])).toEqual({ "mac-a": true });
    expect((await push(a, alert())).status).toBe(401);
    expect((await push(b, alert())).status).toBe(200);
    expect((await push(dev, alert())).status).toBe(200);
    expect(await pointerOf(a)).toBeNull();
    // Revoking an unknown label is a no-op that says so.
    expect(await revoke(dev, ["mac-a", "mac-b"])).toEqual({ "mac-a": false, "mac-b": true });
    expect((await push(b, alert())).status).toBe(401);
  });

  it("re-issuing a label replaces its token", async () => {
    const dev = await register();
    const first = await issue(dev, "mac-a");
    const second = await issue(dev, "mac-a");
    expect((await push(first, alert())).status).toBe(401);
    expect((await push(second, alert())).status).toBe(200);
  });

  it("revokes the original token as label legacy", async () => {
    const dev = await register();
    const a = await issue(dev, "mac-a");
    expect(await revoke(dev, ["legacy"])).toEqual({ legacy: true });
    expect((await push(dev, alert())).status).toBe(401);
    expect((await push(a, alert())).status).toBe(200);
  });

  it("rate-limits each token on its own", async () => {
    const dev = await register();
    const a = await issue(dev, "mac-a");
    const ip = freshIp();
    for (let i = 0; i < 30; i++) expect((await push(a, alert(), ip)).status).toBe(200);
    expect((await push(a, alert(), ip)).status).toBe(429);
    expect((await push(dev, alert(), ip)).status).toBe(200);
  });

  it("caps the device's alerts across all its tokens at 90 per minute", async () => {
    const dev = await register();
    const tokens = Object.values(await issueAll(dev, ["a", "b", "c", "d"]));
    const ip = freshIp();
    for (const t of tokens.slice(0, 3)) for (let i = 0; i < 30; i++) expect((await push(t, alert(), ip)).status).toBe(200);
    // The fourth token's own budget is untouched, but the device's is spent.
    const res = await push(tokens[3]!, alert(), ip);
    expect(res.status).toBe(429);
    expect(Number(res.headers.get("retry-after"))).toBeGreaterThan(0);
    // A refused push used none of the fourth token's own budget.
    const count = await runInDurableObject(env.DEVICE.getByName(dev.deviceId), (_o, state) =>
      state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM hits WHERE bucket = 'alert:d'").one().n,
    );
    expect(count).toBe(0);
  });

  it("caps labelled tokens per device at 32 (re-issuing existing labels still works)", async () => {
    const dev = await register();
    await runInDurableObject(env.DEVICE.getByName(dev.deviceId), (_o, state) => {
      state.storage.sql.exec("CREATE TABLE IF NOT EXISTS token (label TEXT PRIMARY KEY, hash BLOB NOT NULL, created_ms INTEGER NOT NULL)");
      for (let i = 0; i < 31; i++) state.storage.sql.exec("INSERT INTO token VALUES (?, ?, 0)", `l${i}`, new Uint8Array(32).fill(i).buffer);
    });
    const res = await signedUpdate(dev, { issue_tokens: ["new-1", "new-2"] });
    expect(res.status).toBe(409);
    expect(((await res.json()) as { error: string }).error).toBe("too_many_tokens");
    expect((await signedUpdate(dev, { issue_tokens: ["l3", "new-1"] })).status).toBe(200);
  });

  it("a refused batch leaves no pointers behind", async () => {
    const dev = await register();
    const res = await signedUpdate(dev, { issue_tokens: ["a", "b"] }, { counter: 0 }); // stale counter
    expect(res.status).toBe(400);
    const pointers = await listDurableObjectIds(env.POINTER);
    // Only the registration's two pointers (tok: and key:) can exist for this device.
    let mine = 0;
    for (const id of pointers) if ((await env.POINTER.get(id).get()) === dev.deviceId) mine++;
    expect(mine).toBe(2);
  });

  it("a forged or stale issue_tokens creates no token pointers (checked before claiming)", async () => {
    const dev = await register();
    const other = await register();
    const spy = vi.spyOn(env.POINTER, "getByName");
    // Signed with another device's key: the signature doesn't verify.
    const body = JSON.stringify({ challenge: await challenge(), issue_tokens: ["a", "b", "c"] });
    const forged = await fakeAssertion(other.key, utf8(body), 99);
    const res = await call(`/v1/devices/${dev.deviceId}`, { body, headers: { "x-herdr-assertion": forged } });
    expect(res.status).toBe(401);
    // A stale counter.
    expect((await signedUpdate(dev, { issue_tokens: ["a"] }, { counter: 0 })).status).toBe(400);
    expect(spy.mock.calls.filter(([name]) => String(name).startsWith("tok:"))).toEqual([]);
    // The spy does see the Worker's claims: a genuine request makes them.
    expect((await signedUpdate(dev, { issue_tokens: ["a"] })).status).toBe(200);
    expect(spy.mock.calls.filter(([name]) => String(name).startsWith("tok:")).length).toBeGreaterThan(0);
    spy.mockRestore();
  });

  it("revoking the device kills every labelled token and releases its pointers", async () => {
    const dev = await register();
    const a = await issue(dev, "mac-a");
    expect((await signedUpdate(dev, { revoke: true })).status).toBe(200);
    expect((await push(a, alert())).status).toBe(401);
    expect(await pointerOf(a)).toBeNull();
  });

  it("the expiry alarm releases labelled token pointers too", async () => {
    const dev = await register();
    const a = await issue(dev, "mac-a");
    const stub = env.DEVICE.getByName(dev.deviceId);
    await runInDurableObject(stub, (_o, state) => {
      state.storage.sql.exec("UPDATE device SET updated_ms = ?", Date.now() - DEVICE_IDLE_MS - 1000);
    });
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await pointerOf(a)).toBeNull();
    expect((await push(a, alert())).status).toBe(401);
  });

  it("validates labels and refuses mixing token operations", async () => {
    const dev = await register();
    for (const fields of [
      { issue_tokens: [] },
      { issue_tokens: "a" },
      { issue_tokens: [""] },
      { issue_tokens: ["a b"] },
      { issue_tokens: ["x".repeat(65)] },
      { issue_tokens: ["legacy"] },
      { issue_tokens: ["a", "a"] },
      { issue_tokens: Array.from({ length: 17 }, (_, i) => `l${i}`) },
      { revoke_tokens: [7] },
      { issue_tokens: ["a"], revoke_tokens: ["b"] },
      { issue_tokens: ["a"], rotate: true },
      { revoke_tokens: ["a"], revoke: true },
    ]) {
      expect((await signedUpdate(dev, fields)).status, JSON.stringify(fields)).toBe(400);
    }
  });

  describe("expiry and renewal (90 days without the phone reaching that Mac)", () => {
    const stubOf = (dev: Registered) => env.DEVICE.getByName(dev.deviceId);
    const renewedMs = (dev: Registered, label: string) =>
      runInDurableObject(stubOf(dev), (_o, state) =>
        state.storage.sql.exec<{ r: number }>("SELECT renewed_ms AS r FROM token WHERE label = ?", label).one().r,
      );
    const setRenewed = (dev: Registered, label: string, ms: number) =>
      runInDurableObject(stubOf(dev), (_o, state) => state.storage.sql.exec("UPDATE token SET renewed_ms = ? WHERE label = ?", ms, label));
    const renew = async (dev: Registered, labels: string[]) => {
      const res = await signedUpdate(dev, { renew_tokens: labels });
      expect(res.status, await res.clone().text()).toBe(200);
      return (await res.json()) as { renewed: Record<string, boolean>; expires_ms: Record<string, number> };
    };
    const near = (a: number, b: number) => expect(Math.abs(a - b)).toBeLessThan(5_000);

    it("issuing answers each token's expiry, 90 days out", async () => {
      const dev = await register();
      const res = await signedUpdate(dev, { issue_tokens: ["mac-a"] });
      const out = (await res.json()) as { expires_ms: Record<string, number> };
      near(out.expires_ms["mac-a"]!, Date.now() + TOKEN_IDLE_MS);
      near(await renewedMs(dev, "mac-a"), Date.now());
    });

    it("refuses a token 90 days after its last renewal with 401 token_expired; others keep working", async () => {
      const dev = await register();
      const a = await issue(dev, "mac-a");
      const b = await issue(dev, "mac-b");
      await setRenewed(dev, "mac-a", Date.now() - TOKEN_IDLE_MS - 1000);
      const res = await push(a, alert());
      expect(res.status).toBe(401);
      expect(((await res.json()) as { error: string }).error).toBe("token_expired");
      expect((await push(b, alert())).status).toBe(200);
      expect((await push(dev, alert())).status).toBe(200); // the original token doesn't expire this way
      // A day short of 90 still works.
      await setRenewed(dev, "mac-b", Date.now() - TOKEN_IDLE_MS + DAY);
      expect((await push(b, alert())).status).toBe(200);
    });

    it("a Mac's own pushes never renew its token", async () => {
      const dev = await register();
      const a = await issue(dev, "mac-a");
      const old = Date.now() - 50 * DAY;
      await setRenewed(dev, "mac-a", old);
      for (let i = 0; i < 3; i++) expect((await push(a, alert())).status).toBe(200);
      expect(await renewedMs(dev, "mac-a")).toBe(old);
    });

    it("the alarm comes due at the first token's expiry and releases it like a revoke", async () => {
      const dev = await register();
      const a = await issue(dev, "mac-a");
      const b = await issue(dev, "mac-b");
      await setRenewed(dev, "mac-a", Date.now() - TOKEN_IDLE_MS + DAY);
      // Any signed update reschedules: now the token's expiry (a day out) is first, not the device's.
      expect((await signedUpdate(dev, {})).status).toBe(200);
      const alarm = await runInDurableObject(stubOf(dev), (_o, state) => state.storage.getAlarm());
      near(alarm!, Date.now() + DAY);
      await setRenewed(dev, "mac-a", Date.now() - TOKEN_IDLE_MS - 1000);
      expect(await runDurableObjectAlarm(stubOf(dev))).toBe(true);
      expect(await pointerOf(a)).toBeNull();
      expect((await push(a, alert())).status).toBe(401);
      // The device, its other token and the original stay, and the next alarm is set.
      expect(await stubOf(dev).live()).toBe(true);
      expect((await push(b, alert())).status).toBe(200);
      expect((await push(dev, alert())).status).toBe(200);
      const labels = await runInDurableObject(stubOf(dev), (_o, state) => state.storage.sql.exec<{ label: string }>("SELECT label FROM token").toArray());
      expect(labels.map((l) => l.label)).toEqual(["mac-b"]);
      expect(await runInDurableObject(stubOf(dev), (_o, state) => state.storage.getAlarm())).not.toBeNull();
    });

    it("a failed pointer release keeps the expired row, so the retried alarm still finds and releases it", async () => {
      const dev = await register();
      const a = await issue(dev, "mac-a");
      await setRenewed(dev, "mac-a", Date.now() - TOKEN_IDLE_MS - 1000);
      const real = env.POINTER.getByName.bind(env.POINTER);
      const spy = vi.spyOn(env.POINTER, "getByName").mockImplementation(((name: string) => {
        if (name.startsWith("tok:")) return { release: async () => { throw new Error("release failed"); } };
        return real(name);
      }) as typeof env.POINTER.getByName);
      await expect(runDurableObjectAlarm(stubOf(dev))).rejects.toThrow();
      spy.mockRestore();
      // The row is still there (and still refused), so the retry knows which pointer to release.
      expect(await runInDurableObject(stubOf(dev), (_o, state) => state.storage.sql.exec("SELECT label FROM token").toArray().length)).toBe(1);
      expect(((await (await push(a, alert())).json()) as { error: string }).error).toBe("token_expired");
      // Armed an hour out and run by hand: an alarm armed for now is fired by the runtime itself,
      // and a runDurableObjectAlarm landing while that run awaits its pointer releases finds no
      // alarm set (false), which made this test fail about one run in seven.
      await runInDurableObject(stubOf(dev), (_o, state) => state.storage.setAlarm(Date.now() + 60 * 60_000));
      expect(await runDurableObjectAlarm(stubOf(dev))).toBe(true);
      expect(await pointerOf(a)).toBeNull();
      expect(await runInDurableObject(stubOf(dev), (_o, state) => state.storage.sql.exec("SELECT label FROM token").toArray().length)).toBe(0);
    });

    it("renew_tokens restarts a live token's 90 days", async () => {
      const dev = await register();
      const a = await issue(dev, "mac-a");
      await setRenewed(dev, "mac-a", Date.now() - 80 * DAY);
      const out = await renew(dev, ["mac-a"]);
      expect(out.renewed).toEqual({ "mac-a": true });
      near(out.expires_ms["mac-a"]!, Date.now() + TOKEN_IDLE_MS);
      near(await renewedMs(dev, "mac-a"), Date.now());
      expect((await push(a, alert())).status).toBe(200);
    });

    it("renews at most about once a day: a sooner renewal keeps the stored time", async () => {
      const dev = await register();
      await issue(dev, "mac-a");
      const recent = Date.now() - TOKEN_RENEW_MIN_MS + 60_000;
      await setRenewed(dev, "mac-a", recent);
      const out = await renew(dev, ["mac-a"]);
      expect(out.renewed).toEqual({ "mac-a": true });
      expect(out.expires_ms["mac-a"]).toBe(recent + TOKEN_IDLE_MS);
      expect(await renewedMs(dev, "mac-a")).toBe(recent);
      // A clock set back (stored time in the future) changes nothing either.
      const future = Date.now() + DAY;
      await setRenewed(dev, "mac-a", future);
      expect((await renew(dev, ["mac-a"])).expires_ms["mac-a"]).toBe(future + TOKEN_IDLE_MS);
      // Past the window it moves.
      await setRenewed(dev, "mac-a", Date.now() - TOKEN_RENEW_MIN_MS - 1000);
      await renew(dev, ["mac-a"]);
      near(await renewedMs(dev, "mac-a"), Date.now());
    });

    it("answers false for an expired or unknown label (deleting the expired one), so the phone re-issues", async () => {
      const dev = await register();
      const a = await issue(dev, "mac-a");
      await setRenewed(dev, "mac-a", Date.now() - TOKEN_IDLE_MS - 1000);
      const out = await renew(dev, ["mac-a", "never-issued"]);
      expect(out.renewed).toEqual({ "mac-a": false, "never-issued": false });
      expect(out.expires_ms).toEqual({});
      expect(await pointerOf(a)).toBeNull();
      expect((await push(a, alert())).status).toBe(401);
      // The existing issue path gives that Mac a fresh token.
      const fresh = await issue(dev, "mac-a");
      expect((await push(fresh, alert())).status).toBe(200);
    });

    it("renewing needs a valid signature, a fresh counter and challenge", async () => {
      const dev = await register();
      const other = await register();
      await issue(dev, "mac-a");
      const old = Date.now() - 50 * DAY;
      await setRenewed(dev, "mac-a", old);
      const body = JSON.stringify({ challenge: await challenge(), renew_tokens: ["mac-a"] });
      const forged = await fakeAssertion(other.key, utf8(body), 99);
      expect((await call(`/v1/devices/${dev.deviceId}`, { body, headers: { "x-herdr-assertion": forged } })).status).toBe(401);
      expect((await signedUpdate(dev, { renew_tokens: ["mac-a"] }, { counter: 0 })).status).toBe(400);
      const ch = await challenge();
      expect((await signedUpdate(dev, { renew_tokens: ["mac-a"] }, { ch })).status).toBe(200);
      await setRenewed(dev, "mac-a", old);
      expect((await signedUpdate(dev, { renew_tokens: ["mac-a"] }, { ch })).status).toBe(400); // used challenge
      expect(await renewedMs(dev, "mac-a")).toBe(old);
      // Unsigned: no assertion at all.
      const plain = await call(`/v1/devices/${dev.deviceId}`, { body: { challenge: await challenge(), renew_tokens: ["mac-a"] } });
      expect(plain.status).toBe(400);
      expect(await renewedMs(dev, "mac-a")).toBe(old);
    });

    it("gives tokens from before expiry existed their 90 days from when this version first sees them", async () => {
      const dev = await register();
      const a = await issue(dev, "mac-a");
      // The table as #83 made it: no renewed_ms, and a token issued long ago.
      await runInDurableObject(stubOf(dev), (o, state) => {
        const sql = state.storage.sql;
        sql.exec("CREATE TABLE token_old (label TEXT PRIMARY KEY, hash BLOB NOT NULL, created_ms INTEGER NOT NULL)");
        sql.exec("INSERT INTO token_old SELECT label, hash, ? FROM token", Date.now() - 200 * DAY);
        sql.exec("DROP TABLE token");
        sql.exec("ALTER TABLE token_old RENAME TO token");
        (o as unknown as { tokensMigrated: boolean }).tokensMigrated = false;
      });
      expect((await push(a, alert())).status).toBe(200);
      near(await renewedMs(dev, "mac-a"), Date.now());
      // And the table keeps working for issuing, renewing and the alarm.
      const b = await issue(dev, "mac-b");
      expect((await renew(dev, ["mac-a", "mac-b"])).renewed).toEqual({ "mac-a": true, "mac-b": true });
      expect(await runDurableObjectAlarm(stubOf(dev))).toBe(true);
      expect((await push(b, alert())).status).toBe(200);
    });

    it("validates renew_tokens", async () => {
      const dev = await register();
      for (const fields of [
        { renew_tokens: [] },
        { renew_tokens: ["legacy"] },
        { renew_tokens: ["a", "a"] },
        { renew_tokens: Array.from({ length: 17 }, (_, i) => `l${i}`) },
        { renew_tokens: ["a"], issue_tokens: ["b"] },
        { renew_tokens: ["a"], revoke_tokens: ["b"] },
        { renew_tokens: ["a"], rotate: true },
      ]) {
        expect((await signedUpdate(dev, fields)).status, JSON.stringify(fields)).toBe(400);
      }
    });
  });
});

describe("push: alerts", () => {
  it("sends a fixed visible alert with the sealed blob as h", async () => {
    const dev = await register();
    const res = await push(dev, alert());
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ apns: 200 });
    const sent = lastApns();
    expect(sent.url).toBe(`https://api.sandbox.push.apple.com/3/device/${APNS_TOKEN}`);
    expect(sent.headers.get("apns-topic")).toBe("com.kfiducia.kelpie");
    expect(sent.headers.get("apns-push-type")).toBe("alert");
    expect(sent.headers.get("apns-priority")).toBe("10");
    expect(Number(sent.headers.get("apns-expiration"))).toBeGreaterThan(Date.now() / 1000);
    expect(sent.headers.get("authorization")).toMatch(/^bearer [\w-]+\.[\w-]+\.[\w-]+$/);
    expect(sent.body).toEqual({
      aps: {
        alert: { title: "Kelpie", body: "An agent needs you" },
        "mutable-content": 1,
        sound: "default",
        category: "HERDR_PERMISSION",
        "thread-id": "studio.t7",
      },
      h: sealed(),
    });
  });

  it("signs a valid ES256 provider token with the sandbox key id and team", async () => {
    // The provider token is shared and reused for 40 minutes, so an earlier test's may be seconds
    // old (under load, more than the 5 s allowed below): start from none, so this push signs one.
    await runInDurableObject(env.APNS_TOKEN.getByName("sandbox"), (_o, state) => state.storage.delete("token"));
    const dev = await register();
    await push(dev, alert());
    const jwt = lastApns().headers.get("authorization")!.slice("bearer ".length);
    const [hp, cp, sp] = jwt.split(".") as [string, string, string];
    const [h, c] = [hp, cp].map((p) => JSON.parse(new TextDecoder().decode(b64urlDecode(p)!)));
    // The signature verifies with the public half of the (test) .p8.
    const der = b64decode(TEST_APNS_P8.replace(/-----[A-Z ]+-----/g, "").replace(/\s+/g, ""))!;
    const priv = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, true, ["sign"]);
    const { d: _d, ...jwk } = (await crypto.subtle.exportKey("jwk", priv)) as JsonWebKey;
    const pub = await crypto.subtle.importKey("jwk", { ...jwk, key_ops: ["verify"] }, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
    expect(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, pub, b64urlDecode(sp)!, utf8(`${hp}.${cp}`))).toBe(true);
    expect(h).toEqual({ alg: "ES256", kid: "SANDBOXKID" });
    expect(c.iss).toBe("98HL9432XR");
    expect(Math.abs(c.iat - Date.now() / 1000)).toBeLessThan(5);
  });

  it("omits an empty category and thread", async () => {
    const dev = await register();
    await push(dev, alert({ category: "", thread: "", priority: 5 }));
    expect(lastApns().body.aps).toEqual({ alert: { title: "Kelpie", body: "An agent needs you" }, "mutable-content": 1, sound: "default" });
    expect(lastApns().headers.get("apns-priority")).toBe("5");
  });

  it("rejects anything that could change the visible text or isn't a sealed blob", async () => {
    const dev = await register();
    const bad = [
      alert({ aps: { alert: "hi" } }),
      alert({ title: "hi" }),
      alert({ sealed: { ...sealed(), v: 2 } }),
      alert({ sealed: { ...sealed(), ct: b64encode(new Uint8Array(1567)) } }),
      alert({ sealed: { ...sealed(), box: b64encode(new Uint8Array(3001)) } }),
      alert({ sealed: { ...sealed(), box: "" } }),
      alert({ sealed: { ...sealed(), extra: "x" } }),
      alert({ sealed: { ...sealed(), ct: "not base64" } }),
      alert({ category: "OTHER" }),
      alert({ thread: "t".repeat(65) }),
      alert({ thread: "a\u0000b" }),
      alert({ thread: "studio/t7" }),
      alert({ thread: "a b" }),
      alert({ thread: "é" }),
      alert({ priority: 7 }),
      { kind: "other" },
    ];
    for (const body of bad) {
      const res = await push(dev, body);
      expect(res.status, JSON.stringify(body).slice(0, 80)).toBe(400);
    }
    expect(apns).not.toHaveBeenCalled();
  });

  it("rejects a payload over 4096 bytes", async () => {
    const dev = await register();
    const res = await push(dev, alert({ sealed: { ...sealed(), box: b64encode(new Uint8Array(3000)) }, thread: "t".repeat(64) }));
    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ message: expect.stringMatching(/4096/) });
  });

  it("401s an unknown or malformed send token", async () => {
    expect((await push("A".repeat(43), alert())).status).toBe(401);
    expect((await push("short", alert())).status).toBe(401);
    expect((await call("/v1/push", { body: alert() })).status).toBe(401);
    expect(apns).not.toHaveBeenCalled();
  });

  it("limits alerts to 30 per minute per token", async () => {
    const dev = await register();
    for (let i = 0; i < 30; i++) expect((await push(dev, alert())).status).toBe(200);
    const res = await push(dev, alert());
    expect(res.status).toBe(429);
    expect(Number(res.headers.get("retry-after"))).toBeGreaterThan(0);
    expect(Number(res.headers.get("retry-after"))).toBeLessThanOrEqual(60);
    expect(apns).toHaveBeenCalledTimes(30);
  });

  it("limits alerts to 300 per hour per token", async () => {
    const dev = await register();
    // Seed 300 hits spread over the last hour, then one more push must be refused.
    await runInDurableObject(env.DEVICE.getByName(dev.deviceId), (_o, state) => {
      for (let i = 0; i < 300; i++) state.storage.sql.exec("INSERT INTO hits (bucket, at) VALUES ('alert', ?)", Date.now() - 3_000_000 + i);
    });
    const res = await push(dev, alert());
    expect(res.status).toBe(429);
    expect(Number(res.headers.get("retry-after"))).toBeGreaterThan(500);
  });

  it("limits each IP to 1200 pushes per hour across tokens", async () => {
    const ip = freshIp();
    await runInDurableObject(env.IP_LIMITER.getByName(`ip:${ip}`), (_o, state) => {
      state.storage.sql.exec("CREATE TABLE IF NOT EXISTS hits (bucket TEXT NOT NULL, at INTEGER NOT NULL)");
      for (let i = 0; i < 1200; i++) state.storage.sql.exec("INSERT INTO hits (bucket, at) VALUES ('push', ?)", Date.now() - 1000);
    });
    const dev = await register();
    expect((await push(dev, alert(), ip)).status).toBe(429);
    expect((await push(dev, alert())).status).toBe(200);
  });
});

describe("push: APNs answers", () => {
  it("410 from APNs marks the token dead: 410 gone until the phone updates it", async () => {
    const dev = await register();
    apnsAnswer = () => new Response(JSON.stringify({ reason: "Unregistered" }), { status: 410 });
    const res = await push(dev, alert());
    expect(res.status).toBe(410);
    expect(await res.json()).toMatchObject({ error: "gone", apns: 410, reason: "Unregistered" });
    apnsAnswer = () => new Response(null, { status: 200 });
    const again = await push(dev, alert());
    expect(again.status).toBe(410);
    expect(await again.json()).toMatchObject({ error: "gone" });
    expect(apns).toHaveBeenCalledTimes(1);
    expect((await signedUpdate(dev, { apns_token: "e".repeat(64) })).status).toBe(200);
    expect((await push(dev, alert())).status).toBe(200);
  });

  it("400 BadDeviceToken is treated like 410", async () => {
    const dev = await register();
    apnsAnswer = () => new Response(JSON.stringify({ reason: "BadDeviceToken" }), { status: 400 });
    expect((await push(dev, alert())).status).toBe(410);
    expect((await push(dev, alert())).status).toBe(410);
    expect(apns).toHaveBeenCalledTimes(1);
  });

  it("mirrors other APNs errors with their reason", async () => {
    const dev = await register();
    apnsAnswer = () => new Response(JSON.stringify({ reason: "PayloadTooLarge" }), { status: 413 });
    let res = await push(dev, alert());
    expect(res.status).toBe(413);
    expect(await res.json()).toEqual({ apns: 413, reason: "PayloadTooLarge" });
    apnsAnswer = () => new Response(JSON.stringify({ reason: "ServiceUnavailable" }), { status: 503 });
    res = await push(dev, alert());
    expect(res.status).toBe(503);
    apnsAnswer = () => new Response(JSON.stringify({ reason: "TooManyRequests" }), { status: 429 });
    res = await push(dev, alert());
    expect(res.status).toBe(429);
    expect(res.headers.get("retry-after")).toBe("60");
  });

  it("turns provider-token errors and network failures into 502 (a relay fault)", async () => {
    const dev = await register();
    apnsAnswer = () => new Response(JSON.stringify({ reason: "InvalidProviderToken" }), { status: 403 });
    let res = await push(dev, alert());
    expect(res.status).toBe(502);
    expect(await res.json()).toEqual({ apns: 403, reason: "InvalidProviderToken" });
    apns.mockImplementationOnce(async () => {
      throw new TypeError("network down");
    });
    res = await push(dev, alert());
    expect(res.status).toBe(502);
    expect(await res.json()).toEqual({ apns: 0, reason: "Unreachable" });
  });
});

describe("push: Live Activity", () => {
  it("409s without an activity token", async () => {
    const dev = await register();
    const res = await push(dev, activity());
    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ error: "no_activity" });
  });

  it("sends counts only, to the stored activity token", async () => {
    const dev = await register();
    const tok = "f".repeat(160);
    expect((await signedUpdate(dev, { activity_token: tok })).status).toBe(200);
    const res = await push(dev, activity());
    expect(res.status).toBe(200);
    const sent = lastApns();
    expect(sent.url).toBe(`https://api.sandbox.push.apple.com/3/device/${tok}`);
    expect(sent.headers.get("apns-topic")).toBe("com.kfiducia.kelpie.push-type.liveactivity");
    expect(sent.headers.get("apns-push-type")).toBe("liveactivity");
    expect(sent.headers.get("apns-priority")).toBe("5");
    const aps = sent.body.aps as Record<string, unknown>;
    const sentMs = (aps["content-state"] as Record<string, unknown>).sentMs as number;
    expect(Math.abs(sentMs - Date.now())).toBeLessThan(5_000);
    expect(sent.body).toEqual({ aps: { timestamp: aps.timestamp, event: "update", "content-state": { ...counts, src: "mac", sentMs }, "stale-date": 1_797_000_900 } });
    expect(Math.abs((aps.timestamp as number) - Date.now() / 1000)).toBeLessThan(5);
  });

  it("sends end with a dismissal date", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    const res = await push(dev, { kind: "activity", event: "end", content_state: counts, dismissal_date: 1_797_000_060, priority: 10 });
    expect(res.status).toBe(200);
    expect((lastApns().body.aps as Record<string, unknown>)["dismissal-date"]).toBe(1_797_000_060);
  });

  it("rejects anything but counts", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    const bad = [
      activity({ content_state: { ...counts, top: "secret agent title" } }),
      activity({ content_state: { ...counts, extra: 1 } }),
      activity({ content_state: { needsYou: 1, working: 1, done: 1, top: null } }),
      activity({ content_state: { ...counts, needsYou: 10001 } }),
      activity({ content_state: { ...counts, working: -1 } }),
      activity({ content_state: { ...counts, done: 1.5 } }),
      activity({ content_state: { ...counts, done: "1" } }),
      activity({ event: "start" }),
      activity({ dismissal_date: 5 }),
      activity({ alert: { title: "x" } }),
      activity({ stale_date: "soon" }),
      activity({ content_state: { ...counts, updatedMs: Date.now() + 25 * 60 * 60 * 1000 } }),
      activity({ content_state: { ...counts, updatedMs: Date.now() - 25 * 60 * 60 * 1000 } }),
      activity({ content_state: { ...counts, updatedMs: 0 } }),
    ];
    for (const body of bad) expect((await push(dev, body)).status, JSON.stringify(body).slice(0, 120)).toBe(400);
    expect(apns).not.toHaveBeenCalled();
  });

  it("limits activity pushes to 1 per 10 s per token", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    expect((await push(dev, activity())).status).toBe(200);
    const res = await push(dev, activity());
    expect(res.status).toBe(429);
    expect(Number(res.headers.get("retry-after"))).toBeLessThanOrEqual(10);
    // Alerts have their own budget.
    expect((await push(dev, alert())).status).toBe(200);
  });

  it("410 marks only the activity token dead; clearing or replacing it recovers", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    apnsAnswer = () => new Response(JSON.stringify({ reason: "Unregistered" }), { status: 410 });
    expect((await push(dev, activity())).status).toBe(410);
    apnsAnswer = () => new Response(null, { status: 200 });
    expect((await push(dev, alert())).status).toBe(200);
    expect((await signedUpdate(dev, { activity_token: null })).status).toBe(200);
    expect((await push(dev, activity())).status).toBe(409);
  });
});

describe("crash safety of rotation", () => {
  it("a new pointer claimed before the Device committed leads nowhere (step 1 done, step 2 not)", async () => {
    const dev = await register();
    const orphan = crypto.getRandomValues(new Uint8Array(32));
    const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", orphan));
    await env.POINTER.getByName(`tok:${[...hash].map((b) => b.toString(16).padStart(2, "0")).join("")}`).claim(dev.deviceId, Date.now());
    const orphanToken = btoa(String.fromCharCode(...orphan)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
    expect((await push(orphanToken, alert())).status).toBe(401);
    expect((await push(dev, alert())).status).toBe(200); // the old token still works
  });

  it("an old pointer left behind after the Device committed is refused (step 3 not done)", async () => {
    const dev = await register();
    const res = await signedUpdate(dev, { rotate: true });
    const { send_token } = (await res.json()) as { send_token: string };
    const oldHash = new Uint8Array(await crypto.subtle.digest("SHA-256", b64urlDecode(dev.sendToken)!));
    await env.POINTER.getByName(`tok:${[...oldHash].map((b) => b.toString(16).padStart(2, "0")).join("")}`).claim(dev.deviceId, Date.now());
    expect((await push(dev, alert())).status).toBe(401);
    expect((await push(send_token, alert())).status).toBe(200);
  });

  it("a rotation whose assertion fails leaves the old token working", async () => {
    const dev = await register();
    expect((await signedUpdate(dev, { rotate: true }, { counter: 0 })).status).toBe(400);
    expect((await push(dev, alert())).status).toBe(200);
  });

  it("a revoke that crashed before deleting the tombstone is finished by the alarm", async () => {
    const dev = await register();
    const stub = env.DEVICE.getByName(dev.deviceId);
    const keyId = await runInDurableObject(stub, async (_o, state) => {
      state.storage.sql.exec("UPDATE device SET revoked = 1");
      await state.storage.setAlarm(Date.now() + 60 * 60_000); // run by hand below
      return state.storage.sql.exec<{ key_id: string }>("SELECT key_id FROM device").one().key_id;
    });
    expect((await push(dev, alert())).status).toBe(401);
    expect(await env.POINTER.getByName(`key:${keyId}`).get()).toBe(dev.deviceId);
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await stub.live()).toBe(false);
    expect(await env.POINTER.getByName(`key:${keyId}`).get()).toBeNull();
  });
});

describe("concurrent updates", () => {
  it("one request replayed twice at once: one succeeds", async () => {
    const dev = await register();
    const body = JSON.stringify({ challenge: await challenge(), apns_token: "c".repeat(64) });
    const assertion = await fakeAssertion(dev.key, utf8(body), 1);
    const send = () => call(`/v1/devices/${dev.deviceId}`, { body, headers: { "x-herdr-assertion": assertion } });
    const results = await Promise.all([send(), send()]);
    expect(results.map((r) => r.status).sort()).toEqual([200, 400]);
  });

  it("two updates with the same counter at once: one succeeds", async () => {
    const dev = await register();
    const make = async () => {
      const body = JSON.stringify({ challenge: await challenge() });
      return { body, assertion: await fakeAssertion(dev.key, utf8(body), 1) };
    };
    const [a, b] = await Promise.all([make(), make()]);
    const results = await Promise.all(
      [a, b].map((x) => call(`/v1/devices/${dev.deviceId}`, { body: x.body, headers: { "x-herdr-assertion": x.assertion } })),
    );
    expect(results.map((r) => r.status).sort()).toEqual([200, 400]);
  });
});

describe("device expiry", () => {
  const alarmOf = (dev: Registered) => runInDurableObject(env.DEVICE.getByName(dev.deviceId), (_o, state) => state.storage.getAlarm());

  it("schedules deletion 60 days after registration, and each update pushes it back", async () => {
    const dev = await register();
    const at = await alarmOf(dev);
    expect(Math.abs(at! - (Date.now() + DEVICE_IDLE_MS))).toBeLessThan(5_000);
    await runInDurableObject(env.DEVICE.getByName(dev.deviceId), async (_o, state) => {
      state.storage.sql.exec("UPDATE device SET updated_ms = ?", Date.now() - 30 * DAY);
      await state.storage.setAlarm(Date.now() + 30 * DAY);
    });
    expect((await signedUpdate(dev, {})).status).toBe(200);
    expect(Math.abs((await alarmOf(dev))! - (Date.now() + DEVICE_IDLE_MS))).toBeLessThan(5_000);
  });

  it("deletes a device idle for 60 days and releases its pointers", async () => {
    const dev = await register();
    const stub = env.DEVICE.getByName(dev.deviceId);
    const keyId = await runInDurableObject(stub, (_o, state) => {
      state.storage.sql.exec("UPDATE device SET updated_ms = ?", Date.now() - DEVICE_IDLE_MS - 1000);
      return state.storage.sql.exec<{ key_id: string }>("SELECT key_id FROM device").one().key_id;
    });
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await stub.live()).toBe(false);
    expect((await push(dev, alert())).status).toBe(401);
    expect(await env.POINTER.getByName(`key:${keyId}`).get()).toBeNull();
    expect((await signedUpdate(dev, {})).status).toBe(404);
  });

  it("deletes a device 14 days after APNs called its token dead", async () => {
    const dev = await register();
    apnsAnswer = () => new Response(JSON.stringify({ reason: "Unregistered" }), { status: 410 });
    expect((await push(dev, alert())).status).toBe(410);
    expect(Math.abs((await alarmOf(dev))! - (Date.now() + DEVICE_DEAD_MS))).toBeLessThan(5_000);
    const stub = env.DEVICE.getByName(dev.deviceId);
    await runInDurableObject(stub, (_o, state) => state.storage.sql.exec("UPDATE device SET apns_dead_ms = ?", Date.now() - DEVICE_DEAD_MS - 1000));
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await stub.live()).toBe(false);
  });

  it("keeps a device whose alarm fires early, and reschedules it", async () => {
    const dev = await register();
    const stub = env.DEVICE.getByName(dev.deviceId);
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await stub.live()).toBe(true);
    expect(Math.abs((await alarmOf(dev))! - (Date.now() + DEVICE_IDLE_MS))).toBeLessThan(5_000);
  });
});

describe("APNs provider token", () => {
  type Stored = { jwt: string; at: number; fingerprint: string };

  it("is signed once for concurrent requests and reused for 40 minutes", async () => {
    const stub = env.APNS_TOKEN.getByName("sandbox");
    await runInDurableObject(stub, async (o: ApnsToken, state) => {
      await state.storage.delete("token");
      const before = o.signed;
      const tokens = await Promise.all([1, 2, 3, 4, 5].map(() => o.token("sandbox")));
      expect(new Set(tokens.map((t) => t!.jwt)).size).toBe(1);
      expect(o.signed - before).toBe(1);
      // iat comes from the object's own clock.
      expect(Math.abs(tokens[0]!.at - Date.now())).toBeLessThan(5_000);
      const stored = (await state.storage.get<Stored>("token"))!;
      await state.storage.put("token", { ...stored, at: Date.now() - 39 * 60_000 });
      expect((await o.token("sandbox"))!.jwt).toBe(tokens[0]!.jwt);
      expect(o.signed - before).toBe(1);
      await state.storage.put("token", { ...stored, at: Date.now() - 41 * 60_000 });
      expect((await o.token("sandbox"))!.jwt).not.toBe(tokens[0]!.jwt);
      expect(o.signed - before).toBe(2);
    });
  });

  it("re-signs after APNs rejects it, at most once per 20 minutes", async () => {
    const stub = env.APNS_TOKEN.getByName("production");
    const dev = await register({ environment: "production" });
    const jwtOf = () => lastApns().headers.get("authorization")!;
    expect((await push(dev, alert())).status).toBe(200);
    const first = jwtOf();
    // Earlier tests may have forced a re-sign; start this one with that window open.
    await runInDurableObject(stub, (_o, state) => state.storage.delete("forced"));

    apnsAnswer = () => new Response(JSON.stringify({ reason: "ExpiredProviderToken" }), { status: 403 });
    expect((await push(dev, alert())).status).toBe(502);
    apnsAnswer = () => new Response(null, { status: 200 });
    expect((await push(dev, alert())).status).toBe(200);
    const second = jwtOf();
    expect(second).not.toBe(first);

    // Rejected again within 20 minutes: no second forced re-sign.
    apnsAnswer = () => new Response(JSON.stringify({ reason: "InvalidProviderToken" }), { status: 403 });
    expect((await push(dev, alert())).status).toBe(502);
    apnsAnswer = () => new Response(null, { status: 200 });
    expect((await push(dev, alert())).status).toBe(200);
    expect(jwtOf()).toBe(second);

    // Other 403 reasons don't touch the token.
    await runInDurableObject(stub, (_o, state) => state.storage.delete("forced"));
    apnsAnswer = () => new Response(JSON.stringify({ reason: "BadCertificateEnvironment" }), { status: 403 });
    expect((await push(dev, alert())).status).toBe(502);
    apnsAnswer = () => new Response(null, { status: 200 });
    expect((await push(dev, alert())).status).toBe(200);
    expect(jwtOf()).toBe(second);
  });

  it("ignores a rejection of a token that was already replaced", async () => {
    await runInDurableObject(env.APNS_TOKEN.getByName("sandbox"), async (o: ApnsToken, state) => {
      await state.storage.deleteAll();
      const t = (await o.token("sandbox"))!;
      expect(await o.invalidate("not-the-current-token")).toBe(false);
      expect(await o.invalidate(t.jwt)).toBe(true);
      expect(await o.invalidate((await o.token("sandbox"))!.jwt)).toBe(false); // within 20 min
    });
  });
});

describe("races", () => {
  it("an update racing the expiry alarm never gets a 200 for a device that is then deleted", async () => {
    for (let i = 0; i < 5; i++) {
      const dev = await register();
      const stub = env.DEVICE.getByName(dev.deviceId);
      await runInDurableObject(stub, async (_o, state) => {
        state.storage.sql.exec("UPDATE device SET updated_ms = ?", Date.now() - DEVICE_IDLE_MS - 1000);
        await state.storage.setAlarm(Date.now() + 60 * 60_000); // run by hand below
      });
      const body = JSON.stringify({ challenge: await challenge(), apns_token: "d".repeat(64) });
      const assertion = await fakeAssertion(dev.key, utf8(body), 1);
      const [res] = await Promise.all([
        call(`/v1/devices/${dev.deviceId}`, { body, headers: { "x-herdr-assertion": assertion } }),
        runDurableObjectAlarm(stub),
      ]);
      const live = await stub.live();
      // Either the update won (and the device lives on, its expiry pushed back) or it lost (404).
      if (res.status === 200) expect(live).toBe(true);
      else expect(res.status).toBe(404);
    }
  });

  it("the expiry alarm tombstones the device before releasing its pointers", async () => {
    const dev = await register();
    const stub = env.DEVICE.getByName(dev.deviceId);
    await runInDurableObject(stub, async (_o, state) => {
      state.storage.sql.exec("UPDATE device SET updated_ms = ?", Date.now() - DEVICE_IDLE_MS - 1000);
    });
    // Make the pointer release fail: the alarm stops after the tombstone, which must refuse.
    const original = env.POINTER.getByName;
    const failing = vi.spyOn(env.POINTER, "getByName").mockImplementation(() => {
      throw new Error("simulated failure");
    });
    await expect(runInDurableObject(stub, (o) => o.alarm())).rejects.toThrow(/simulated/);
    failing.mockRestore();
    expect(env.POINTER.getByName).toBe(original);
    expect(await stub.live()).toBe(false);
    expect((await signedUpdate(dev, {})).status).toBe(404);
    expect((await push(dev, alert())).status).toBe(401);
  });

  it("a rotation whose Device call throws releases the new pointer", async () => {
    const dev = await register();
    const stub = env.DEVICE.getByName(dev.deviceId);
    // A corrupt stored key makes verification throw (not a clean rejection).
    await runInDurableObject(stub, (_o, state) => state.storage.sql.exec("UPDATE device SET public_key = ?", new Uint8Array(3).buffer));
    const before = new Set((await listDurableObjectIds(env.POINTER)).map((id) => id.toString()));
    const res = await signedUpdate(dev, { rotate: true });
    expect(res.status).toBe(500);
    for (const id of await listDurableObjectIds(env.POINTER)) {
      if (before.has(id.toString())) continue;
      expect(await runInDurableObject(env.POINTER.get(id), (_o, state) => state.storage.get("target"))).toBeUndefined();
    }
  });
});

describe("storage", () => {
  it("stores only SHA-256 of the send token", async () => {
    const dev = await register();
    const row = await runInDurableObject(env.DEVICE.getByName(dev.deviceId), (_o, state) =>
      state.storage.sql.exec<Record<string, SqlStorageValue>>("SELECT * FROM device").one(),
    );
    const raw = b64urlDecode(dev.sendToken)!;
    expect(new Uint8Array(row.send_token_hash as ArrayBuffer)).toEqual(new Uint8Array(await crypto.subtle.digest("SHA-256", raw)));
    expect(JSON.stringify(Object.values(row).map((v) => (v instanceof ArrayBuffer ? b64encode(new Uint8Array(v)) : v)))).not.toContain(b64encode(raw).slice(0, 40));
    expect(Object.values(row)).not.toContain(dev.sendToken);
  });
});

describe("logging", () => {
  it("never logs tokens, send tokens or payloads", async () => {
    const log = vi.spyOn(console, "log");
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    await push(dev, alert());
    const lines = log.mock.calls.map((c) => c.join(" ")).join("\n");
    expect(lines).toContain("push");
    for (const secret of [dev.sendToken, APNS_TOKEN, "f".repeat(160), sealed().ct.slice(0, 40)]) expect(lines).not.toContain(secret);
  });
});

describe("push: summed Live Activity (each Mac's own counts)", () => {
  const stubOf = (dev: Registered) => env.DEVICE.getByName(dev.deviceId);
  const sql = <T extends Record<string, SqlStorageValue>>(dev: Registered, query: string, ...args: SqlStorageValue[]) =>
    runInDurableObject(stubOf(dev), (_o, state) => state.storage.sql.exec<T>(query, ...args).toArray());
  const own = (needsYou: number, working: number, done: number, extra: object = {}) =>
    activity({ scope: "mac", content_state: { needsYou, working, done, top: null, updatedMs: Date.now() }, ...extra });
  /** Clears every rate limit hit, so the next report or alarm isn't held back by the 10 s windows. */
  const clearHits = (dev: Registered) => sql(dev, "DELETE FROM hits");
  /** Moves the last send back in time (the 30 s gap, the 10 minute refresh). */
  const sentAgo = (dev: Registered, ms: number) => sql(dev, "UPDATE glance_sent SET at_ms = at_ms - ?", ms);
  const alarm = async (dev: Registered) => {
    await clearHits(dev);
    // Runs the scheduled alarm now (a device always has one: its own expiry at the latest). Not
    // re-armed to "now" first: the runtime could fire that itself before runDurableObjectAlarm.
    expect(await runDurableObjectAlarm(stubOf(dev))).toBe(true);
  };
  const lastState = () => (lastApns().body.aps as Record<string, Record<string, unknown>>)["content-state"]!;
  const pick = (c: Record<string, unknown>) => ({ needsYou: c.needsYou, working: c.working, done: c.done });

  async function setup(labels: string[]): Promise<{ dev: Registered; tokens: Record<string, string> }> {
    const dev = await register();
    expect((await signedUpdate(dev, { activity_token: "f".repeat(160) })).status).toBe(200);
    const res = await signedUpdate(dev, { issue_tokens: labels });
    expect(res.status).toBe(200);
    return { dev, tokens: ((await res.json()) as { send_tokens: Record<string, string> }).send_tokens };
  }

  it("sends one activity with the sum over Macs, paced at one send per 10 s", async () => {
    const { dev, tokens } = await setup(["mac-a", "mac-b"]);
    let res = await push(tokens["mac-a"]!, own(1, 2, 0));
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ summed: true, apns: 200 });
    expect(pick(lastState())).toEqual({ needsYou: 1, working: 2, done: 0 });
    expect(lastApns().headers.get("apns-priority")).toBe("10");
    expect(lastState().top).toBeNull();
    expect(lastState().src).toBe("sum");
    expect(Math.abs((lastState().sentMs as number) - Date.now())).toBeLessThan(5_000);
    // Mac B, a second later: accepted, but the send waits for the relay's own 10 s spacing.
    res = await push(tokens["mac-b"]!, own(2, 0, 1));
    expect(await res.json()).toEqual({ summed: true });
    expect(apns).toHaveBeenCalledTimes(1);
    const due = await runInDurableObject(stubOf(dev), (_o, state) => state.storage.getAlarm());
    expect(due).not.toBeNull();
    expect(due! - Date.now()).toBeLessThanOrEqual(11_000);
    await alarm(dev);
    expect(apns).toHaveBeenCalledTimes(2);
    expect(pick(lastState())).toEqual({ needsYou: 3, working: 2, done: 1 });
    expect(lastApns().headers.get("apns-priority")).toBe("10");
    expect(lastApns().url).toBe(`https://api.sandbox.push.apple.com/3/device/${"f".repeat(160)}`);
    expect(lastApns().headers.get("apns-topic")).toBe("com.kfiducia.kelpie.push-type.liveactivity");
    // A Mac's next report replaces its counts; fewer waiting is no news (priority 5), after the 30 s gap.
    await clearHits(dev);
    await sentAgo(dev, 31_000);
    res = await push(tokens["mac-a"]!, own(0, 1, 0));
    expect(await res.json()).toEqual({ summed: true, apns: 200 });
    expect(pick(lastState())).toEqual({ needsYou: 2, working: 1, done: 1 });
    expect(lastApns().headers.get("apns-priority")).toBe("5");
    const rows = await sql<{ label: string }>(dev, "SELECT label FROM glance ORDER BY label");
    expect(rows.map((r) => r.label)).toEqual(["mac-a", "mac-b"]);
  });

  it("holds a change that isn't news for the 30 s gap, then sends it from the alarm", async () => {
    const { dev, tokens } = await setup(["mac-a"]);
    await push(tokens["mac-a"]!, own(0, 3, 0));
    await clearHits(dev);
    expect(await (await push(tokens["mac-a"]!, own(0, 2, 0))).json()).toEqual({ summed: true });
    expect(apns).toHaveBeenCalledTimes(1);
    const due = await runInDurableObject(stubOf(dev), (_o, state) => state.storage.getAlarm());
    expect(due! - Date.now()).toBeGreaterThan(20_000);
    expect(due! - Date.now()).toBeLessThanOrEqual(30_000);
    await sentAgo(dev, 31_000);
    await alarm(dev);
    expect(pick(lastState())).toEqual({ needsYou: 0, working: 2, done: 0 });
  });

  it("says at once that nobody needs you any more, held only by the 10 s spacing", async () => {
    const { dev, tokens } = await setup(["mac-a"]);
    await push(tokens["mac-a"]!, own(1, 2, 0));
    // Within the relay's own spacing: held, but for seconds, not the 30 s gap.
    await sql(dev, "DELETE FROM hits WHERE bucket != 'out:activity'");
    expect(await (await push(tokens["mac-a"]!, own(0, 3, 0))).json()).toEqual({ summed: true });
    const due = await runInDurableObject(stubOf(dev), (_o, state) => state.storage.getAlarm());
    expect(due! - Date.now()).toBeLessThanOrEqual(11_000);
    await alarm(dev);
    expect(pick(lastState())).toEqual({ needsYou: 0, working: 3, done: 0 });
    expect(lastApns().headers.get("apns-priority")).toBe("10");
    // And with the spacing free, at once.
    await clearHits(dev);
    await push(tokens["mac-a"]!, own(2, 1, 0));
    await clearHits(dev);
    expect(await (await push(tokens["mac-a"]!, own(0, 3, 0))).json()).toEqual({ summed: true, apns: 200 });
  });

  it("logs the counts and priority of a summed send", async () => {
    const log = vi.spyOn(console, "log");
    const { tokens } = await setup(["mac-a"]);
    await push(tokens["mac-a"]!, own(1, 2, 3));
    const line = log.mock.calls.map((c) => c.join(" ")).find((l) => l.includes('"activity_sum"'))!;
    expect(JSON.parse(line)).toMatchObject({ needsYou: 1, working: 2, done: 3, priority: 10, src: "sum" });
  });

  it("a Mac that stops reporting for 10 minutes drops out, and the phone gets the reduced total", async () => {
    const { dev, tokens } = await setup(["mac-a", "mac-b"]);
    await push(tokens["mac-a"]!, own(1, 0, 0));
    await clearHits(dev);
    await sentAgo(dev, 31_000);
    await push(tokens["mac-b"]!, own(2, 0, 0));
    expect(pick(lastState())).toEqual({ needsYou: 3, working: 0, done: 0 });
    // The alarm is set for when the first Mac with something counted would drop out (or sooner).
    const due = await runInDurableObject(stubOf(dev), (_o, state) => state.storage.getAlarm());
    expect(due! - Date.now()).toBeLessThanOrEqual(10 * 60_000);
    await sql(dev, "UPDATE glance SET reported_ms = reported_ms - ? WHERE label = 'mac-a'", 10 * 60_000 + 1000);
    await sentAgo(dev, 31_000);
    await alarm(dev);
    expect(pick(lastState())).toEqual({ needsYou: 2, working: 0, done: 0 });
    expect(await sql(dev, "SELECT label FROM glance")).toEqual([{ label: "mac-b" }]);
    // updatedMs is the oldest report in the sum, on the relay's clock.
    expect(Math.abs((lastState().updatedMs as number) - Date.now())).toBeLessThan(5_000);
  });

  it("refreshes an unchanged non-zero sum every 10 minutes at priority 5", async () => {
    const { dev, tokens } = await setup(["mac-a"]);
    await push(tokens["mac-a"]!, own(1, 1, 0));
    const due = await runInDurableObject(stubOf(dev), (_o, state) => state.storage.getAlarm());
    expect(due! - Date.now()).toBeGreaterThan(9 * 60_000);
    // A heartbeat with the same counts sends nothing.
    await clearHits(dev);
    await sentAgo(dev, 60_000);
    expect(await (await push(tokens["mac-a"]!, own(1, 1, 0))).json()).toEqual({ summed: true });
    expect(apns).toHaveBeenCalledTimes(1);
    await sentAgo(dev, 10 * 60_000);
    await alarm(dev);
    expect(apns).toHaveBeenCalledTimes(2);
    expect(pick(lastState())).toEqual({ needsYou: 1, working: 1, done: 0 });
    expect(lastApns().headers.get("apns-priority")).toBe("5");
    const aps = lastApns().body.aps as Record<string, number>;
    expect(aps["stale-date"]).toBe(aps.timestamp! + 15 * 60);
  });

  it("ends the activity once the sum has been zero for 2 minutes; a new activity token starts afresh", async () => {
    const { dev, tokens } = await setup(["mac-a"]);
    await push(tokens["mac-a"]!, own(1, 0, 0));
    await clearHits(dev);
    await sentAgo(dev, 31_000);
    expect(await (await push(tokens["mac-a"]!, own(0, 0, 0))).json()).toEqual({ summed: true, apns: 200 });
    expect((lastApns().body.aps as Record<string, unknown>).event).toBe("update");
    const due = await runInDurableObject(stubOf(dev), (_o, state) => state.storage.getAlarm());
    expect(due! - Date.now()).toBeLessThanOrEqual(2 * 60_000 + 1000);
    await sql(dev, "UPDATE glance_sent SET zero_since = zero_since - ?", 2 * 60_000);
    await alarm(dev);
    const aps = lastApns().body.aps as Record<string, unknown>;
    expect(aps.event).toBe("end");
    expect(aps["dismissal-date"]).toBe((aps.timestamp as number) + 60);
    expect(aps["stale-date"]).toBeUndefined();
    expect(apns).toHaveBeenCalledTimes(3);
    // The ended activity gets nothing more...
    await clearHits(dev);
    expect(await (await push(tokens["mac-a"]!, own(2, 0, 0))).json()).toEqual({ summed: true });
    expect(apns).toHaveBeenCalledTimes(3);
    // ...until the phone starts a new one (a new activity token).
    await signedUpdate(dev, { activity_token: "e".repeat(160) });
    await clearHits(dev);
    expect(await (await push(tokens["mac-a"]!, own(2, 0, 0))).json()).toEqual({ summed: true, apns: 200 });
    expect(lastApns().url).toContain("e".repeat(160));
    expect(pick(lastState())).toEqual({ needsYou: 2, working: 0, done: 0 });
  });

  it("retries a failed send from the alarm; the Mac's report is kept either way", async () => {
    const { dev, tokens } = await setup(["mac-a"]);
    apnsAnswer = () => new Response(JSON.stringify({ reason: "InternalServerError" }), { status: 500 });
    const res = await push(tokens["mac-a"]!, own(1, 0, 0));
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ summed: true, apns: 500 });
    const due = await runInDurableObject(stubOf(dev), (_o, state) => state.storage.getAlarm());
    expect(due! - Date.now()).toBeGreaterThan(20_000);
    apnsAnswer = () => new Response(null, { status: 200 });
    await sql(dev, "UPDATE glance_sent SET retry_ms = ?", Date.now() - 1);
    await alarm(dev);
    expect(apns).toHaveBeenCalledTimes(2);
    expect(pick(lastState())).toEqual({ needsYou: 1, working: 0, done: 0 });
    expect(lastApns().headers.get("apns-priority")).toBe("10");
  });

  it("a dead activity token is 410 to the Mac, now and on later reports", async () => {
    const { tokens } = await setup(["mac-a"]);
    apnsAnswer = () => new Response(JSON.stringify({ reason: "Unregistered" }), { status: 410 });
    const res = await push(tokens["mac-a"]!, own(1, 0, 0));
    expect(res.status).toBe(410);
    expect(await res.json()).toMatchObject({ error: "gone" });
  });

  it("limits each Mac's reports like any activity push (1 per 10 s per token)", async () => {
    const { tokens } = await setup(["mac-a", "mac-b"]);
    expect((await push(tokens["mac-a"]!, own(1, 0, 0))).status).toBe(200);
    const res = await push(tokens["mac-a"]!, own(2, 0, 0));
    expect(res.status).toBe(429);
    expect(Number(res.headers.get("retry-after"))).toBeLessThanOrEqual(10);
    expect((await push(tokens["mac-b"]!, own(1, 0, 0))).status).toBe(200);
  });

  it("without a Live Activity token, a report is 409 no_activity, as before", async () => {
    const dev = await register();
    const res = await push(dev, own(1, 0, 0));
    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ error: "no_activity" });
  });

  it("refuses the original (legacy) token's own counts with 400 and stores nothing; pushes without scope pass through", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    const tokens = ((await (await signedUpdate(dev, { issue_tokens: ["mac-a"] })).json()) as { send_tokens: Record<string, string> }).send_tokens;
    const res = await push(dev, own(1, 0, 0));
    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ error: "bad_request" });
    expect(apns).not.toHaveBeenCalled();
    expect(await sql(dev, "SELECT name FROM sqlite_master WHERE name = 'glance'")).toEqual([]);
    // herdr-app then sends unsummed totals without scope, and so does an older herdr-app: passed on as before.
    await clearHits(dev);
    expect(await (await push(dev, activity())).json()).toEqual({ apns: 200 });
    await clearHits(dev);
    expect(await (await push(tokens["mac-a"]!, activity())).json()).toEqual({ apns: 200 });
    expect(lastState()).toEqual({ ...counts, src: "mac", sentMs: expect.any(Number) });
  });

  it("while a Mac's own counts are summed, refuses the original token's unsummed activity pushes (409 summed_elsewhere); its alerts still go", async () => {
    const { dev, tokens } = await setup(["mac-a"]);
    // Nothing summed yet: the original token's unsummed totals pass through, as before.
    expect(await (await push(dev, activity())).json()).toEqual({ apns: 200 });
    await clearHits(dev);
    expect(await (await push(tokens["mac-a"]!, own(1, 0, 0))).json()).toEqual({ summed: true, apns: 200 });
    await clearHits(dev);
    const before = apns.mock.calls.length;
    const res = await push(dev, activity());
    expect(res.status).toBe(409);
    // Non-terminal for herdr-app: no `apns` field, not `gone`, not 401/410.
    expect(await res.json()).toEqual({ error: "summed_elsewhere", message: expect.any(String) });
    expect(apns.mock.calls.length).toBe(before);
    // An end from it is refused the same way (the relay ends the summed activity itself).
    expect((await push(dev, activity({ event: "end", dismissal_date: Math.floor(Date.now() / 1000) + 60 }))).status).toBe(409);
    // No budget was used by the refused pushes.
    expect(await sql(dev, "SELECT bucket FROM hits WHERE bucket LIKE '%activity%'")).toEqual([]);
    // Ordinary alerts with the original token are unaffected, and so are labelled tokens' unsummed pushes.
    expect((await push(dev, alert())).status).toBe(200);
    expect((await push(tokens["mac-a"]!, activity())).status).toBe(200);
    // Once the per-Mac counts drop out of the sum (10 minutes without a report), the original token's
    // unsummed totals pass through again.
    await sql(dev, "UPDATE glance SET reported_ms = reported_ms - ?", 10 * 60_000 + 1000);
    await clearHits(dev);
    expect(await (await push(dev, activity())).json()).toEqual({ apns: 200 });
  });

  /** Runs whatever alarm is set (the runtime may already have run it: then this runs the next). */
  const settle = async (dev: Registered) => {
    await clearHits(dev);
    await sentAgo(dev, 31_000);
    await runDurableObjectAlarm(stubOf(dev));
  };
  /** Mac A reports 1 waiting, Mac B 2: the phone shows 3. */
  async function twoMacs(): Promise<{ dev: Registered; tokens: Record<string, string> }> {
    const out = await setup(["mac-a", "mac-b"]);
    await push(out.tokens["mac-a"]!, own(1, 0, 0));
    await clearHits(out.dev);
    await sentAgo(out.dev, 31_000);
    await push(out.tokens["mac-b"]!, own(2, 0, 0));
    expect(pick(lastState())).toEqual({ needsYou: 3, working: 0, done: 0 });
    return out;
  }
  const labels = async (dev: Registered) => (await sql<{ label: string }>(dev, "SELECT label FROM glance ORDER BY label")).map((r) => r.label);

  it("a revoked Mac leaves the sum at once, and the phone gets the reduced total", async () => {
    const { dev } = await twoMacs();
    expect((await signedUpdate(dev, { revoke_tokens: ["mac-a"] })).status).toBe(200);
    expect(await labels(dev)).toEqual(["mac-b"]);
    await settle(dev);
    expect(pick(lastState())).toEqual({ needsYou: 2, working: 0, done: 0 });
  });

  it("a re-issued Mac's old counts leave the sum until it reports with its new token", async () => {
    const { dev } = await twoMacs();
    const res = await signedUpdate(dev, { issue_tokens: ["mac-b"] });
    expect(res.status).toBe(200);
    const fresh = ((await res.json()) as { send_tokens: Record<string, string> }).send_tokens["mac-b"]!;
    expect(await labels(dev)).toEqual(["mac-a"]);
    await settle(dev);
    expect(pick(lastState())).toEqual({ needsYou: 1, working: 0, done: 0 });
    await clearHits(dev);
    await push(fresh, own(4, 0, 0));
    expect(pick(lastState())).toEqual({ needsYou: 5, working: 0, done: 0 });
  });

  it("an expired Mac leaves the sum, whether a renewal or the alarm finds it", async () => {
    const { dev } = await twoMacs();
    const ninetyOneDays = 91 * 24 * 60 * 60_000;
    await sql(dev, "UPDATE token SET renewed_ms = renewed_ms - ? WHERE label = 'mac-a'", ninetyOneDays);
    const res = await signedUpdate(dev, { renew_tokens: ["mac-a", "mac-b"] });
    expect(res.status).toBe(200);
    expect(await labels(dev)).toEqual(["mac-b"]);
    await settle(dev);
    expect(pick(lastState())).toEqual({ needsYou: 2, working: 0, done: 0 });
    // The alarm, for one the phone didn't renew.
    await sql(dev, "UPDATE token SET renewed_ms = renewed_ms - ? WHERE label = 'mac-b'", ninetyOneDays);
    await clearHits(dev);
    await runDurableObjectAlarm(stubOf(dev));
    expect(await labels(dev)).toEqual([]);
    await settle(dev);
    expect(pick(lastState())).toEqual({ needsYou: 0, working: 0, done: 0 });
  });

  it("a new activity token clears a pending retry and the zero clock, and never gets an end it wasn't sent anything before", async () => {
    const { dev, tokens } = await setup(["mac-a"]);
    apnsAnswer = () => new Response(JSON.stringify({ reason: "InternalServerError" }), { status: 500 });
    await push(tokens["mac-a"]!, own(0, 0, 0));
    // Nothing sent: a zero sum has nothing to say to an activity that was sent nothing.
    expect(apns).not.toHaveBeenCalled();
    await clearHits(dev);
    expect(await (await push(tokens["mac-a"]!, own(1, 0, 0))).json()).toEqual({ summed: true, apns: 500 });
    await clearHits(dev);
    expect(await (await push(tokens["mac-a"]!, own(1, 0, 0))).json()).toEqual({ summed: true });
    expect((await sql<{ retry_ms: number | null }>(dev, "SELECT retry_ms FROM glance_sent"))[0]!.retry_ms).not.toBeNull();
    // The phone starts a new activity: it gets the sum at once, not after the old token's retry wait.
    apnsAnswer = () => new Response(null, { status: 200 });
    await signedUpdate(dev, { activity_token: "e".repeat(160) });
    await settle(dev);
    expect(lastApns().url).toContain("e".repeat(160));
    expect(pick(lastState())).toEqual({ needsYou: 1, working: 0, done: 0 });
    // Another new activity while everything is zero: nothing is sent, now or once 2 minutes pass.
    await clearHits(dev);
    await sentAgo(dev, 31_000);
    await push(tokens["mac-a"]!, own(0, 0, 0));
    const calls = apns.mock.calls.length;
    await signedUpdate(dev, { activity_token: "d".repeat(160) });
    await sql(dev, "UPDATE glance_sent SET zero_since = ?", Date.now() - 3 * 60_000);
    await settle(dev);
    await clearHits(dev);
    await push(tokens["mac-a"]!, own(0, 0, 0));
    await settle(dev);
    expect(apns.mock.calls.slice(calls).map((c) => String(c[0]))).not.toContainEqual(expect.stringContaining("d".repeat(160)));
  });

  /** Holds the next APNs answer until released. */
  function holdNextAnswer(): { release: (r: Response) => void; started: () => Promise<void> } {
    let release!: (r: Response) => void;
    const held = new Promise<Response>((r) => (release = r));
    const before = apns.mock.calls.length;
    const normal = apnsAnswer;
    let first = true;
    apnsAnswer = () => {
      if (!first) return normal();
      first = false;
      return held as unknown as Response;
    };
    const started = async () => {
      for (let i = 0; i < 400 && apns.mock.calls.length === before; i++) await new Promise((r) => setTimeout(r, 5));
      expect(apns.mock.calls.length).toBeGreaterThan(before);
    };
    return { release, started };
  }

  it("a send that fails after a later one went doesn't undo the later one", async () => {
    const { dev, tokens } = await setup(["mac-a", "mac-b"]);
    const held = holdNextAnswer();
    const first = push(tokens["mac-a"]!, own(0, 1, 0));
    await held.started();
    // Mac B: more need you, so it goes at once (its own send, answered 200) while the first is in flight.
    await clearHits(dev);
    expect(await (await push(tokens["mac-b"]!, own(1, 0, 0))).json()).toEqual({ summed: true, apns: 200 });
    expect(pick(lastState())).toEqual({ needsYou: 1, working: 1, done: 0 });
    held.release(new Response(JSON.stringify({ reason: "InternalServerError" }), { status: 500 }));
    expect(await (await first).json()).toEqual({ summed: true, apns: 500 });
    const [s] = await sql<{ needs_you: number; working: number; at_ms: number | null; retry_ms: number | null }>(dev, "SELECT needs_you, working, at_ms, retry_ms FROM glance_sent");
    expect(s).toMatchObject({ needs_you: 1, working: 1, retry_ms: null });
    expect(s!.at_ms).not.toBeNull();
  });

  it("Macs that report while a send is in flight are all in the next sum", async () => {
    const { dev, tokens } = await setup(["mac-a", "mac-b", "mac-c"]);
    const held = holdNextAnswer();
    const first = push(tokens["mac-a"]!, own(1, 0, 0));
    await held.started();
    for (const [label, n] of [["mac-b", 2], ["mac-c", 0]] as const) {
      expect(await (await push(tokens[label]!, own(0, n, 0))).json()).toEqual({ summed: true });
    }
    held.release(new Response(null, { status: 200 }));
    expect(await (await first).json()).toEqual({ summed: true, apns: 200 });
    expect(apns).toHaveBeenCalledTimes(1);
    expect(await labels(dev)).toEqual(["mac-a", "mac-b", "mac-c"]);
    await settle(dev);
    expect(apns).toHaveBeenCalledTimes(2);
    expect(pick(lastState())).toEqual({ needsYou: 1, working: 2, done: 0 });
  });

  const OWNER = (n: number) => n.toString(16).padStart(32, "0");
  const entry = (n: number, needsYou: number, working = 0, done = 0) => ({ owner: OWNER(n), needsYou, working, done });
  /** Plans and sends the sum again from the alarm, past the gap, and says what the phone was told. */
  const resum = async (dev: Registered) => {
    await sentAgo(dev, GLANCE_REFRESH_MS + 1000);
    await alarm(dev);
    return pick(lastState());
  };

  it("counts a machine two Macs report once: the latest report of an owner wins", async () => {
    const { dev, tokens } = await setup(["mac-a", "mac-b"]);
    await push(tokens["mac-a"]!, own(1, 0, 0, { owner: OWNER(1), others: [entry(9, 2, 1)] }));
    await push(tokens["mac-b"]!, own(0, 1, 0, { owner: OWNER(2), others: [entry(9, 3)] }));
    expect(await resum(dev)).toEqual({ needsYou: 4, working: 1, done: 0 });
  });

  it("falls back to another Mac's row when the latest reporter of an owner withdraws", async () => {
    const { dev, tokens } = await setup(["mac-a", "mac-b"]);
    await push(tokens["mac-a"]!, own(0, 0, 0, { others: [entry(9, 2)] }));
    await push(tokens["mac-b"]!, own(0, 0, 0, { others: [entry(9, 3)] }));
    expect(await resum(dev)).toEqual({ needsYou: 3, working: 0, done: 0 });
    await push(tokens["mac-b"]!, own(0, 0, 0, { others: [] }));
    expect(await resum(dev)).toEqual({ needsYou: 2, working: 0, done: 0 });
  });

  it("lets a machine's own report supersede what others say about it, until it drops out", async () => {
    const { dev, tokens } = await setup(["mac-a", "mac-b"]);
    await push(tokens["mac-a"]!, own(1, 0, 0, { owner: OWNER(1), others: [entry(2, 5)] }));
    await push(tokens["mac-b"]!, own(1, 0, 0, { owner: OWNER(2) }));
    expect(await resum(dev)).toEqual({ needsYou: 2, working: 0, done: 0 });
    await sql(dev, "UPDATE glance SET reported_ms = reported_ms - ? WHERE label = 'mac-b'", GLANCE_EXPIRY_MS);
    expect(await resum(dev)).toEqual({ needsYou: 6, working: 0, done: 0 });
  });

  it("replaces a Mac's entries with each report, and drops them when they expire or its token is revoked", async () => {
    const { dev, tokens } = await setup(["mac-a", "mac-b"]);
    const owners = async () => (await sql<{ owner: string }>(dev, "SELECT owner FROM glance_owner ORDER BY owner")).map((r) => r.owner);
    await push(tokens["mac-a"]!, own(1, 0, 0, { others: [entry(3, 1), entry(4, 1)] }));
    await clearHits(dev);
    await push(tokens["mac-a"]!, own(1, 0, 0, { others: [entry(4, 1)] }));
    expect(await owners()).toEqual([OWNER(4)]);
    await sql(dev, "UPDATE glance_owner SET reported_ms = reported_ms - ?", GLANCE_EXPIRY_MS);
    expect(await resum(dev)).toEqual({ needsYou: 1, working: 0, done: 0 });
    expect(await owners()).toEqual([]);
    await push(tokens["mac-b"]!, own(1, 0, 0, { others: [entry(5, 1)] }));
    expect((await signedUpdate(dev, { revoke_tokens: ["mac-b"] })).status).toBe(200);
    expect(await owners()).toEqual([]);
  });

  it("keeps at most 64 owners per phone, and caps all of one report at 1000 of each count", async () => {
    const { dev, tokens } = await setup(["mac-a", "mac-b"]);
    const many = (from: number) => Array.from({ length: 40 }, (_, i) => entry(from + i, 100));
    await push(tokens["mac-a"]!, own(10, 0, 0, { others: many(100) }));
    expect(pick(lastState()).needsYou).toBe(MAC_COUNT_MAX);
    await push(tokens["mac-b"]!, own(0, 0, 0, { others: many(200) }));
    const [n] = await sql<{ n: number }>(dev, "SELECT COUNT(*) AS n FROM glance_owner");
    expect(n!.n).toBe(64);
  });

  it("rejects bad owner ids and entries, and owner fields without scope mac", async () => {
    const { tokens } = await setup(["mac-a"]);
    for (const body of [
      own(1, 0, 0, { owner: "studio" }),
      own(1, 0, 0, { others: {} }),
      own(1, 0, 0, { others: [{ ...entry(1, 1), name: "studio" }] }),
      own(1, 0, 0, { others: [entry(1, -1)] }),
      own(1, 0, 0, { others: Array.from({ length: 65 }, (_, i) => entry(i, 0)) }),
      own(1, 0, 0, { scope: undefined, owner: OWNER(1) }),
    ]) {
      expect((await push(tokens["mac-a"]!, body)).status, JSON.stringify(body).slice(0, 160)).toBe(400);
    }
  });

  it("gives reports their own device budget, so many Macs aren't held to the phone-wide 3 per 10 s", async () => {
    const labels = ["a", "b", "c", "d", "e"];
    const { tokens } = await setup(labels);
    for (const l of labels) expect((await push(tokens[l]!, own(1, 0, 0))).status).toBe(200);
  });

  it("sends at priority 5 beyond one priority-10 send a minute and 30 an hour", async () => {
    const { dev, tokens } = await setup(["mac-a"]);
    const report = async (needsYou: number) => {
      await sql(dev, "DELETE FROM hits WHERE bucket != 'out:p10'");
      await push(tokens["mac-a"]!, own(needsYou, 0, 0));
      return lastApns().headers.get("apns-priority");
    };
    expect(await report(1)).toBe("10");
    expect(await report(2)).toBe("5");
    expect(pick(lastState()).needsYou).toBe(2);
    await sql(dev, "UPDATE hits SET at = at - 61000 WHERE bucket = 'out:p10'");
    expect(await report(3)).toBe("10");
    for (let i = 0; i < 28; i++) await sql(dev, "INSERT INTO hits (bucket, at) VALUES ('out:p10', ?)", Date.now() - 120_000);
    await sql(dev, "UPDATE hits SET at = at - 61000 WHERE bucket = 'out:p10'");
    expect(await report(4)).toBe("5");
    // A new activity has its own budget.
    expect((await signedUpdate(dev, { activity_token: "e".repeat(160) })).status).toBe(200);
    expect(await report(5)).toBe("10");
  });

  it("caps each Mac's counts at 1000", async () => {
    const { tokens } = await setup(["mac-a"]);
    await push(tokens["mac-a"]!, own(5000, 1001, 2));
    expect(pick(lastState())).toEqual({ needsYou: MAC_COUNT_MAX, working: MAC_COUNT_MAX, done: 2 });
  });

  it("gives each APNs request a timeout", async () => {
    const { tokens } = await setup(["mac-a"]);
    await push(tokens["mac-a"]!, own(1, 0, 0));
    const init = apns.mock.calls.at(-1)![1] as RequestInit;
    expect(init.signal).toBeInstanceOf(AbortSignal);
  });

  it("rejects a bad scope, and scope mac with end", async () => {
    const { tokens } = await setup(["mac-a"]);
    for (const body of [
      own(1, 0, 0, { scope: "all" }),
      own(1, 0, 0, { scope: true }),
      own(0, 0, 0, { event: "end" }),
      own(1, 0, 0, { content_state: { ...counts, top: "a title" } }),
    ]) {
      expect((await push(tokens["mac-a"]!, body)).status, JSON.stringify(body).slice(0, 120)).toBe(400);
    }
    expect(apns).not.toHaveBeenCalled();
  });

  it("logs no tokens for summed sends", async () => {
    const log = vi.spyOn(console, "log");
    const { tokens } = await setup(["mac-a"]);
    await push(tokens["mac-a"]!, own(1, 0, 0));
    const lines = log.mock.calls.map((c) => c.join(" ")).join("\n");
    expect(lines).toContain("activity_sum");
    for (const secret of [tokens["mac-a"]!, "f".repeat(160)]) expect(lines).not.toContain(secret);
  });
});

describe("glanceNext (the relay's pacing of the summed activity)", () => {
  const c = (needsYou: number, working: number, done: number) => ({ needsYou, working, done });
  const at = 1_000_000;
  it("follows herdr-app's rules", () => {
    expect(glanceNext(null, c(0, 1, 0), at, null)).toEqual({ step: "send", priority: 5 });
    expect(glanceNext(null, c(1, 0, 0), at, null)).toEqual({ step: "send", priority: 10 });
    const last = { counts: c(1, 1, 0), atMs: at, ended: false };
    expect(glanceNext(last, c(1, 2, 0), at + 1000, null)).toEqual({ step: "at", at: at + GLANCE_GAP_MS });
    expect(glanceNext(last, c(1, 1, 1), at + GLANCE_GAP_MS, null)).toEqual({ step: "send", priority: 5 });
    expect(glanceNext(last, c(2, 1, 0), at + 1000, null)).toEqual({ step: "send", priority: 10 });
    expect(glanceNext(last, c(1, 1, 0), at + 1000, null)).toEqual({ step: "at", at: at + GLANCE_REFRESH_MS });
    // Nobody needs you any more: as urgent as someone new, whatever else is going on.
    expect(glanceNext(last, c(0, 0, 0), at + 1000, at + 1000)).toEqual({ step: "send", priority: 10 });
    expect(glanceNext(last, c(0, 2, 0), at + 1000, null)).toEqual({ step: "send", priority: 10 });
    // Fewer, but someone still does: waits.
    expect(glanceNext({ ...last, counts: c(2, 1, 0) }, c(1, 1, 0), at + 1000, null)).toEqual({ step: "at", at: at + GLANCE_GAP_MS });
    expect(glanceNext({ ...last, counts: c(2, 1, 0) }, c(1, 1, 0), at + GLANCE_GAP_MS, null)).toEqual({ step: "send", priority: 5 });
    const zero = { counts: c(0, 0, 0), atMs: at, ended: false };
    expect(glanceNext(zero, c(0, 0, 0), at + 1000, at)).toEqual({ step: "at", at: at + GLANCE_END_MS });
    expect(glanceNext(zero, c(0, 0, 0), at + GLANCE_END_MS, at)).toEqual({ step: "end" });
    expect(glanceNext({ ...zero, ended: true }, c(3, 0, 0), at, null)).toEqual({ step: "nothing" });
  });
});

describe("summed Live Activity: updatedMs", () => {
  it("is the oldest report among Macs with something counted, not a quiet Mac's old zero", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    const tokens = ((await (await signedUpdate(dev, { issue_tokens: ["mac-a", "mac-b"] })).json()) as { send_tokens: Record<string, string> }).send_tokens;
    const own = (needsYou: number) => activity({ scope: "mac", content_state: { needsYou, working: 0, done: 0, top: null, updatedMs: Date.now() } });
    const stub = env.DEVICE.getByName(dev.deviceId);
    await push(tokens["mac-b"]!, own(0));
    await runInDurableObject(stub, (_o, state) => {
      state.storage.sql.exec("UPDATE glance SET reported_ms = reported_ms - ? WHERE label = 'mac-b'", 8 * 60_000);
      state.storage.sql.exec("DELETE FROM hits");
    });
    await push(tokens["mac-a"]!, own(1));
    const state = (lastApns().body.aps as Record<string, Record<string, number>>)["content-state"]!;
    expect(state.needsYou).toBe(1);
    expect(Math.abs(state.updatedMs! - Date.now())).toBeLessThan(5_000);
  });
});

describe("kill switch (RELAY_PAUSED)", () => {
  const vars = env as unknown as Record<string, unknown>;
  afterEach(() => {
    delete vars.RELAY_PAUSED;
  });

  it("refuses every push with 503 and Retry-After, sending nothing to APNs", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    vars.RELAY_PAUSED = "1";
    for (const body of [alert(), activity()]) {
      const res = await push(dev, body);
      expect(res.status).toBe(503);
      expect(res.headers.get("retry-after")).toBe("300");
      expect(await res.json()).toMatchObject({ error: "paused" });
    }
    // Before any token check: even a malformed token gets the 503, so a paused relay does no work.
    expect((await push("not-a-token", alert())).status).toBe(503);
    expect(apns).not.toHaveBeenCalled();
    vars.RELAY_PAUSED = "0";
    expect((await push(dev, alert())).status).toBe(200);
  });

  it("keeps challenges, registration, signed updates and revocation working", async () => {
    vars.RELAY_PAUSED = "true";
    const dev = await register();
    expect((await signedUpdate(dev, { apns_token: "b".repeat(64) })).status).toBe(200);
    const issued = await signedUpdate(dev, { issue_tokens: ["mac-a"] });
    expect(issued.status).toBe(200);
    const token = ((await issued.json()) as { send_tokens: Record<string, string> }).send_tokens["mac-a"]!;
    expect((await signedUpdate(dev, { revoke_tokens: ["mac-a"] })).status).toBe(200);
    expect((await signedUpdate(dev, { revoke: true })).status).toBe(200);
    delete vars.RELAY_PAUSED;
    expect((await push(token, alert())).status).toBe(401);
    expect((await push(dev, alert())).status).toBe(401);
  });

  it("refuses a Mac's summed report, and holds the relay's own activity sends (retrying in 5 minutes)", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    const res = await signedUpdate(dev, { issue_tokens: ["mac-a"] });
    const token = ((await res.json()) as { send_tokens: Record<string, string> }).send_tokens["mac-a"]!;
    const own = (needsYou: number) => activity({ scope: "mac", content_state: { needsYou, working: 0, done: 0, top: null, updatedMs: Date.now() } });
    expect((await push(token, own(1))).status).toBe(200);
    expect(apns).toHaveBeenCalledTimes(1);
    const stub = env.DEVICE.getByName(dev.deviceId);
    // A change held back by the 10 s spacing, due from the alarm: then the switch goes on.
    await runInDurableObject(stub, (_o, state) => {
      state.storage.sql.exec("INSERT OR REPLACE INTO glance (label, needs_you, working, done, reported_ms) VALUES ('mac-a', 3, 0, 0, ?)", Date.now());
      state.storage.sql.exec("DELETE FROM hits");
      state.storage.sql.exec("UPDATE glance_sent SET at_ms = at_ms - 60000");
    });
    vars.RELAY_PAUSED = "1";
    expect((await push(token, own(2))).status).toBe(503);
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(apns).toHaveBeenCalledTimes(1);
    const retry = await runInDurableObject(stub, (_o, state) => state.storage.sql.exec<{ retry_ms: number; needs_you: number }>("SELECT retry_ms, needs_you FROM glance_sent").one());
    expect(retry.needs_you).toBe(1); // what was last really sent
    expect(Math.abs(retry.retry_ms - (Date.now() + 300_000))).toBeLessThan(5_000);
    // Switched off again: the held sum goes once its retry is due.
    delete vars.RELAY_PAUSED;
    await runInDurableObject(stub, (_o, state) => state.storage.sql.exec("UPDATE glance_sent SET retry_ms = ?", Date.now() - 1));
    await runInDurableObject(stub, (_o, state) => state.storage.sql.exec("DELETE FROM hits"));
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(apns).toHaveBeenCalledTimes(2);
  });

  it("GET /v1/health says whether it's paused, and touches no storage", async () => {
    let res = await call("/v1/health", { method: "GET" });
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ ok: true, paused: false });
    vars.RELAY_PAUSED = "yes";
    res = await call("/v1/health", { method: "GET" });
    expect(await res.json()).toEqual({ ok: true, paused: true });
    expect((await call("/v1/health")).status).toBe(405);
  });
});

describe("dead APNs tokens (Signal's rule: dead only if APNs's verdict is newer than the token value)", () => {
  const stubOf = (dev: Registered) => env.DEVICE.getByName(dev.deviceId);
  const row = (dev: Registered) =>
    runInDurableObject(stubOf(dev), (_o, state) =>
      state.storage.sql
        .exec<{ apns_token: string; apns_dead: number; apns_token_ms: number | null; activity_token: string | null; activity_dead: number; activity_token_ms: number | null; created_ms: number }>(
          "SELECT apns_token, apns_dead, apns_token_ms, activity_token, activity_dead, activity_token_ms, created_ms FROM device",
        )
        .one(),
    );
  const setTokenMs = (dev: Registered, ms: number) => runInDurableObject(stubOf(dev), (_o, state) => state.storage.sql.exec("UPDATE device SET apns_token_ms = ?", ms));
  const gone410 = (timestamp?: number) => () =>
    new Response(JSON.stringify(timestamp === undefined ? { reason: "Unregistered" } : { reason: "Unregistered", timestamp }), { status: 410 });

  it("marks the token dead when APNs's timestamp is later than the token was stored", async () => {
    const dev = await register();
    apnsAnswer = gone410(Date.now() + 1000);
    const res = await push(dev, alert());
    expect(res.status).toBe(410);
    expect(await res.json()).toMatchObject({ error: "gone", apns: 410 });
    expect((await row(dev)).apns_dead).toBe(1);
    expect((await push(dev, alert())).status).toBe(410);
    expect(apns).toHaveBeenCalledTimes(1);
  });

  it("ignores a 410 older than the token value: 503 apns_stale with Retry-After and no `apns` field", async () => {
    const dev = await register();
    apnsAnswer = gone410(Date.now() - 60_000);
    const res = await push(dev, alert());
    expect(res.status).toBe(503);
    expect(res.headers.get("retry-after")).toBe("60");
    // No `apns` key: herdr-app maps a body's `apns` status as APNs's own (410 would be Dead).
    expect(await res.json()).toEqual({ error: "apns_stale", message: expect.any(String) });
    expect((await row(dev)).apns_dead).toBe(0);
    apnsAnswer = () => new Response(null, { status: 200 });
    expect((await push(dev, alert())).status).toBe(200);
  });

  it("re-sending the same token can't keep a dead one alive: the next 410 for it counts again", async () => {
    const dev = await register();
    const t0 = Date.now() + 1000;
    apnsAnswer = gone410(t0);
    expect((await push(dev, alert())).status).toBe(410);
    // The phone's next signed update hears about it, and re-sends the same value.
    let res = await signedUpdate(dev, {});
    expect(await res.json()).toEqual({ apns_token_dead: true });
    const stored = (await row(dev)).apns_token_ms;
    res = await signedUpdate(dev, { apns_token: APNS_TOKEN });
    expect(await res.json()).toEqual({});
    const after = await row(dev);
    expect(after.apns_dead).toBe(0);
    expect(after.apns_token_ms).toBe(stored); // when the value was first stored, not re-sent
    // APNs says the same again (its verdict is still T0): dead again.
    expect((await push(dev, alert())).status).toBe(410);
    expect((await row(dev)).apns_dead).toBe(1);
    // A new value from iOS after T0 makes that old verdict stale.
    expect((await signedUpdate(dev, { apns_token: "b".repeat(64) })).status).toBe(200);
    expect((await row(dev)).apns_token_ms).toBeGreaterThan(stored!);
    await setTokenMs(dev, t0 + 1);
    expect((await push(dev, alert())).status).toBe(503);
    expect((await row(dev)).apns_dead).toBe(0);
  });

  it("without a timestamp (and for 400 BadDeviceToken) the token is dead, as before", async () => {
    const dev = await register();
    apnsAnswer = gone410();
    expect((await push(dev, alert())).status).toBe(410);
    expect((await row(dev)).apns_dead).toBe(1);
  });

  it("only touches the token APNs refused: one the phone replaced meanwhile stays", async () => {
    const dev = await register();
    expect((await signedUpdate(dev, { apns_token: "b".repeat(64) })).status).toBe(200);
    expect(await stubOf(dev).markDead("alert", APNS_TOKEN, undefined, Date.now())).toBe(false);
    const r = await row(dev);
    expect(r.apns_dead).toBe(0);
    expect(r.apns_token).toBe("b".repeat(64));
  });

  it("a device from before the token times: the columns are added and backfilled with its registration time", async () => {
    const dev = await register();
    const stub = stubOf(dev);
    await runInDurableObject(stub, (_o, state) => {
      state.storage.sql.exec("ALTER TABLE device DROP COLUMN apns_token_ms");
      state.storage.sql.exec("ALTER TABLE device DROP COLUMN activity_token_ms");
      state.storage.sql.exec("UPDATE device SET activity_token = ?, created_ms = ?, updated_ms = ?", "f".repeat(160), Date.now() - 30 * DAY, Date.now());
    });
    // A fresh instance (as after a deploy) migrates on first touch.
    await runInDurableObject(stub, (instance) => {
      (instance as unknown as { columnsMigrated: boolean }).columnsMigrated = false;
    });
    expect((await push(dev, alert())).status).toBe(200);
    const r = await row(dev);
    expect(r.apns_token_ms).toBe(r.created_ms);
    expect(r.activity_token_ms).toBe(r.created_ms);
    // Not the last update: a verdict from 20 days ago (after registration) kills the token.
    apnsAnswer = gone410(Date.now() - 20 * DAY);
    expect((await push(dev, alert())).status).toBe(410);
  });

  it("applies the same rule to the Live Activity token", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    apnsAnswer = gone410(Date.now() - 60_000);
    expect((await push(dev, activity())).status).toBe(503);
    expect((await row(dev)).activity_dead).toBe(0);
    await runInDurableObject(stubOf(dev), (_o, state) => state.storage.sql.exec("DELETE FROM hits"));
    apnsAnswer = gone410(Date.now() + 1000);
    expect((await push(dev, activity())).status).toBe(410);
    expect((await row(dev)).activity_dead).toBe(1);
    expect((await push(dev, activity())).status).toBe(410);
    expect((await signedUpdate(dev, { activity_token: "e".repeat(160) })).status).toBe(200);
    await runInDurableObject(stubOf(dev), (_o, state) => state.storage.sql.exec("DELETE FROM hits"));
    apnsAnswer = () => new Response(null, { status: 200 });
    expect((await push(dev, activity())).status).toBe(200);
  });

  it("the summed activity: an older verdict is a retried failure, a newer one kills the token", async () => {
    const dev = await register();
    await signedUpdate(dev, { activity_token: "f".repeat(160) });
    const res = await signedUpdate(dev, { issue_tokens: ["mac-a"] });
    const token = ((await res.json()) as { send_tokens: Record<string, string> }).send_tokens["mac-a"]!;
    const own = (needsYou: number) => activity({ scope: "mac", content_state: { needsYou, working: 0, done: 0, top: null, updatedMs: Date.now() } });
    apnsAnswer = gone410(Date.now() - 60_000);
    let r = await push(token, own(1));
    // No `apns` key for a stale verdict (as the plain path's 503 apns_stale): a Mac reads a body's
    // `apns` as APNs's own answer, and 410 would make it treat the phone's activity as dead.
    expect(await r.json()).toEqual({ summed: true });
    expect((await row(dev)).activity_dead).toBe(0);
    await runInDurableObject(stubOf(dev), (_o, state) => {
      expect(state.storage.sql.exec<{ retry_ms: number | null }>("SELECT retry_ms FROM glance_sent").one().retry_ms).not.toBeNull();
      state.storage.sql.exec("DELETE FROM hits");
      state.storage.sql.exec("UPDATE glance_sent SET retry_ms = NULL");
    });
    apnsAnswer = gone410(Date.now() + 1000);
    r = await push(token, own(2));
    expect(r.status).toBe(410);
    expect((await row(dev)).activity_dead).toBe(1);
  });
});

describe("storage bounds", () => {
  it("drops a revoked label's rate-limit rows", async () => {
    const dev = await register();
    const res = await signedUpdate(dev, { issue_tokens: ["mac-a", "mac-b"] });
    const tokens = ((await res.json()) as { send_tokens: Record<string, string> }).send_tokens;
    expect((await push(tokens["mac-a"]!, alert())).status).toBe(200);
    expect((await push(tokens["mac-b"]!, alert())).status).toBe(200);
    const buckets = () =>
      runInDurableObject(env.DEVICE.getByName(dev.deviceId), (_o, state) =>
        state.storage.sql.exec<{ bucket: string }>("SELECT DISTINCT bucket FROM hits ORDER BY bucket").toArray().map((r) => r.bucket),
      );
    expect(await buckets()).toEqual(["alert:mac-a", "alert:mac-b", "total:alert"]);
    expect((await signedUpdate(dev, { revoke_tokens: ["mac-a"] })).status).toBe(200);
    expect(await buckets()).toEqual(["alert:mac-b", "total:alert"]);
    // Re-issuing keeps the label's budget (no fresh 30 per minute by re-issuing).
    expect((await signedUpdate(dev, { issue_tokens: ["mac-b"] })).status).toBe(200);
    expect(await buckets()).toEqual(["alert:mac-b", "total:alert"]);
  });
});

describe("operator revoke (POST /v1/admin/revoke)", () => {
  const vars = env as unknown as Record<string, unknown>;
  const ADMIN = "x".repeat(43);
  afterEach(() => {
    delete vars.ADMIN_TOKEN;
  });
  const adminCall = (body: object, token = ADMIN) => call("/v1/admin/revoke", { body, headers: { authorization: `Bearer ${token}` } });

  it("doesn't exist without ADMIN_TOKEN", async () => {
    const dev = await register();
    const res = await adminCall({ send_token: dev.sendToken });
    expect(res.status).toBe(404);
    vars.ADMIN_TOKEN = "short";
    expect((await adminCall({ send_token: dev.sendToken }, "short")).status).toBe(404);
    expect((await push(dev, alert())).status).toBe(200);
  });

  it("answers any method 404 without ADMIN_TOKEN (a 405 would reveal it exists); 405 once it's set", async () => {
    for (const token of [undefined, "short"]) {
      if (token === undefined) delete vars.ADMIN_TOKEN;
      else vars.ADMIN_TOKEN = token;
      for (const method of ["GET", "PUT", "DELETE"]) {
        const res = await call("/v1/admin/revoke", { method });
        expect(res.status).toBe(404);
        expect(res.headers.get("allow")).toBeNull();
      }
    }
    vars.ADMIN_TOKEN = ADMIN;
    expect((await call("/v1/admin/revoke", { method: "GET" })).status).toBe(405);
  });

  it("limits attempts to 10 per hour per IP, on their own budget", async () => {
    vars.ADMIN_TOKEN = ADMIN;
    const ip = freshIp();
    const wrong = () => call("/v1/admin/revoke", { ip, body: { device_id: "A".repeat(22) }, headers: { authorization: "Bearer nope" } });
    for (let i = 0; i < 10; i++) expect((await wrong()).status).toBe(401);
    const res = await wrong();
    expect(res.status).toBe(429);
    expect(Number(res.headers.get("retry-after"))).toBeGreaterThan(3500);
    // Signed updates from that address are untouched.
    expect((await call(`/v1/devices/${"A".repeat(22)}`, { ip, body: "{}" })).status).toBe(400);
  });

  it("refuses a wrong token", async () => {
    vars.ADMIN_TOKEN = ADMIN;
    const dev = await register();
    expect((await adminCall({ send_token: dev.sendToken }, "y".repeat(43))).status).toBe(401);
    expect((await call("/v1/admin/revoke", { body: { send_token: dev.sendToken } })).status).toBe(401);
    expect((await push(dev, alert())).status).toBe(200);
  });

  it("revokes a whole device by any of its send tokens: every token stops, the key can register again", async () => {
    vars.ADMIN_TOKEN = ADMIN;
    const dev = await register();
    const issued = await signedUpdate(dev, { issue_tokens: ["mac-a"] });
    const macToken = ((await issued.json()) as { send_tokens: Record<string, string> }).send_tokens["mac-a"]!;
    const res = await adminCall({ send_token: macToken });
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ revoked: true });
    expect((await push(dev, alert())).status).toBe(401);
    expect((await push(macToken, alert())).status).toBe(401);
    expect((await signedUpdate(dev, {})).status).toBe(404);
    expect(await env.DEVICE.getByName(dev.deviceId).live()).toBe(false);
    // Again: nothing left to revoke.
    expect((await adminCall({ send_token: macToken })).status).toBe(404);
    // The same App Attest key can register afresh (its key: pointer was released).
    const ch = await challenge();
    const a = await fakeAttestation({ challenge: ch, key: dev.keyPair });
    const again = await call("/v1/devices", { body: { key_id: a.keyId, attestation: a.attestation, challenge: ch, apns_token: APNS_TOKEN, environment: "sandbox", name: "x" } });
    expect(again.status).toBe(201);
  });

  it("revokes by device id, and validates the body", async () => {
    vars.ADMIN_TOKEN = ADMIN;
    const dev = await register();
    expect((await adminCall({})).status).toBe(400);
    expect((await adminCall({ send_token: dev.sendToken, device_id: dev.deviceId })).status).toBe(400);
    expect((await adminCall({ device_id: "nope" })).status).toBe(400);
    expect((await adminCall({ device_id: "A".repeat(22) })).status).toBe(404);
    expect((await adminCall({ device_id: dev.deviceId })).status).toBe(200);
    expect((await push(dev, alert())).status).toBe(401);
  });
});
