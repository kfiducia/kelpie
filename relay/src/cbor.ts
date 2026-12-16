// A minimal, strict CBOR (RFC 8949) decoder: just what App Attest attestation and assertion
// objects use. Unsigned/negative integers (within 2^53), byte and text strings, arrays, maps,
// false/true/null. Everything else (indefinite lengths, tags, floats, duplicate map keys,
// over-deep nesting) is rejected.

export type CborValue = number | Uint8Array | string | boolean | null | CborValue[] | CborMap;
export type CborMap = Map<string | number, CborValue>;

export class CborError extends Error {}

const MAX_DEPTH = 8;
const MAX_ITEMS = 1024;

class Reader {
  pos: number;
  constructor(readonly bytes: Uint8Array, start: number) {
    this.pos = start;
  }
  byte(): number {
    if (this.pos >= this.bytes.length) throw new CborError("truncated");
    return this.bytes[this.pos++]!;
  }
  take(n: number): Uint8Array {
    if (n > this.bytes.length - this.pos) throw new CborError("truncated");
    const out = this.bytes.subarray(this.pos, this.pos + n);
    this.pos += n;
    return out;
  }
  argument(info: number): number {
    if (info < 24) return info;
    let n = 0;
    const size = info === 24 ? 1 : info === 25 ? 2 : info === 26 ? 4 : info === 27 ? 8 : 0;
    if (size === 0) throw new CborError("unsupported length encoding");
    for (let i = 0; i < size; i++) n = n * 256 + this.byte();
    if (!Number.isSafeInteger(n)) throw new CborError("integer too large");
    return n;
  }
}

function item(r: Reader, depth: number): CborValue {
  if (depth > MAX_DEPTH) throw new CborError("nested too deep");
  const head = r.byte();
  const major = head >> 5;
  const info = head & 31;
  switch (major) {
    case 0:
      return r.argument(info);
    case 1:
      return -1 - r.argument(info);
    case 2:
      return r.take(r.argument(info));
    case 3: {
      const bytes = r.take(r.argument(info));
      try {
        return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes);
      } catch {
        throw new CborError("invalid utf-8");
      }
    }
    case 4: {
      const n = r.argument(info);
      if (n > MAX_ITEMS) throw new CborError("array too long");
      const out: CborValue[] = [];
      for (let i = 0; i < n; i++) out.push(item(r, depth + 1));
      return out;
    }
    case 5: {
      const n = r.argument(info);
      if (n > MAX_ITEMS) throw new CborError("map too long");
      const out: CborMap = new Map();
      for (let i = 0; i < n; i++) {
        const key = item(r, depth + 1);
        if (typeof key !== "string" && typeof key !== "number") throw new CborError("unsupported map key");
        if (out.has(key)) throw new CborError("duplicate map key");
        out.set(key, item(r, depth + 1));
      }
      return out;
    }
    case 7:
      if (info === 20) return false;
      if (info === 21) return true;
      if (info === 22) return null;
      throw new CborError("unsupported simple value");
    default:
      throw new CborError("unsupported major type");
  }
}

/** Decodes one item at `start`; returns it and the offset just after it. */
export function decodeFirst(bytes: Uint8Array, start = 0): { value: CborValue; end: number } {
  const r = new Reader(bytes, start);
  const value = item(r, 0);
  return { value, end: r.pos };
}

/** Decodes exactly one item spanning all of `bytes`. */
export function decode(bytes: Uint8Array): CborValue {
  const { value, end } = decodeFirst(bytes);
  if (end !== bytes.length) throw new CborError("trailing bytes");
  return value;
}

export function isMap(v: CborValue | undefined): v is CborMap {
  return v instanceof Map;
}
