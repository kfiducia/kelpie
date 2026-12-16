import { listDurableObjectIds, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { env, exports } from "cloudflare:workers";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ChallengeConfigError, checkChallenge, issueChallenge } from "../src/challenge";
import { b64decode, b64encode, b64urlDecode, utf8 } from "../src/encoding";
import { TEST_APNS_P8 } from "./fixtures";
import { ipKey } from "../src/index";
import { DEVICE_DEAD_MS, DEVICE_IDLE_MS, type ApnsToken } from "../src/objects";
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

  it("is limited to 30 per hour per IP", async () => {
    const ip = freshIp();
    for (let i = 0; i < 30; i++) expect((await call("/v1/devices", { ip, body: "{}" })).status).toBe(400);
    expect((await call("/v1/devices", { ip, body: "{}" })).status).toBe(429);
  });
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
    expect(sent.body).toEqual({ aps: { timestamp: aps.timestamp, event: "update", "content-state": counts, "stale-date": 1_797_000_900 } });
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
