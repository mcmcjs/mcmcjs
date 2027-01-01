import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { driverDir, driverPath, pinnedEnvDir, workerPath } from "../src/runner-common";

const SRC = join(__dirname, "..", "src");

describe("driverDir", () => {
  it("materializes every asset where Julia can include it", () => {
    const dir = driverDir();
    expect(existsSync(driverPath())).toBe(true);
    expect(existsSync(workerPath())).toBe(true);
    // driver.jl and worker.jl include fitlib.jl through @__DIR__.
    expect(existsSync(join(dir, "fitlib.jl"))).toBe(true);
    expect(existsSync(join(pinnedEnvDir(), "Manifest.toml"))).toBe(true);
  });

  it("is stable across calls and content-keyed", () => {
    expect(driverDir()).toBe(driverDir());
    expect(driverDir()).toMatch(/[0-9a-f]{16}$/);
  });

  it.each([
    ["driver.jl", "driver/driver.jl"],
    ["worker.jl", "driver/worker.jl"],
    ["fitlib.jl", "driver/fitlib.jl"],
    ["julia-env/Project.toml", "julia-env/Project.toml"],
    ["julia-env/Manifest.toml", "julia-env/Manifest.toml"],
  ])("writes %s with the same bytes as its source", (name, source) => {
    expect(readFileSync(join(driverDir(), name), "utf8")).toBe(
      readFileSync(join(SRC, source), "utf8"),
    );
  });
});
