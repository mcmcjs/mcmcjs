import { readFileSync } from "node:fs";
import { defineConfig } from "vitest/config";

export default defineConfig({
  // Mirror the text loaders in the doodleppl (`.tpl`) and julia (`.jl`, `.toml`) builds.
  plugins: [
    {
      name: "text-files",
      enforce: "pre",
      load(id: string) {
        if (/\.(tpl|jl|toml)$/.test(id)) {
          return `export default ${JSON.stringify(readFileSync(id, "utf8"))};`;
        }
        return null;
      },
    },
  ],
  // The CLI build stamps its version in; tests get a stand-in.
  define: { __MCMC_VERSION__: '"0.0.0-test"' },
  test: {
    include: ["packages/**/test/**/*.test.ts", "report/test/**/*.test.ts"],
    globalSetup: "./vitest.global-setup.ts",
    coverage: { provider: "v8", include: ["packages/*/src/**/*.ts"] },
  },
});
