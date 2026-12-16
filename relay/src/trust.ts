// The App Attest trust anchors: Apple's pinned root only. The tests swap this module for
// test/trust-with-test-root.ts through a Vite alias (vitest.config.ts), so the production bundle
// has no way to trust anything else.

import { appleRoot } from "./appattest";
import type { Certificate } from "./x509";

export function trustAnchors(): Certificate[] {
  return [appleRoot()];
}
