// Just enough X.509 to check an App Attest certificate chain: ECDSA P-256/P-384 keys and
// ecdsa-with-SHA256/384 signatures, validity, basic constraints, and raw extension values.

import { DerError, TAG, bitString, children, expectTag, oid, readOne, time, type Der } from "./der";
import { b64decode, equalBytes } from "./encoding";

const OID = {
  ecPublicKey: "1.2.840.10045.2.1",
  p256: "1.2.840.10045.3.1.7",
  p384: "1.3.132.0.34",
  ecdsaSha256: "1.2.840.10045.4.3.2",
  ecdsaSha384: "1.2.840.10045.4.3.3",
  basicConstraints: "2.5.29.19",
  keyUsage: "2.5.29.15",
  extKeyUsage: "2.5.29.37",
} as const;

/** Extensions we understand enough to accept when marked critical. */
const KNOWN_CRITICAL = new Set<string>([OID.basicConstraints, OID.keyUsage, OID.extKeyUsage]);

export type Curve = "P-256" | "P-384";

export interface Certificate {
  tbs: Uint8Array;
  sigAlg: string;
  signature: Uint8Array;
  issuer: Uint8Array;
  subject: Uint8Array;
  notBefore: number;
  notAfter: number;
  spki: Uint8Array;
  curve: Curve;
  /** Uncompressed EC point (0x04 ‖ X ‖ Y). */
  publicKey: Uint8Array;
  isCA: boolean;
  /** extnValue (the OCTET STRING's contents) by OID. */
  extensions: Map<string, { critical: boolean; value: Uint8Array }>;
}

export class CertError extends Error {}

export function pemToDer(pem: string): Uint8Array {
  const m = pem.match(/-----BEGIN CERTIFICATE-----([\s\S]+?)-----END CERTIFICATE-----/);
  const der = m ? b64decode(m[1]!.replace(/\s+/g, "")) : null;
  if (!der) throw new CertError("bad PEM");
  return der;
}

export function parseCertificate(der: Uint8Array): Certificate {
  try {
    return parse(der);
  } catch (e) {
    if (e instanceof DerError) throw new CertError(`malformed certificate: ${e.message}`);
    throw e;
  }
}

function algorithm(d: Der | undefined): string {
  const parts = children(expectTag(d, TAG.SEQUENCE));
  // ECDSA AlgorithmIdentifiers have no parameters (RFC 5758).
  if (parts.length !== 1) throw new CertError("unexpected algorithm parameters");
  return oid(parts[0]!);
}

function parse(der: Uint8Array): Certificate {
  const cert = children(readOne(der, TAG.SEQUENCE));
  if (cert.length !== 3) throw new CertError("certificate must have 3 parts");
  const tbsDer = expectTag(cert[0], TAG.SEQUENCE);
  const sigAlg = algorithm(cert[1]);
  const signature = bitString(cert[2]!);

  const tbs = children(tbsDer);
  let i = 0;
  if (tbs[i]?.tag === 0xa0) {
    const version = children(tbs[i]!);
    if (version.length !== 1 || version[0]!.tag !== TAG.INTEGER || version[0]!.content.length !== 1 || version[0]!.content[0] !== 2) {
      throw new CertError("only X.509 v3");
    }
    i++;
  } else throw new CertError("only X.509 v3");
  expectTag(tbs[i++], TAG.INTEGER); // serial
  if (algorithm(tbs[i++]) !== sigAlg) throw new CertError("signature algorithm mismatch");
  const issuer = expectTag(tbs[i++], TAG.SEQUENCE).raw;
  const validity = children(expectTag(tbs[i++], TAG.SEQUENCE));
  if (validity.length !== 2) throw new CertError("bad validity");
  const notBefore = time(validity[0]!);
  const notAfter = time(validity[1]!);
  const subject = expectTag(tbs[i++], TAG.SEQUENCE).raw;
  const spkiDer = expectTag(tbs[i++], TAG.SEQUENCE);
  const spki = children(spkiDer);
  if (spki.length !== 2) throw new CertError("bad public key info");
  const keyAlg = children(expectTag(spki[0], TAG.SEQUENCE));
  if (keyAlg.length !== 2 || oid(keyAlg[0]!) !== OID.ecPublicKey) throw new CertError("not an EC key");
  const curveOid = oid(keyAlg[1]!);
  const curve: Curve | null = curveOid === OID.p256 ? "P-256" : curveOid === OID.p384 ? "P-384" : null;
  if (!curve) throw new CertError("unsupported curve");
  const publicKey = bitString(spki[1]!);
  if (publicKey.length !== (curve === "P-256" ? 65 : 97) || publicKey[0] !== 0x04) {
    throw new CertError("expected an uncompressed EC point");
  }

  // Skip the optional issuerUniqueID [1] / subjectUniqueID [2]; extensions are [3].
  while (tbs[i] && (tbs[i]!.tag === 0x81 || tbs[i]!.tag === 0x82 || tbs[i]!.tag === 0xa1 || tbs[i]!.tag === 0xa2)) i++;
  const extensions = new Map<string, { critical: boolean; value: Uint8Array }>();
  if (tbs[i]?.tag === 0xa3) {
    const wrapped = children(tbs[i]!);
    if (wrapped.length !== 1) throw new CertError("bad extensions");
    for (const ext of children(expectTag(wrapped[0], TAG.SEQUENCE))) {
      const parts = children(expectTag(ext, TAG.SEQUENCE));
      const id = oid(parts[0]!);
      let critical = false;
      let v = 1;
      if (parts[1]?.tag === TAG.BOOLEAN) {
        if (parts[1].content.length !== 1 || parts[1].content[0] !== 0xff) throw new CertError("bad critical flag");
        critical = true;
        v = 2;
      }
      if (parts.length !== v + 1) throw new CertError("bad extension");
      const value = expectTag(parts[v], TAG.OCTET_STRING).content;
      if (extensions.has(id)) throw new CertError("duplicate extension");
      if (critical && !KNOWN_CRITICAL.has(id)) throw new CertError(`unknown critical extension ${id}`);
      extensions.set(id, { critical, value });
    }
    i++;
  }
  if (i !== tbs.length) throw new CertError("unexpected fields in certificate");

  let isCA = false;
  const bc = extensions.get(OID.basicConstraints);
  if (bc) {
    const seq = children(readOne(bc.value, TAG.SEQUENCE));
    if (seq[0]?.tag === TAG.BOOLEAN) isCA = seq[0].content[0] === 0xff;
  }

  return {
    tbs: tbsDer.raw,
    sigAlg,
    signature,
    issuer,
    subject,
    notBefore,
    notAfter,
    spki: spkiDer.raw,
    curve,
    publicKey,
    isCA,
    extensions,
  };
}

/** DER ECDSA-Sig-Value → IEEE P1363 r‖s, the form WebCrypto verifies. */
export function derSignatureToRaw(sig: Uint8Array, size: number): Uint8Array {
  const parts = children(readOne(sig, TAG.SEQUENCE));
  if (parts.length !== 2) throw new CertError("bad signature");
  const out = new Uint8Array(size * 2);
  parts.forEach((p, n) => {
    let v = expectTag(p, TAG.INTEGER).content;
    if (v.length === 0 || (v[0]! & 0x80) !== 0) throw new CertError("bad signature integer");
    while (v.length > 1 && v[0] === 0) v = v.subarray(1);
    if (v.length > size) throw new CertError("signature integer too large");
    out.set(v, n * size + size - v.length);
  });
  return out;
}

export async function importEcKey(publicKey: Uint8Array, curve: Curve): Promise<CryptoKey> {
  return crypto.subtle.importKey("raw", publicKey, { name: "ECDSA", namedCurve: curve }, false, ["verify"]);
}

/** Whether `cert` was signed by `issuer` (names chain, signature verifies, issuer is a CA). */
export async function issuedBy(cert: Certificate, issuer: Certificate): Promise<boolean> {
  if (!issuer.isCA || !equalBytes(cert.issuer, issuer.subject)) return false;
  const hash = cert.sigAlg === OID.ecdsaSha256 ? "SHA-256" : cert.sigAlg === OID.ecdsaSha384 ? "SHA-384" : null;
  if (!hash) return false;
  let raw: Uint8Array;
  try {
    raw = derSignatureToRaw(cert.signature, issuer.curve === "P-256" ? 32 : 48);
  } catch {
    return false;
  }
  const key = await importEcKey(issuer.publicKey, issuer.curve);
  return crypto.subtle.verify({ name: "ECDSA", hash }, key, raw, cert.tbs);
}

export const validAt = (cert: Certificate, now: number): boolean => cert.notBefore <= now && now <= cert.notAfter;
