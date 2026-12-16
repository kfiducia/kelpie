import { fileURLToPath } from "node:url";
import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";
import { TEST_APNS_P8 } from "./test/fixtures";

export default defineConfig({
  resolve: {
    // Tests trust the throwaway test root as well as Apple's. Only this config does that; the
    // deployed bundle is built from src/trust.ts, which trusts Apple's root alone.
    alias: [{ find: /^\.\/trust$/, replacement: fileURLToPath(String(new URL("./test/trust-with-test-root.ts", import.meta.url))) }],
  },
  plugins: [
    cloudflareTest({
      wrangler: { configPath: "./wrangler.jsonc" },
      miniflare: {
        // Stand-ins for the Worker secrets (throwaway values, see test/fixtures.ts).
        bindings: {
          APNS_KEY_SANDBOX_P8: TEST_APNS_P8,
          APNS_KEY_SANDBOX_ID: "SANDBOXKID",
          APNS_KEY_PRODUCTION_P8: TEST_APNS_P8,
          APNS_KEY_PRODUCTION_ID: "PRODKEYID0",
          APNS_TEAM_ID: "98HL9432XR",
          APNS_TOPIC: "com.kfiducia.kelpie",
          CHALLENGE_HMAC_KEY: "dGVzdC1vbmx5LWNoYWxsZW5nZS1rZXktMzItYnl0ZXM=",
        },
      },
    }),
  ],
});
