// A minimal, strict DER reader: enough for the X.509 certificates in an App Attest chain.
// Low tag numbers only, definite minimal lengths only.

export class DerError extends Error {}

export interface Der {
  tag: number;
  /** The whole TLV, header included (what a signature covers for TBSCertificate). */
  raw: Uint8Array;
  /** The value bytes. */
  content: Uint8Array;
}

export const TAG = {
  BOOLEAN: 0x01,
  INTEGER: 0x02,
  BIT_STRING: 0x03,
  OCTET_STRING: 0x04,
  NULL: 0x05,
  OID: 0x06,
  UTC_TIME: 0x17,
  GENERALIZED_TIME: 0x18,
  SEQUENCE: 0x30,
  SET: 0x31,
} as const;

/** Reads one TLV at `start`. */
export function readDer(bytes: Uint8Array, start = 0): Der & { end: number } {
  let p = start;
  const need = (n: number) => {
    if (n > bytes.length - p) throw new DerError("truncated");
  };
  need(2);
  const tag = bytes[p++]!;
  if ((tag & 0x1f) === 0x1f) throw new DerError("high tag numbers unsupported");
  let len = bytes[p++]!;
  if (len === 0x80) throw new DerError("indefinite length");
  if (len > 0x80) {
    const n = len & 0x7f;
    if (n > 4) throw new DerError("length too long");
    need(n);
    len = 0;
    for (let i = 0; i < n; i++) len = len * 256 + bytes[p++]!;
    // DER: long form only when needed, and no leading zero bytes.
    if (len < 0x80 || len < 2 ** (8 * (n - 1))) throw new DerError("non-minimal length");
  }
  need(len);
  const end = p + len;
  return { tag, raw: bytes.subarray(start, end), content: bytes.subarray(p, end), end };
}

/** Reads one TLV spanning all of `bytes` and checks its tag. */
export function readOne(bytes: Uint8Array, tag: number): Der {
  const d = readDer(bytes);
  if (d.end !== bytes.length) throw new DerError("trailing bytes");
  if (d.tag !== tag) throw new DerError(`expected tag ${tag}, got ${d.tag}`);
  return d;
}

/** The children of a constructed value (SEQUENCE, SET, context-specific constructed). */
export function children(d: Der): Der[] {
  if ((d.tag & 0x20) === 0) throw new DerError("not constructed");
  const out: Der[] = [];
  let p = 0;
  while (p < d.content.length) {
    const c = readDer(d.content, p);
    out.push(c);
    p = c.end;
  }
  return out;
}

export function expectTag(d: Der | undefined, tag: number): Der {
  if (!d || d.tag !== tag) throw new DerError(`expected tag ${tag}`);
  return d;
}

/** Dotted OID string. */
export function oid(d: Der): string {
  expectTag(d, TAG.OID);
  const b = d.content;
  if (b.length === 0) throw new DerError("empty oid");
  const parts: number[] = [];
  let v = 0;
  for (let i = 0; i < b.length; i++) {
    if (v === 0 && b[i] === 0x80) throw new DerError("non-minimal oid");
    v = v * 128 + (b[i]! & 0x7f);
    if (!Number.isSafeInteger(v)) throw new DerError("oid arc too large");
    if ((b[i]! & 0x80) === 0) {
      if (parts.length === 0) {
        const first = v < 80 ? Math.floor(v / 40) : 2;
        parts.push(first, v - first * 40);
      } else parts.push(v);
      v = 0;
    } else if (i === b.length - 1) throw new DerError("truncated oid");
  }
  return parts.join(".");
}

/** BIT STRING value with zero unused bits. */
export function bitString(d: Der): Uint8Array {
  expectTag(d, TAG.BIT_STRING);
  if (d.content.length < 1 || d.content[0] !== 0) throw new DerError("unsupported bit string");
  return d.content.subarray(1);
}

/** UTCTime / GeneralizedTime (UTC, "Z", whole seconds) as epoch milliseconds. */
export function time(d: Der): number {
  const s = new TextDecoder().decode(d.content);
  let m: RegExpMatchArray | null;
  let year: number;
  if (d.tag === TAG.UTC_TIME) {
    m = s.match(/^(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$/);
    if (!m) throw new DerError("bad UTCTime");
    const yy = Number(m[1]);
    year = yy >= 50 ? 1900 + yy : 2000 + yy;
  } else if (d.tag === TAG.GENERALIZED_TIME) {
    m = s.match(/^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$/);
    if (!m) throw new DerError("bad GeneralizedTime");
    year = Number(m[1]);
  } else throw new DerError("expected a time");
  return Date.UTC(year, Number(m[2]) - 1, Number(m[3]), Number(m[4]), Number(m[5]), Number(m[6]));
}
