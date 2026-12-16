import { describe, expect, it } from "vitest";
import { APPLE_APP_ATTEST_ROOT_PEM, AttestError, appleRoot, verifyAssertion, verifyAttestation } from "../src/appattest";
import { b64decode, hexEncode, sha256, utf8 } from "../src/encoding";
import { parseCertificate, pemToDer } from "../src/x509";
import { APPLE_SAMPLE, TEST_ROOT_CERT_PEM } from "./fixtures";
import { cbor, fakeAssertion, fakeAttestation, type AttestOptions, type Cbor } from "./helpers";
import { decode } from "../src/cbor";

function indexOf(hay: Uint8Array, needle: Uint8Array): number {
  for (let i = 0; i + needle.length <= hay.length; i++) if (needle.every((b, j) => hay[i + j] === b)) return i;
  return -1;
}

const testRoot = () =>parseCertificate(pemToDer(TEST_ROOT_CERT_PEM));
const APP_ID = "98HL9432XR.com.kfiducia.kelpie";

describe("pinned Apple App Attest root", () => {
  it("has the expected SHA-256 fingerprint", async () => {
    const fp = hexEncode(await sha256(pemToDer(APPLE_APP_ATTEST_ROOT_PEM))).toUpperCase();
    expect(fp).toBe("1CB9823BA28BA6AD2D33A006941DE2AE4F513EF1D4E831B9F7E0FA7B6242C932");
    expect(appleRoot().isCA).toBe(true);
    expect(appleRoot().curve).toBe("P-384");
  });
});

describe("Apple's published sample attestation (real chain, real root)", () => {
  const base = () => ({
    attestation: b64decode(APPLE_SAMPLE.attestation)!,
    keyId: b64decode(APPLE_SAMPLE.keyId)!,
    // Apple's sample app passed the challenge bytes themselves as clientDataHash.
    clientDataHash: utf8(APPLE_SAMPLE.challenge),
    appId: APPLE_SAMPLE.appId,
    environment: "production" as "sandbox" | "production",
    now: APPLE_SAMPLE.validAt,
    roots: [appleRoot()],
  });

  it("verifies", async () => {
    const out = await verifyAttestation(base());
    expect(out.publicKey.length).toBe(65);
    expect(await sha256(out.publicKey)).toEqual(b64decode(APPLE_SAMPLE.keyId));
    expect(out.receipt.length).toBeGreaterThan(0);
    // Newer iOS extensions in the sample's authenticator data.
    expect(out.validationCategory).toBe(1);
    expect(typeof out.bundleVersion).toBe("string");
  });

  const rejects = async (patch: Partial<ReturnType<typeof base>>, message: RegExp) => {
    await expect(verifyAttestation({ ...base(), ...patch })).rejects.toThrow(message);
    await expect(verifyAttestation({ ...base(), ...patch })).rejects.toBeInstanceOf(AttestError);
  };

  it("rejects a different challenge (nonce)", () => rejects({ clientDataHash: utf8("another challenge") }, /nonce mismatch/));
  it("rejects a different app (rpIdHash)", () => rejects({ appId: APP_ID }, /rpIdHash/));
  it("rejects the wrong environment (aaguid)", () => rejects({ environment: "sandbox" }, /aaguid/));
  it("rejects a different key id", () => rejects({ keyId: new Uint8Array(32) }, /key id mismatch/));
  it("rejects outside the certificate validity", () => rejects({ now: Date.UTC(2026, 11, 12) }, /expired/));
  it("rejects when only an unrelated root is trusted", () => rejects({ roots: [testRoot()] }, /not issued by the App Attest root/));

  it("rejects a tampered certificate", async () => {
    // Flip one bit in the intermediate's public key: the root's signature over it must fail.
    const obj = decode(b64decode(APPLE_SAMPLE.attestation)!) as Map<string, Cbor>;
    const stmt = obj.get("attStmt") as Map<string, Cbor>;
    const [leaf, inter] = stmt.get("x5c") as Uint8Array[];
    const intermediate = parseCertificate(inter!);
    const tampered = inter!.slice();
    const at = indexOf(tampered, intermediate.publicKey) + 40;
    tampered[at]! ^= 0x01;
    stmt.set("x5c", [leaf!, tampered]);
    await expect(verifyAttestation({ ...base(), attestation: cbor(obj) })).rejects.toThrow(/not issued by the App Attest root/);
  });

  it("rejects truncated or garbage input", async () => {
    const bytes = b64decode(APPLE_SAMPLE.attestation)!;
    await expect(verifyAttestation({ ...base(), attestation: bytes.subarray(0, 500) })).rejects.toBeInstanceOf(AttestError);
    await expect(verifyAttestation({ ...base(), attestation: utf8("hello") })).rejects.toBeInstanceOf(AttestError);
  });
});

describe("attestations from the test root (every rejection path)", () => {
  const run = async (o: Partial<AttestOptions>, env: "sandbox" | "production" = "sandbox") => {
    const a = await fakeAttestation({ challenge: "c", ...o });
    return verifyAttestation({
      attestation: b64decode(a.attestation)!,
      keyId: b64decode(a.keyId)!,
      clientDataHash: await sha256(utf8("c")),
      appId: APP_ID,
      environment: env,
      now: Date.now(),
      roots: [appleRoot(), testRoot()],
    });
  };

  it("accepts a well-formed sandbox attestation", async () => {
    expect((await run({})).publicKey.length).toBe(65);
  });
  it("accepts a well-formed production attestation", async () => {
    expect((await run({ environment: "production" }, "production")).publicKey.length).toBe(65);
  });
  it("is not trusted without the test root", async () => {
    const a = await fakeAttestation({ challenge: "c" });
    await expect(
      verifyAttestation({ attestation: b64decode(a.attestation)!, keyId: b64decode(a.keyId)!, clientDataHash: await sha256(utf8("c")), appId: APP_ID, environment: "sandbox", now: Date.now(), roots: [appleRoot()] }),
    ).rejects.toThrow(/root/);
  });
  it("rejects counter != 0", () => expect(run({ counter: 1 })).rejects.toThrow(/counter must be 0/));
  it("rejects a production aaguid for sandbox", () => expect(run({ tweak: "aaguid" })).rejects.toThrow(/aaguid/));
  it("rejects a sandbox aaguid for production", () => expect(run({}, "production")).rejects.toThrow(/aaguid/));
  it("rejects a wrong app id", () => expect(run({ appId: "98HL9432XR.com.example.other" })).rejects.toThrow(/rpIdHash/));
  it("rejects a key id that isn't SHA256(public key)", () => expect(run({ tweak: "keyId" })).rejects.toThrow(/key id mismatch/));
  it("rejects a credential id that isn't the key id", () => expect(run({ tweak: "credId" })).rejects.toThrow(/credential id/));
  it("rejects a wrong nonce", () => expect(run({ tweak: "nonce" })).rejects.toThrow(/nonce mismatch/));
  it("rejects an intermediate that isn't a CA", () => expect(run({ tweak: "intermediateNotCA" })).rejects.toThrow(/not issued by the intermediate/));
  it("rejects a chain signed by another key", () => expect(run({ tweak: "wrongRoot" })).rejects.toThrow(/root/));
  it("rejects an expired credential certificate", () => expect(run({ tweak: "expired" })).rejects.toThrow(/expired/));
  it("rejects a COSE key that isn't the certificate's key", () => expect(run({ tweak: "coseKey" })).rejects.toThrow(/COSE/));
  it("rejects missing attested credential data", () => expect(run({ tweak: "noAttestedFlag" })).rejects.toThrow(/attested credential/));
});

describe("assertions", () => {
  const setup = async () => {
    const a = await fakeAttestation({ challenge: "c" });
    const attested = await verifyAttestation({
      attestation: b64decode(a.attestation)!,
      keyId: b64decode(a.keyId)!,
      clientDataHash: await sha256(utf8("c")),
      appId: APP_ID,
      environment: "sandbox",
      now: Date.now(),
      roots: [testRoot()],
    });
    return { key: a.keyPair.privateKey, publicKey: attested.publicKey };
  };
  const body = utf8('{"challenge":"x"}');

  it("verifies and returns the counter", async () => {
    const { key, publicKey } = await setup();
    const assertion = b64decode(await fakeAssertion(key, body, 3))!;
    expect(await verifyAssertion({ assertion, clientData: body, publicKey, appId: APP_ID, storedCounter: 2 })).toBe(3);
  });
  it("rejects a counter that didn't increase (replay)", async () => {
    const { key, publicKey } = await setup();
    const assertion = b64decode(await fakeAssertion(key, body, 3))!;
    await expect(verifyAssertion({ assertion, clientData: body, publicKey, appId: APP_ID, storedCounter: 3 })).rejects.toThrow(/counter/);
  });
  it("rejects a different body", async () => {
    const { key, publicKey } = await setup();
    const assertion = b64decode(await fakeAssertion(key, body, 1))!;
    await expect(verifyAssertion({ assertion, clientData: utf8('{"challenge":"y"}'), publicKey, appId: APP_ID, storedCounter: 0 })).rejects.toThrow(/signature/);
  });
  it("rejects another key's signature", async () => {
    const one = await setup();
    const two = await setup();
    const assertion = b64decode(await fakeAssertion(two.key, body, 1))!;
    await expect(verifyAssertion({ assertion, clientData: body, publicKey: one.publicKey, appId: APP_ID, storedCounter: 0 })).rejects.toThrow(/signature/);
  });
  it("rejects a wrong rpIdHash", async () => {
    const { key, publicKey } = await setup();
    const assertion = b64decode(await fakeAssertion(key, body, 1, "98HL9432XR.com.example.other"))!;
    await expect(verifyAssertion({ assertion, clientData: body, publicKey, appId: APP_ID, storedCounter: 0 })).rejects.toThrow(/rpIdHash/);
  });
});
