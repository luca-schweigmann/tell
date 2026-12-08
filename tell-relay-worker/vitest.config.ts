import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";

// QUOTA_BYTES = 9 MiB so the quota boundary is testable with real 8 MiB + 1 MiB blobs.
export default defineConfig({
  plugins: [
    cloudflareTest({
      wrangler: { configPath: "./wrangler.toml" },
      miniflare: {
        bindings: { QUOTA_BYTES: "9437184" },
      },
    }),
  ],
  test: {
    testTimeout: 30000,
  },
});
