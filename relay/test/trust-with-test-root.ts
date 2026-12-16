// Test-only replacement for src/trust.ts (wired by the alias in vitest.config.ts): Apple's root
// plus the throwaway test root, so tests can register phones with chains they issue.

import { appleRoot } from "../src/appattest";
import { parseCertificate, pemToDer, type Certificate } from "../src/x509";
import { TEST_ROOT_CERT_PEM } from "./fixtures";

export function trustAnchors(): Certificate[] {
  return [appleRoot(), parseCertificate(pemToDer(TEST_ROOT_CERT_PEM))];
}
