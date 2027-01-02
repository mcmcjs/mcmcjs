// @vitest-environment node
import { join } from "node:path";
import { build, type Rollup } from "vite";
import { expect, it } from "vitest";

// Code that reads localStorage while it loads stops the editor from starting where
// the browser blocks storage. Pinia's devtools dependency does that.
it("bundles Pinia without anything that reads localStorage", async () => {
  const root = join(__dirname, "..");
  const [bundle] = (await build({
    root,
    configFile: join(root, "vite.config.ts"),
    logLevel: "silent",
    build: {
      write: false,
      lib: { entry: join(root, "node_modules/pinia/dist/pinia.mjs"), formats: ["es"] },
    },
  })) as Rollup.RollupOutput[];
  const code = bundle.output.map((file) => (file.type === "chunk" ? file.code : "")).join("\n");
  expect(code).toContain("createPinia");
  expect(code).not.toContain("localStorage");
});
