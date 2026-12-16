// Apple App Attest verification, following Apple's "Validating apps that connect to your server"
// https://developer.apple.com/documentation/devicecheck/validating-apps-that-connect-to-your-server
// and checked against Apple's worked example, the "Attestation Object Validation Guide"
// https://developer.apple.com/documentation/devicecheck/attestation-object-validation-guide
// (its sample attestation is a test vector in test/appattest.test.ts).

import { CborError, decode, decodeFirst, isMap, type CborValue } from "./cbor";
import { DerError, TAG, children, readOne } from "./der";
import { concat, equalBytes, sha256, utf8 } from "./encoding";
import { CertError, derSignatureToRaw, importEcKey, issuedBy, parseCertificate, pemToDer, validAt, type Certificate } from "./x509";

/**
 * Apple App Attestation Root CA, pinned. Downloaded 2026-12-12 from
 * https://www.apple.com/certificateauthority/Apple_App_Attestation_Root_CA.pem
 * (linked from https://www.apple.com/certificateauthority/private/ and from the validation
 * article above). Apple publishes no fingerprint for it; it was corroborated by checking that it
 * is the root of the certificate chain in Apple's own published sample attestation (the
 * validation guide above), which `openssl verify` and test/appattest.test.ts both confirm.
 * SHA-256 fingerprint (of the DER), asserted by a test:
 * 1C:B9:82:3B:A2:8B:A6:AD:2D:33:A0:06:94:1D:E2:AE:4F:51:3E:F1:D4:E8:31:B9:F7:E0:FA:7B:62:42:C9:32
 * Valid 2020-03-18 to 2045-03-15.
 */
export const APPLE_APP_ATTEST_ROOT_PEM = `-----BEGIN CERTIFICATE-----
MIICITCCAaegAwIBAgIQC/O+DvHN0uD7jG5yH2IXmDAKBggqhkjOPQQDAzBSMSYw
JAYDVQQDDB1BcHBsZSBBcHAgQXR0ZXN0YXRpb24gUm9vdCBDQTETMBEGA1UECgwK
QXBwbGUgSW5jLjETMBEGA1UECAwKQ2FsaWZvcm5pYTAeFw0yMDAzMTgxODMyNTNa
Fw00NTAzMTUwMDAwMDBaMFIxJjAkBgNVBAMMHUFwcGxlIEFwcCBBdHRlc3RhdGlv
biBSb290IENBMRMwEQYDVQQKDApBcHBsZSBJbmMuMRMwEQYDVQQIDApDYWxpZm9y
bmlhMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAERTHhmLW07ATaFQIEVwTtT4dyctdh
NbJhFs/Ii2FdCgAHGbpphY3+d8qjuDngIN3WVhQUBHAoMeQ/cLiP1sOUtgjqK9au
Yen1mMEvRq9Sk3Jm5X8U62H+xTD3FE9TgS41o0IwQDAPBgNVHRMBAf8EBTADAQH/
MB0GA1UdDgQWBBSskRBTM72+aEH/pwyp5frq5eWKoTAOBgNVHQ8BAf8EBAMCAQYw
CgYIKoZIzj0EAwMDaAAwZQIwQgFGnByvsiVbpTKwSga0kP0e8EeDS4+sQmTvb7vn
53O5+FRXgeLhpJ06ysC5PrOyAjEAp5U4xDgEgllF7En3VcE3iexZZtKeYnpqtijV
oyFraWVIyd/dganmrduC1bmTBGwD
-----END CERTIFICATE-----`;

/** OID of the credCert extension that carries the nonce. */
const NONCE_OID = "1.2.840.113635.100.8.2";

const AAGUID = {
  sandbox: utf8("appattestdevelop"),
  production: concat(utf8("appattest"), new Uint8Array(7)),
} as const;

export type Environment = keyof typeof AAGUID;

/** Why a check failed; safe to return to the client (no secrets in it). */
export class AttestError extends Error {
  /**
   * "signature": the assertion signature didn't verify (the only failure that is a 401 on
   * updates: the phone then rotates or re-registers). Everything else is a 400.
   */
  constructor(
    message: string,
    readonly kind: "signature" | "counter" | "invalid" = "invalid",
  ) {
    super(message);
  }
}

export interface AttestationInput {
  attestation: Uint8Array;
  keyId: Uint8Array;
  /**
   * The clientDataHash the app passed to attestKey. For this relay that's SHA256(UTF-8 of the
   * challenge string) (see the contract); Apple's sample passes the raw challenge bytes.
   */
  clientDataHash: Uint8Array;
  appId: string;
  environment: Environment;
  now: number;
  roots: Certificate[];
}

export interface Attested {
  /** The attested key, uncompressed P-256 point (65 bytes). */
  publicKey: Uint8Array;
  receipt: Uint8Array;
  /** Present on newer iOS releases; parsed but not enforced (see README). */
  validationCategory?: number;
  bundleVersion?: string;
}

function field(map: CborValue, key: string): CborValue | undefined {
  return isMap(map) ? map.get(key) : undefined;
}

function bytesField(map: CborValue, key: string): Uint8Array {
  const v = field(map, key);
  if (!(v instanceof Uint8Array)) throw new AttestError(`missing ${key}`);
  return v;
}

function exactKeys(map: CborValue, keys: string[]): void {
  if (!isMap(map) || map.size !== keys.length || !keys.every((k) => map.has(k))) {
    throw new AttestError(`expected exactly ${keys.join(", ")}`);
  }
}

interface AuthData {
  rpIdHash: Uint8Array;
  flags: number;
  counter: number;
  rest: Uint8Array;
}

function splitAuthData(authData: Uint8Array): AuthData {
  if (authData.length < 37) throw new AttestError("authenticator data too short");
  const counter = new DataView(authData.buffer, authData.byteOffset + 33, 4).getUint32(0);
  return { rpIdHash: authData.subarray(0, 32), flags: authData[32]!, counter, rest: authData.subarray(37) };
}

/** The single OCTET STRING inside the nonce extension: SEQUENCE { [1] EXPLICIT OCTET STRING }. */
function nonceFromExtension(value: Uint8Array): Uint8Array {
  const seq = children(readOne(value, TAG.SEQUENCE));
  if (seq.length !== 1 || seq[0]!.tag !== 0xa1) throw new AttestError("bad nonce extension");
  const inner = children(seq[0]!);
  if (inner.length !== 1 || inner[0]!.tag !== TAG.OCTET_STRING) throw new AttestError("bad nonce extension");
  return inner[0]!.content;
}

export async function verifyAttestation(input: AttestationInput): Promise<Attested> {
  try {
    return await attestation(input);
  } catch (e) {
    if (e instanceof CborError || e instanceof DerError || e instanceof CertError) throw new AttestError(e.message);
    throw e;
  }
}

async function attestation(input: AttestationInput): Promise<Attested> {
  const obj = decode(input.attestation);
  exactKeys(obj, ["fmt", "attStmt", "authData"]);
  if (field(obj, "fmt") !== "apple-appattest") throw new AttestError("not an App Attest attestation");
  const stmt = field(obj, "attStmt")!;
  exactKeys(stmt, ["x5c", "receipt"]);
  const x5c = field(stmt, "x5c");
  if (!Array.isArray(x5c) || x5c.length !== 2 || !x5c.every((c) => c instanceof Uint8Array)) {
    throw new AttestError("x5c must be [credCert, intermediate]");
  }
  const receipt = bytesField(stmt, "receipt");
  const authData = bytesField(obj, "authData");

  // 1. The chain: credCert <- intermediate <- the pinned Apple App Attest root.
  const leaf = parseCertificate(x5c[0] as Uint8Array);
  const intermediate = parseCertificate(x5c[1] as Uint8Array);
  if (!validAt(leaf, input.now) || !validAt(intermediate, input.now)) throw new AttestError("certificate expired or not yet valid");
  if (leaf.isCA || leaf.curve !== "P-256") throw new AttestError("unexpected credential certificate");
  let anchored = false;
  for (const root of input.roots) {
    if (validAt(root, input.now) && (await issuedBy(intermediate, root))) {
      anchored = true;
      break;
    }
  }
  if (!anchored) throw new AttestError("intermediate not issued by the App Attest root");
  if (!(await issuedBy(leaf, intermediate))) throw new AttestError("credential certificate not issued by the intermediate");

  // 2-4. nonce = SHA256(authData ‖ clientDataHash) must equal the credCert extension.
  const nonce = await sha256(concat(authData, input.clientDataHash));
  const ext = leaf.extensions.get(NONCE_OID);
  if (!ext) throw new AttestError("nonce extension missing");
  if (!equalBytes(nonceFromExtension(ext.value), nonce)) throw new AttestError("nonce mismatch");

  // 5. The key id is SHA256 of the credCert public key (uncompressed X9.62 point).
  if (!equalBytes(await sha256(leaf.publicKey), input.keyId)) throw new AttestError("key id mismatch");

  // 6-9. Authenticator data: RP ID hash, counter 0, aaguid, credential id.
  const ad = splitAuthData(authData);
  if (!equalBytes(ad.rpIdHash, await sha256(utf8(input.appId)))) throw new AttestError("rpIdHash mismatch");
  if (ad.counter !== 0) throw new AttestError("counter must be 0");
  if ((ad.flags & 0x40) === 0) throw new AttestError("no attested credential data");
  if (ad.rest.length < 18) throw new AttestError("authenticator data too short");
  if (!equalBytes(ad.rest.subarray(0, 16), AAGUID[input.environment])) throw new AttestError("aaguid does not match environment");
  const credLen = (ad.rest[16]! << 8) | ad.rest[17]!;
  const credId = ad.rest.subarray(18, 18 + credLen);
  if (credId.length !== credLen || !equalBytes(credId, input.keyId)) throw new AttestError("credential id mismatch");

  // The COSE key must be the credCert's key (EC2, ES256, P-256).
  const cose = decodeFirst(ad.rest, 18 + credLen);
  const key = cose.value;
  if (!isMap(key) || key.get(1) !== 2 || key.get(3) !== -7 || key.get(-1) !== 1) throw new AttestError("unexpected COSE key");
  const x = key.get(-2);
  const y = key.get(-3);
  if (!(x instanceof Uint8Array) || !(y instanceof Uint8Array) || !equalBytes(concat(new Uint8Array([4]), x, y), leaf.publicKey)) {
    throw new AttestError("COSE key does not match credential certificate");
  }

  // Newer iOS appends an extensions map (apple_validation_category_01, apple_bundle_version_01).
  const out: Attested = { publicKey: leaf.publicKey, receipt };
  if (cose.end < ad.rest.length) {
    const ext = decode(ad.rest.subarray(cose.end));
    if (!isMap(ext)) throw new AttestError("unexpected trailing authenticator data");
    const category = ext.get("apple_validation_category_01");
    if (category instanceof Uint8Array && category.length === 4) {
      out.validationCategory = new DataView(category.buffer, category.byteOffset, 4).getUint32(0, true);
    } else if (typeof category === "number") out.validationCategory = category;
    const version = ext.get("apple_bundle_version_01");
    if (typeof version === "string") out.bundleVersion = version;
  }
  return out;
}

export interface AssertionInput {
  assertion: Uint8Array;
  /** The exact bytes the phone signed (here: the raw request body). */
  clientData: Uint8Array;
  publicKey: Uint8Array;
  appId: string;
  storedCounter: number;
}

/** Verifies an assertion; returns its counter, which the caller must store. */
export async function verifyAssertion(input: AssertionInput): Promise<number> {
  try {
    return await assertion(input);
  } catch (e) {
    if (e instanceof CborError || e instanceof DerError || e instanceof CertError) throw new AttestError(e.message);
    throw e;
  }
}

async function assertion(input: AssertionInput): Promise<number> {
  const obj = decode(input.assertion);
  exactKeys(obj, ["signature", "authenticatorData"]);
  const signature = bytesField(obj, "signature");
  const authData = bytesField(obj, "authenticatorData");
  const ad = splitAuthData(authData);

  const nonce = await sha256(concat(authData, await sha256(input.clientData)));
  const key = await importEcKey(input.publicKey, "P-256");
  const ok = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, derSignatureToRaw(signature, 32), nonce);
  if (!ok) throw new AttestError("bad assertion signature", "signature");
  if (!equalBytes(ad.rpIdHash, await sha256(utf8(input.appId)))) throw new AttestError("rpIdHash mismatch");
  if (ad.counter <= input.storedCounter) throw new AttestError("assertion counter did not increase", "counter");
  return ad.counter;
}

let pinned: Certificate | undefined;
/** The pinned Apple root, parsed once (immutable, safe to share across requests). */
export function appleRoot(): Certificate {
  pinned ??= parseCertificate(pemToDer(APPLE_APP_ATTEST_ROOT_PEM));
  return pinned;
}
