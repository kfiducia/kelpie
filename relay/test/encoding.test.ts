import { describe, expect, it } from "vitest";
import { CborError, decode } from "../src/cbor";
import { DerError, readDer } from "../src/der";
import { b64decode, b64encode, b64urlDecode, b64urlEncode, hexDecode } from "../src/encoding";

describe("strict base64", () => {
  it("round-trips every length", () => {
    for (let n = 0; n < 40; n++) {
      const bytes = crypto.getRandomValues(new Uint8Array(n));
      expect(b64decode(b64encode(bytes))).toEqual(bytes);
      expect(b64urlDecode(b64urlEncode(bytes))).toEqual(bytes);
    }
  });
  it("rejects non-canonical spellings", () => {
    expect(b64decode("QQ==")).toEqual(new Uint8Array([0x41]));
    expect(b64decode("QR==")).toBeNull(); // non-zero leftover bits
    expect(b64decode("QQ")).toBeNull(); // missing padding
    expect(b64decode("QQ=")).toBeNull();
    expect(b64decode("Q===")).toBeNull();
    expect(b64decode("QUFB\n")).toBeNull();
    expect(b64decode("QU-B")).toBeNull();
    expect(b64urlDecode("QQ==")).toBeNull(); // padding not allowed
    expect(b64urlDecode("QU+B")).toBeNull();
  });
  it("hex", () => {
    expect(hexDecode("00ff")).toEqual(new Uint8Array([0, 255]));
    expect(hexDecode("0")).toBeNull();
    expect(hexDecode("zz")).toBeNull();
  });
});

describe("CBOR decoder", () => {
  it("rejects what App Attest never uses", () => {
    expect(() => decode(new Uint8Array([0x5f]))).toThrow(CborError); // indefinite bytes
    expect(() => decode(new Uint8Array([0xc0, 0x00]))).toThrow(CborError); // tag
    expect(() => decode(new Uint8Array([0xf9, 0, 0]))).toThrow(CborError); // float16
    expect(() => decode(new Uint8Array([0xa2, 0x01, 0x00, 0x01, 0x00]))).toThrow(/duplicate/);
    expect(() => decode(new Uint8Array([0x00, 0x00]))).toThrow(/trailing/);
    expect(() => decode(new Uint8Array([0x5a, 0xff, 0xff, 0xff, 0xff]))).toThrow(/truncated/);
    expect(() => decode(new Uint8Array(20).fill(0x81))).toThrow(/deep|truncated/);
  });
});

describe("DER reader", () => {
  it("rejects non-minimal and indefinite lengths", () => {
    expect(() => readDer(new Uint8Array([0x04, 0x81, 0x01, 0x00]))).toThrow(DerError);
    expect(() => readDer(new Uint8Array([0x30, 0x80, 0x00, 0x00]))).toThrow(DerError);
    expect(() => readDer(new Uint8Array([0x04, 0x05, 0x00]))).toThrow(/truncated/);
  });
});
