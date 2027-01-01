import { defineConfig } from "tsup";

export default defineConfig({
  entry: ["src/index.ts"],
  format: ["esm", "cjs"],
  dts: true,
  clean: true,
  sourcemap: true,
  shims: true,
  // Inline the Julia driver and pinned env as strings, so a single-file binary carries them.
  esbuildOptions: (options) => {
    options.loader = { ...options.loader, ".jl": "text", ".toml": "text" };
  },
  outExtension: ({ format }) => ({ js: format === "cjs" ? ".cjs" : ".js" }),
});
