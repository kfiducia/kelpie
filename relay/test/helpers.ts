// Test helpers: a tiny CBOR/DER encoder and a fake "App Attest" that issues certificate chains
// from the throwaway test root, so every rejection path can be exercised with real signatures.

import { b64decode, b64encode, concat, sha256, utf8 } from "../src/encoding";
import { parseCertificate, pemToDer } from "../src/x509";
import { TEST_ROOT_CERT_PEM, TEST_ROOT_KEY_PEM } from "./fixtures";

// ---- CBOR ----

export type Cbor = number | string | Uint8Array | Cbor[] | Map<string | number, Cbor> | boolean | null;

function head(major: number, n: number): Uint8Array {
  if (n < 24) return new Uint8Array([(major << 5) | n]);
  if (n < 0x100) return new Uint8Array([(major << 5) | 24, n]);
  if (n < 0x10000) return new Uint8Array([(major << 5) | 25, n >> 8, n & 0xff]);
  return new Uint8Array([(major << 5) | 26, (n >>> 24) & 0xff, (n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff]);
}

export function cbor(v: Cbor): Uint8Array {
  if (v === false) return new Uint8Array([0xf4]);
  if (v === true) return new Uint8Array([0xf5]);
  if (v === null) return new Uint8Array([0xf6]);
  if (typeof v === "number") return v >= 0 ? head(0, v) : head(1, -1 - v);
  if (typeof v === "string") {
    const b = utf8(v);
    return concat(head(3, b.length), b);
  }
  if (v instanceof Uint8Array) return concat(head(2, v.length), v);
  if (Array.isArray(v)) return concat(head(4, v.length), ...v.map(cbor));
  const parts: Uint8Array[] = [head(5, v.size)];
  for (const [k, val] of v) parts.push(cbor(k), cbor(val));
  return concat(...parts);
}

// ---- DER ----

function tlv(tag: number, content: Uint8Array): Uint8Array {
  const n = content.length;
  const len =
    n < 0x80 ? new Uint8Array([n]) : n < 0x100 ? new Uint8Array([0x81, n]) : new Uint8Array([0x82, n >> 8, n & 0xff]);
  return concat(new Uint8Array([tag]), len, content);
}
export const seq = (...parts: Uint8Array[]) => tlv(0x30, concat(...parts));
const set = (...parts: Uint8Array[]) => tlv(0x31, concat(...parts));
const octets = (b: Uint8Array) => tlv(0x04, b);
const bits = (b: Uint8Array) => tlv(0x03, concat(new Uint8Array([0]), b));
const utf8String = (s: string) => tlv(0x0c, utf8(s));
const bool = (b: boolean) => tlv(0x01, new Uint8Array([b ? 0xff : 0]));
const explicit = (n: number, inner: Uint8Array) => tlv(0xa0 + n, inner);

function integer(b: Uint8Array): Uint8Array {
  let v = b;
  while (v.length > 1 && v[0] === 0 && (v[1]! & 0x80) === 0) v = v.subarray(1);
  if (v[0]! & 0x80) v = concat(new Uint8Array([0]), v);
  return tlv(0x02, v);
}

function oid(dotted: string): Uint8Array {
  const parts = dotted.split(".").map(Number);
  const out: number[] = [parts[0]! * 40 + parts[1]!];
  for (const p of parts.slice(2)) {
    const bytes = [p & 0x7f];
    let rest = Math.floor(p / 128);
    while (rest > 0) {
      bytes.unshift((rest & 0x7f) | 0x80);
      rest = Math.floor(rest / 128);
    }
    out.push(...bytes);
  }
  return tlv(0x06, new Uint8Array(out));
}

function generalizedTime(ms: number): Uint8Array {
  const iso = new Date(ms).toISOString(); // 2026-12-12T13:54:34.000Z
  return tlv(0x18, utf8(iso.slice(0, 19).replace(/[-:T]/g, "") + "Z"));
}

const name = (cn: string) => seq(set(seq(oid("2.5.4.3"), utf8String(cn))));

function rawToDerSig(raw: Uint8Array): Uint8Array {
  const half = raw.length / 2;
  return seq(integer(raw.subarray(0, half)), integer(raw.subarray(half)));
}

type Curve = "P-256" | "P-384";
const CURVE_OID: Record<Curve, string> = { "P-256": "1.2.840.10045.3.1.7", "P-384": "1.3.132.0.34" };

export interface CertSpec {
  subject: Uint8Array;
  issuer: Uint8Array;
  issuerKey: CryptoKey;
  publicKey: Uint8Array;
  curve: Curve;
  isCA: boolean;
  notBefore: number;
  notAfter: number;
  hash?: "SHA-256" | "SHA-384";
  extensions?: Uint8Array[];
}

export async function makeCert(spec: CertSpec): Promise<Uint8Array> {
  const hash = spec.hash ?? "SHA-384";
  const sigAlg = seq(oid(hash === "SHA-256" ? "1.2.840.10045.4.3.2" : "1.2.840.10045.4.3.3"));
  const exts = [
    seq(oid("2.5.29.19"), bool(true), octets(spec.isCA ? seq(bool(true)) : seq())),
    ...(spec.extensions ?? []),
  ];
  const tbs = seq(
    explicit(0, integer(new Uint8Array([2]))),
    integer(crypto.getRandomValues(new Uint8Array(8))),
    sigAlg,
    spec.issuer,
    seq(generalizedTime(spec.notBefore), generalizedTime(spec.notAfter)),
    spec.subject,
    seq(seq(oid("1.2.840.10045.2.1"), oid(CURVE_OID[spec.curve])), bits(spec.publicKey)),
    explicit(3, seq(...exts)),
  );
  const raw = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash }, spec.issuerKey, tbs));
  return seq(tbs, sigAlg, bits(rawToDerSig(raw)));
}

export async function ecKeyPair(curve: Curve): Promise<{ pair: CryptoKeyPair; raw: Uint8Array }> {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: curve }, true, ["sign", "verify"])) as CryptoKeyPair;
  const raw = new Uint8Array((await crypto.subtle.exportKey("raw", pair.publicKey)) as ArrayBuffer);
  return { pair, raw };
}

async function testRootKey(): Promise<CryptoKey> {
  const body = TEST_ROOT_KEY_PEM.replace(/-----[A-Z ]+-----/g, "").replace(/\s+/g, "");
  return crypto.subtle.importKey("pkcs8", b64decode(body)!, { name: "ECDSA", namedCurve: "P-384" }, false, ["sign"]);
}

// ---- Fake App Attest ----

export interface AttestOptions {
  challenge: string;
  appId?: string;
  environment?: "sandbox" | "production";
  counter?: number;
  /** Attest this existing key instead of a new one. */
  key?: CryptoKeyPair;
  /** Corrupt one field to test a rejection. */
  tweak?: "keyId" | "credId" | "nonce" | "aaguid" | "intermediateNotCA" | "wrongRoot" | "expired" | "coseKey" | "noAttestedFlag";
}

export interface Attested {
  attestation: string;
  keyId: string;
  keyPair: CryptoKeyPair;
}

const APP_ID = "98HL9432XR.com.kfiducia.kelpie";

export async function fakeAttestation(o: AttestOptions): Promise<Attested> {
  const now = Date.now();
  const rootCert = parseCertificate(pemToDer(TEST_ROOT_CERT_PEM));
  let rootKey = await testRootKey();
  if (o.tweak === "wrongRoot") rootKey = (await ecKeyPair("P-384")).pair.privateKey;

  const inter = await ecKeyPair("P-384");
  const interName = name("Test App Attestation CA 1");
  const intermediate = await makeCert({
    subject: interName,
    issuer: rootCert.subject,
    issuerKey: rootKey,
    publicKey: inter.raw,
    curve: "P-384",
    isCA: o.tweak !== "intermediateNotCA",
    notBefore: now - 86_400_000,
    notAfter: now + 86_400_000,
  });

  const leafKey = o.key
    ? { pair: o.key, raw: new Uint8Array((await crypto.subtle.exportKey("raw", o.key.publicKey)) as ArrayBuffer) }
    : await ecKeyPair("P-256");
  let keyId = await sha256(leafKey.raw);
  const credId = o.tweak === "credId" ? await sha256(utf8("other")) : keyId;
  const aaguid =
    (o.environment ?? "sandbox") === "sandbox"
      ? utf8(o.tweak === "aaguid" ? "appattest\0\0\0\0\0\0\0" : "appattestdevelop")
      : concat(utf8("appattest"), new Uint8Array(7));
  const counter = o.counter ?? 0;
  const cose = cbor(
    new Map<string | number, Cbor>([
      [1, 2],
      [3, -7],
      [-1, 1],
      [-2, leafKey.raw.subarray(1, 33)],
      [-3, o.tweak === "coseKey" ? new Uint8Array(32) : leafKey.raw.subarray(33)],
    ]),
  );
  const authData = concat(
    await sha256(utf8(o.appId ?? APP_ID)),
    new Uint8Array([o.tweak === "noAttestedFlag" ? 0x00 : 0x40]),
    new Uint8Array([(counter >>> 24) & 0xff, (counter >> 16) & 0xff, (counter >> 8) & 0xff, counter & 0xff]),
    aaguid,
    new Uint8Array([0, credId.length]),
    credId,
    cose,
  );
  const clientDataHash = await sha256(utf8(o.challenge));
  let nonce = await sha256(concat(authData, clientDataHash));
  if (o.tweak === "nonce") nonce = await sha256(nonce);
  const leaf = await makeCert({
    subject: name("leaf"),
    issuer: interName,
    issuerKey: inter.pair.privateKey,
    publicKey: leafKey.raw,
    curve: "P-256",
    isCA: false,
    notBefore: o.tweak === "expired" ? now - 3 * 86_400_000 : now - 60_000,
    notAfter: o.tweak === "expired" ? now - 86_400_000 : now + 86_400_000,
    hash: "SHA-256",
    extensions: [seq(oid("1.2.840.113635.100.8.2"), octets(seq(explicit(1, octets(nonce)))))],
  });
  const attestation = cbor(
    new Map<string | number, Cbor>([
      ["fmt", "apple-appattest"],
      [
        "attStmt",
        new Map<string | number, Cbor>([
          ["x5c", [leaf, intermediate]],
          ["receipt", utf8("test receipt")],
        ]),
      ],
      ["authData", authData],
    ]),
  );
  if (o.tweak === "keyId") keyId = await sha256(utf8("not the key"));
  return { attestation: b64encode(attestation), keyId: b64encode(keyId), keyPair: leafKey.pair };
}

/** An App Attest-style assertion over `clientData` (the raw request body). */
export async function fakeAssertion(
  key: CryptoKey,
  clientData: Uint8Array,
  counter: number,
  appId = APP_ID,
): Promise<string> {
  const authData = concat(
    await sha256(utf8(appId)),
    new Uint8Array([0x00]),
    new Uint8Array([(counter >>> 24) & 0xff, (counter >> 16) & 0xff, (counter >> 8) & 0xff, counter & 0xff]),
  );
  const nonce = await sha256(concat(authData, await sha256(clientData)));
  const raw = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, nonce));
  return b64encode(
    cbor(
      new Map<string | number, Cbor>([
        ["signature", rawToDerSig(raw)],
        ["authenticatorData", authData],
      ]),
    ),
  );
}
