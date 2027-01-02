import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { ResolvedSpec } from "@mcmcjs/core";
import type { FitRunner } from "@mcmcjs/engine";
import { describe, expect, it } from "vitest";
import { runChains, runFit } from "../src/fit";

const SAMPLES = JSON.stringify({
  size: [2, 1, 1],
  value_flat: [0.1, 0.2],
  parameters: ["mu"],
  name_map: { parameters: ["mu"], internals: [] },
});

const PROVENANCE = JSON.stringify({
  julia_version: "1.12.6",
  packages: { Turing: "0.45.0" },
  manifest_sha256: "deadbeef",
});

function spec(): ResolvedSpec {
  return {
    schema_version: "0",
    backend: { id: "turing", runtime: "julia", version: "release" },
    model: { kind: "file", path: "./m.jl", entry: "build_model" },
    sampler: {
      algorithm: "NUTS",
      draws: 2,
      warmup: 1,
      chains: 1,
      adapt_delta: 0.8,
      thin: 1,
      parallel: "serial",
    },
    data: { J: 8 },
    output: { format: "mcmcchains-json" },
    seed: 42,
    specPath: "/x/m.toml",
    modelPath: "/x/m.jl",
    specHash: "abc123",
  };
}

const out = (): string => join(mkdtempSync(join(tmpdir(), "mcmcjs-fit-test-")), "out.json");

describe("runFit", () => {
  it("carries the driver's warnings into the result and the run record", async () => {
    const outPath = out();
    const warnings = ["the model samples y"];
    const spawn: FitRunner = async () => {
      writeFileSync(outPath, SAMPLES);
      return {
        stdout: JSON.stringify({ ...JSON.parse(PROVENANCE), warnings }),
        stderr: "",
        code: 0,
      };
    };
    const result = await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      { spawn, projectDir: "/proj", outPath },
    );
    expect(result.warnings).toEqual(warnings);
    expect(JSON.parse(readFileSync(`${outPath}.run.json`, "utf8")).warnings).toEqual(warnings);
  });

  it("writes a samples file and run record, and reports ok", async () => {
    const outPath = out();
    let argv: string[] = [];
    let request: Record<string, unknown> = {};
    // The request file only exists while the driver runs; read it like the driver would.
    const spawn: FitRunner = async (_command, args) => {
      argv = args;
      request = JSON.parse(readFileSync(args.at(-1) as string, "utf8"));
      writeFileSync(outPath, SAMPLES);
      return { stdout: PROVENANCE, stderr: "", code: 0 };
    };
    const result = await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      { spawn, projectDir: "/proj", outPath },
    );

    expect(result.status).toBe("ok");
    expect(result.runtimeActual).toBe("1.12.6");
    expect(argv).toContain("--project=/proj");
    expect(argv.some((a) => a.endsWith("driver.jl"))).toBe(true);
    expect(argv.at(-1)?.endsWith("request.json")).toBe(true);
    expect(existsSync(argv.at(-1) as string)).toBe(false);

    expect(request.backend).toEqual({ id: "turing" });
    expect(request.model).toEqual({ file: "/x/m.jl", entry: "build_model" });
    expect(request.seed).toBe(42);
    expect(request.out).toBe(outPath);
    expect(request.data).toEqual({ J: 8 });

    const record = JSON.parse(readFileSync(`${outPath}.run.json`, "utf8"));
    expect(record.schema_version).toBe("0");
    expect(record.spec_hash).toBe("abc123");
    expect(record.runtime.actual).toBe("1.12.6");
    expect(record.packages.Turing).toBe("0.45.0");
  });

  it("passes a spec evaluation mode through to the request", async () => {
    const outPath = out();
    let request: Record<string, unknown> = {};
    const spawn: FitRunner = async (_command, args) => {
      request = JSON.parse(readFileSync(args.at(-1) as string, "utf8"));
      writeFileSync(outPath, SAMPLES);
      return { stdout: PROVENANCE, stderr: "", code: 0 };
    };
    const marginalized = spec();
    marginalized.model = {
      ...marginalized.model,
      evaluation_mode: "marginalized",
      monitor: ["sigma", "alpha0"],
    };
    await runFit(
      marginalized,
      { command: "/bin/julia", args: [] },
      { spawn, projectDir: "/proj", outPath },
    );

    expect(request.model).toEqual({
      file: "/x/m.jl",
      entry: "build_model",
      evaluation_mode: "marginalized",
      monitor: ["sigma", "alpha0"],
    });
  });

  it("passes verified checkpoint paths to the Julia driver", async () => {
    const outPath = out();
    let request: Record<string, unknown> = {};
    const spawn: FitRunner = async (_command, args) => {
      request = JSON.parse(readFileSync(args.at(-1) as string, "utf8"));
      writeFileSync(outPath, SAMPLES);
      return { stdout: PROVENANCE, stderr: "", code: 0 };
    };
    await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      {
        spawn,
        projectDir: "/proj",
        outPath,
        checkpointDir: "/checkpoints",
        checkpointScopeSha256: "a".repeat(64),
        resumeFrom: "/checkpoints/chain-0.bin",
        resumeSha256: "expected-hash",
      },
    );
    expect(request.checkpoint_dir).toBe("/checkpoints");
    expect(request.checkpoint_scope_sha256).toBe("a".repeat(64));
    expect(request.resume_from).toBe("/checkpoints/chain-0.bin");
    expect(request.resume_sha256).toBe("expected-hash");
    expect(request.data_sha256).toMatch(/^[0-9a-f]{64}$/);
    expect(request.stream_draws).toBe(true);
  });

  it("passes model output to onLog without the driver's provenance record", async () => {
    const outPath = out();
    const spawn: FitRunner = async (_command, _args, opts) => {
      opts?.onLog?.("iteration 1", "stdout");
      opts?.onLog?.('{"loss":2}', "stdout");
      opts?.onLog?.("", "stdout");
      opts?.onLog?.("", "stdout");
      opts?.onLog?.(PROVENANCE.trim(), "stdout");
      opts?.onLog?.("a warning", "stderr");
      writeFileSync(outPath, SAMPLES);
      // The captured stdout can be cut off before the record.
      return { stdout: "iteration 1\n", stderr: "", code: 0 };
    };
    const seen: string[] = [];
    const result = await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      {
        spawn,
        projectDir: "/proj",
        outPath,
        onLog: (line, stream) => seen.push(`${stream}: ${line}`),
      },
    );
    expect(result.status).toBe("ok");
    expect(result.runtimeActual).toBe("1.12.6");
    // Of the two empty lines, the model printed the first and the driver the second.
    expect(seen).toEqual([
      "stdout: iteration 1",
      'stdout: {"loss":2}',
      "stdout: ",
      "stderr: a warning",
    ]);
  });

  it("fails when a streamed draw batch did not arrive", async () => {
    const outPath = out();
    const sent = { ...JSON.parse(PROVENANCE), draw_batches: { 0: [1, 2] } };
    const spawn: FitRunner = async (_command, _args, opts) => {
      // The second is a copy that the model printed.
      for (let i = 0; i < 2; i++)
        await opts?.onDraws?.({ chain: 0, seq: 1, iteration: 2, draws: { mu: [0.2] } });
      writeFileSync(outPath, SAMPLES);
      return { stdout: JSON.stringify(sent), stderr: "", code: 0 };
    };
    const julia = { command: "/bin/julia", args: [] };
    const io = { spawn, projectDir: "/proj", outPath };
    const result = await runFit(spec(), julia, { ...io, onDraws: () => {} });
    expect(result).toMatchObject({ status: "error", stage: "sample" });
    expect(result.error).toContain("chain 0: 1 of 2 streamed draw batches did not arrive");
    expect((await runFit(spec(), julia, io)).status).toBe("ok");
  });

  it("rejects a resume without a trusted checksum", async () => {
    const spawn: FitRunner = async () => {
      throw new Error("driver should not be started");
    };
    await expect(
      runFit(
        spec(),
        { command: "/bin/julia", args: [] },
        {
          spawn,
          projectDir: "/proj",
          outPath: out(),
          resumeFrom: "/checkpoints/chain-0.bin",
        },
      ),
    ).rejects.toThrow("resumeSha256 is required");
  });

  it("requires an immutable source and runtime scope for checkpoints", async () => {
    const spawn: FitRunner = async () => {
      throw new Error("driver should not be started");
    };
    await expect(
      runFit(
        spec(),
        { command: "/bin/julia", args: [] },
        {
          spawn,
          projectDir: "/proj",
          outPath: out(),
          checkpointDir: "/checkpoints",
        },
      ),
    ).rejects.toThrow("checkpointScopeSha256 is required");
  });

  it("forwards a valid original chain selection and rejects invalid indexes", async () => {
    const outPath = out();
    let request: Record<string, unknown> = {};
    const spawn: FitRunner = async (_command, args) => {
      request = JSON.parse(readFileSync(args.at(-1) as string, "utf8"));
      writeFileSync(outPath, SAMPLES);
      return { stdout: PROVENANCE, stderr: "", code: 0 };
    };
    await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      {
        spawn,
        projectDir: "/proj",
        outPath,
        checkpointDir: "/checkpoints",
        checkpointScopeSha256: "a".repeat(64),
        chainSelection: { index: 1, count: 2 },
      },
    );
    expect(request.chain_selection).toEqual({ index: 1, count: 2 });
    await expect(
      runFit(
        spec(),
        { command: "/bin/julia", args: [] },
        {
          spawn,
          projectDir: "/proj",
          outPath,
          checkpointDir: "/checkpoints",
          checkpointScopeSha256: "a".repeat(64),
          chainSelection: { index: 2, count: 2 },
        },
      ),
    ).rejects.toThrow("chainSelection requires one checkpointed chain");
  });

  it("reports the driver stage and message on failure", async () => {
    const outPath = out();
    const spawn: FitRunner = async () => ({
      stdout: "",
      stderr: JSON.stringify({ error: "model failed to compile", stage: "compile" }),
      code: 1,
    });
    const result = await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      { spawn, projectDir: "/proj", outPath },
    );

    expect(result.status).toBe("error");
    expect(result.stage).toBe("compile");
    expect(result.error).toContain("model failed");
    expect(existsSync(`${outPath}.run.json`)).toBe(false);
  });

  it("errors when the driver exits cleanly but writes no artifact", async () => {
    const outPath = out();
    const spawn: FitRunner = async () => ({ stdout: PROVENANCE, stderr: "", code: 0 });
    const result = await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      { spawn, projectDir: "/proj", outPath },
    );
    expect(result.status).toBe("error");
    expect(existsSync(`${outPath}.run.json`)).toBe(false);
  });

  it("reports cancelled when the runner returns cancelled, and passes the signal through", async () => {
    const outPath = out();
    const controller = new AbortController();
    let sawSignal: AbortSignal | undefined;
    const spawn: FitRunner = async (_command, _args, opts) => {
      sawSignal = opts?.signal;
      return { stdout: "", stderr: "", code: 1, cancelled: true };
    };
    const result = await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      { spawn, projectDir: "/proj", outPath, signal: controller.signal },
    );
    expect(result.status).toBe("cancelled");
    expect(sawSignal).toBe(controller.signal);
    expect(existsSync(`${outPath}.run.json`)).toBe(false);
  });

  it("reports cancelled without spawning when the signal is already aborted", async () => {
    const outPath = out();
    let spawned = false;
    const spawn: FitRunner = async () => {
      spawned = true;
      return { stdout: "", stderr: "", code: 0 };
    };
    const result = await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      { spawn, projectDir: "/proj", outPath, signal: AbortSignal.abort() },
    );
    expect(result.status).toBe("cancelled");
    expect(spawned).toBe(false);
  });

  it("errors at the write stage when the artifact does not parse", async () => {
    const outPath = out();
    const spawn: FitRunner = async () => {
      writeFileSync(outPath, "{not valid mcmcchains}");
      return { stdout: PROVENANCE, stderr: "", code: 0 };
    };
    const result = await runFit(
      spec(),
      { command: "/bin/julia", args: [] },
      { spawn, projectDir: "/proj", outPath },
    );
    expect(result.status).toBe("error");
    expect(result.stage).toBe("write");
    expect(result.error).toMatch(/did not parse/);
  });
});

describe("runChains", () => {
  const io = {
    projectDir: "/proj",
    checkpointDir: "/checkpoints",
    checkpointScopeSha256: "a".repeat(64),
  };
  const julia = { command: "/bin/julia", args: [] };

  it("sends every chain in one request", async () => {
    let request: Record<string, unknown> = {};
    const spawn: FitRunner = async (_command, args) => {
      request = JSON.parse(readFileSync(args.at(-1) as string, "utf8"));
      return { stdout: "", stderr: "", code: 1 };
    };
    await runChains(spec(), julia, { ...io, spawn }, [
      { chain: 2, outPath: "/out/2.json", resumeFrom: "/saved/2.bin", resumeSha256: "h2" },
      { chain: 0, outPath: "/out/0.json", draws: 5, chainCount: 3 },
    ]);
    const { sampler } = spec();
    expect(request).toMatchObject({ checkpoint_dir: "/checkpoints", data: { J: 8 } });
    expect(request.chains).toEqual([
      { chain: 2, out: "/out/2.json", sampler, resume_from: "/saved/2.bin", resume_sha256: "h2" },
      {
        chain: 0,
        out: "/out/0.json",
        sampler: { ...sampler, draws: 5 },
        chain_selection: { index: 0, count: 3 },
      },
    ]);
  });

  it("keeps the chains that finished when another fails and the process is killed", async () => {
    const chains = [0, 1, 2].map((chain) => ({ chain, outPath: out(), chainCount: 3 }));
    const spawn: FitRunner = async () => {
      writeFileSync(chains[0]?.outPath as string, SAMPLES);
      const ok = { mcmcjs: "chain", chain: 0, ok: true, provenance: JSON.parse(PROVENANCE) };
      const failed = { mcmcjs: "chain", chain: 1, ok: false, stage: "sample", error: "chain 1: x" };
      const stdout = `${JSON.stringify(ok)}\nmodel output\n${JSON.stringify(failed)}\n`;
      return { stdout, stderr: "", code: 137 };
    };
    const results = await runChains(spec(), julia, { ...io, spawn }, chains);
    expect(results).toMatchObject([
      { chain: 0, status: "ok", samplesFile: chains[0]?.outPath, runtimeActual: "1.12.6" },
      { chain: 1, status: "error", stage: "sample", error: "chain 1: x" },
      { chain: 2, status: "error", error: "julia exited with code 137" },
    ]);
  });

  it("rejects a chain with no way to start, listed twice, or sharing a file", async () => {
    const spawn: FitRunner = async () => {
      throw new Error("driver should not be started");
    };
    const run = (chains: Parameters<typeof runChains>[3]) =>
      runChains(spec(), julia, { ...io, spawn }, chains);
    const chain = { chain: 1, outPath: "/out/1.json" };
    await expect(run([chain])).rejects.toThrow("chain 1 requires either resumeFrom or chainCount");
    await expect(run([{ ...chain, resumeFrom: "/1.bin" }])).rejects.toThrow("resumeSha256");
    const restart = { ...chain, chainCount: 2 };
    await expect(run([restart, restart])).rejects.toThrow("each listed once");
    const sameFile = { ...restart, chain: 0, outPath: "/out/../out/1.json" };
    await expect(run([restart, sameFile])).rejects.toThrow("a different outPath for each chain");
  });
});
