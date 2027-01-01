import { existsSync, globSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { driverDir, driverPath, pinnedEnvDir, workerPath } from "../src/runner-common";

const SRC = join(__dirname, "..", "src");

const files = (cwd: string) => globSync("**/*.{jl,toml}", { cwd }).sort();

describe("driverDir", () => {
  it("materializes every asset where Julia can include it", () => {
    expect(existsSync(driverPath())).toBe(true);
    expect(existsSync(workerPath())).toBe(true);
    expect(existsSync(join(pinnedEnvDir(), "Manifest.toml"))).toBe(true);
  });

  it("is stable across calls and content-keyed", () => {
    expect(driverDir()).toBe(driverDir());
    expect(driverDir()).toMatch(/[0-9a-f]{16}$/);
  });

  // A Julia file that assets.ts does not import is missing from the npm package.
  it("writes every Julia source file with the same bytes", () => {
    const sources = new Map([
      ...files(join(SRC, "driver")).map((f) => [f, join(SRC, "driver", f)] as const),
      ...files(join(SRC, "julia-env")).map(
        (f) => [join("julia-env", f), join(SRC, "julia-env", f)] as const,
      ),
    ]);
    expect(files(driverDir())).toEqual([...sources.keys()].sort());
    for (const [name, source] of sources) {
      expect(readFileSync(join(driverDir(), name), "utf8"), name).toBe(
        readFileSync(source, "utf8"),
      );
    }
  });
});
