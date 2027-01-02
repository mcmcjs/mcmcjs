import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import {
  canonicalJson,
  parseSamples,
  type ResolvedSpec,
  RUN_RECORD_SCHEMA_VERSION,
  type RunRecord,
} from "@mcmcjs/core";
import type {
  DrawBatch,
  FitProgress,
  FitResult,
  FitRunner,
  WarmupCheckpoint,
} from "@mcmcjs/engine";
import { driverPath, lastJsonLine, sha256, sharedTmpParent, toStage } from "./runner-common";

export interface FitIo {
  /** Spawns the Julia process; injectable so runFit is testable without Julia. */
  spawn: FitRunner;
  /** The managed Julia project directory passed as --project. */
  projectDir: string;
  /** Where the samples file is written. */
  outPath: string;
  /** Where the run record is written; defaults to `<outPath>.run.json`. */
  recordPath?: string;
  /** Streamed per-chain sampling progress. */
  onProgress?: (progress: FitProgress) => void;
  /** Streamed draw batches as sampling proceeds. */
  /** A returned Promise holds the producer until the batch is consumed. */
  onDraws?: (batch: DrawBatch) => unknown;
  /** Sampler state saved during warmup, before any retained draws. */
  onWarmupCheckpoint?: (checkpoint: WarmupCheckpoint) => unknown;
  /** Raw console lines from the sampler as they arrive (structured progress/draws
   * lines are filtered out), for surfacing solver logs live. */
  onLog?: (line: string, stream: "stdout" | "stderr") => void;
  /** Draws per streamed batch (driver default 25); lower it when models have many leaves. */
  drawBatchSize?: number;
  /** Write a checkpoint for each chain at every streamed draw-batch boundary. */
  checkpointDir?: string;
  /** Digest of the immutable model source bundle and runtime image. */
  checkpointScopeSha256?: string;
  /** Resume one Turing or JuliaBUGS NUTS chain from a checkpoint written by this runtime. */
  resumeFrom?: string;
  /** Expected SHA-256 of the checkpoint bytes, checked before deserialization. */
  resumeSha256?: string;
  /** Run one original chain by its zero-based index and original chain count. */
  chainSelection?: { index: number; count: number };
  /** Aborts an in-progress fit; the run then ends with a "cancelled" status. */
  signal?: AbortSignal;
  /** Source path when the data came from a referenced file; recorded, not copied. */
  dataFile?: string;
  /** Overrides the recorded data hash (e.g. the data file's bytes hash). */
  dataSha256?: string;
  tmpDir?: string;
}

/** One chain of a fit that `runChains` continues. */
export interface ChainRun {
  /** The chain's original zero-based index. */
  chain: number;
  /** Where this chain's samples file is written; its run record goes beside it. */
  outPath: string;
  /** Draws to add to this chain; defaults to the spec's `draws`. */
  draws?: number;
  /** Continue from this checkpoint of the chain. */
  resumeFrom?: string;
  /** Expected SHA-256 of the checkpoint bytes. */
  resumeSha256?: string;
  /** Without a checkpoint: run the chain from its start, as one of this many original chains. */
  chainCount?: number;
}

/** How one chain of `runChains` ended. */
export interface ChainResult extends FitResult {
  chain: number;
  /**
   * Set when nothing ran because the model file could change its own global variables, which
   * the chains would share. `runFit` can still continue each chain in its own process.
   */
  reason?: "shared_globals";
}

/** A fresh request dir under the shared per-user tmp parent. */
export function makeRequestDir(kind: string): string {
  const parent = sharedTmpParent();
  mkdirSync(parent, { recursive: true });
  return mkdtempSync(join(parent, `${kind}-`));
}

/** The driver/worker request object for one fit. */
export function fitRequest(
  spec: ResolvedSpec,
  outPath: string,
  opts?: {
    streamDraws?: boolean;
    drawBatchSize?: number;
    checkpointDir?: string;
    checkpointScopeSha256?: string;
    resumeFrom?: string;
    resumeSha256?: string;
    chainSelection?: { index: number; count: number };
  },
): Record<string, unknown> {
  return {
    schema_version: spec.schema_version,
    backend: { id: spec.backend.id },
    model: {
      file: spec.modelPath,
      entry: spec.model.entry,
      ...(spec.model.evaluation_mode ? { evaluation_mode: spec.model.evaluation_mode } : {}),
      ...(spec.model.monitor ? { monitor: spec.model.monitor } : {}),
    },
    data: spec.data,
    sampler: spec.sampler,
    seed: spec.seed,
    out: outPath,
    ...(opts?.streamDraws ? { stream_draws: true } : {}),
    ...(opts?.drawBatchSize ? { draw_batch_size: opts.drawBatchSize } : {}),
    ...(opts?.checkpointDir ? { checkpoint_dir: opts.checkpointDir } : {}),
    ...(opts?.checkpointScopeSha256 ? { checkpoint_scope_sha256: opts.checkpointScopeSha256 } : {}),
    ...(opts?.resumeFrom ? { resume_from: opts.resumeFrom } : {}),
    ...(opts?.resumeSha256 ? { resume_sha256: opts.resumeSha256 } : {}),
    ...(opts?.chainSelection ? { chain_selection: opts.chainSelection } : {}),
    ...(opts?.checkpointDir || opts?.resumeFrom
      ? { data_sha256: sha256(canonicalJson(spec.data)) }
      : {}),
  };
}

/**
 * Validates the written samples and records provenance; the success tail
 * shared by the one-shot driver and the worker paths.
 */
export function finalizeOkFit(
  spec: ResolvedSpec,
  resolved: { command: string },
  io: Pick<FitIo, "outPath" | "recordPath" | "dataFile" | "dataSha256">,
  provenance: Record<string, unknown> | undefined,
  startedAt: string,
  elapsedMs: number,
): FitResult {
  const runtimeRequested = spec.backend.version;
  if (!existsSync(io.outPath)) {
    return {
      status: "error",
      runtimeRequested,
      elapsedMs,
      stage: "write",
      error: "the runtime reported success but wrote no samples file",
    };
  }
  try {
    parseSamples(readFileSync(io.outPath, "utf8"));
  } catch (error) {
    return {
      status: "error",
      runtimeRequested,
      elapsedMs,
      stage: "write",
      error: `samples file did not parse: ${(error as Error).message}`,
    };
  }

  const julia = provenance?.julia_version as string | undefined;
  const reported = provenance?.warnings as string[] | undefined;
  const warnings = reported?.length ? { warnings: reported } : {};
  const record: RunRecord = {
    schema_version: RUN_RECORD_SCHEMA_VERSION,
    spec_hash: spec.specHash,
    seed: spec.seed,
    backend: { id: spec.backend.id, runtime: spec.backend.runtime },
    runtime: { requested: runtimeRequested, actual: julia, path: resolved.command },
    manifest_sha256: provenance?.manifest_sha256 as string | undefined,
    packages: provenance?.packages as Record<string, string> | undefined,
    model_sha256: existsSync(spec.modelPath)
      ? sha256(readFileSync(spec.modelPath, "utf8"))
      : undefined,
    data_sha256: io.dataSha256 ?? sha256(canonicalJson(spec.data)),
    ...(io.dataFile ? { data_file: io.dataFile } : {}),
    samples_file: io.outPath,
    started_at: startedAt,
    elapsed_ms: elapsedMs,
    ...warnings,
  };
  writeFileSync(io.recordPath ?? `${io.outPath}.run.json`, `${JSON.stringify(record, null, 2)}\n`);

  return {
    status: "ok",
    samplesFile: io.outPath,
    runtimeRequested,
    runtimeActual: julia,
    elapsedMs,
    ...warnings,
  };
}

/** The driver's own record on a stdout line; undefined for model output. */
function driverRecord(line: string): Record<string, unknown> | undefined {
  const record = line.startsWith("{") ? lastJsonLine(line) : undefined;
  if (record === undefined) return undefined;
  const ours =
    record.mcmcjs === "chain" || ("julia_version" in record && "manifest_sha256" in record);
  return ours ? record : undefined;
}

function requireCheckpointScope(io: Pick<FitIo, "checkpointScopeSha256">): void {
  if (!/^[0-9a-f]{64}$/.test(io.checkpointScopeSha256 ?? "")) {
    throw new Error("checkpointScopeSha256 is required for checkpoints");
  }
}

/** Counts the draw batches that reach `onDraws`, to compare with what the driver sent. */
function countBatches(onDraws: FitIo["onDraws"]) {
  const received = new Map<number, Set<number>>();
  return {
    onDraws:
      onDraws &&
      ((batch: DrawBatch) => {
        received.set(batch.chain, (received.get(batch.chain) ?? new Set()).add(batch.seq));
        return onDraws(batch);
      }),
    /** Turns an "ok" into an error when a batch of one of these chains is missing. */
    check(result: FitResult, provenance?: Record<string, unknown>, only?: number): FitResult {
      if (!onDraws || result.status !== "ok") return result;
      const sent = Object.entries((provenance?.draw_batches ?? {}) as Record<string, number[]>);
      for (const [name, seqs] of sent) {
        const chain = Number(name);
        const missing = seqs.filter((seq) => !received.get(chain)?.has(seq)).length;
        if (missing === 0 || (only !== undefined && chain !== only)) continue;
        const { runtimeRequested, runtimeActual, elapsedMs } = result;
        const error =
          `chain ${chain}: ${missing} of ${seqs.length} streamed draw batches did not arrive. ` +
          `The samples file is complete: ${result.samplesFile}`;
        return {
          status: "error",
          runtimeRequested,
          runtimeActual,
          elapsedMs,
          stage: "sample",
          error,
        };
      }
      return result;
    },
  };
}

/** Runs the one-shot Julia driver on one request. */
async function spawnDriver(
  spec: ResolvedSpec,
  resolved: { command: string; args: string[] },
  io: Omit<FitIo, "outPath">,
  request: Record<string, unknown>,
): Promise<Awaited<ReturnType<FitRunner>> & { records: Record<string, unknown>[] }> {
  // Read as they arrive, because the captured stdout is cut off when a model prints a lot.
  const records: Record<string, unknown>[] = [];
  let blank = false;
  const onLog = (line: string, stream: "stdout" | "stderr") => {
    if (stream === "stdout") {
      const held = blank;
      blank = line === "";
      const record = driverRecord(line);
      if (record) {
        records.push(record);
        return;
      }
      // The empty line before a record comes from the driver, not from the model.
      if (held) io.onLog?.("", stream);
      if (blank) return;
    }
    io.onLog?.(line, stream);
  };
  const ownTmp = io.tmpDir === undefined;
  const tmp = io.tmpDir ?? makeRequestDir("fit");
  const requestPath = join(tmp, "request.json");
  writeFileSync(requestPath, JSON.stringify(request));
  const args = [
    ...resolved.args,
    "--startup-file=no",
    ...(spec.sampler.parallel === "threads" ? ["--threads=auto"] : []),
    `--project=${io.projectDir}`,
    driverPath(),
    requestPath,
  ];
  try {
    const ended = await io.spawn(resolved.command, args, {
      onProgress: io.onProgress,
      onDraws: io.onDraws,
      onWarmupCheckpoint: io.onWarmupCheckpoint,
      onLog,
      signal: io.signal,
    });
    // A runner that calls no `onLog` still returns what was printed.
    for (const line of records.length === 0 ? ended.stdout.split("\n") : []) {
      const record = driverRecord(line);
      if (record) records.push(record);
    }
    return { ...ended, records };
  } finally {
    if (ownTmp) rmSync(tmp, { recursive: true, force: true });
  }
}

/** The stage and error of a driver process that failed. */
function driverFailure(
  stderr: string,
  code: number,
): Pick<ChainResult, "stage" | "error" | "reason"> {
  const failure = lastJsonLine(stderr);
  return {
    stage: toStage(failure?.stage),
    error:
      (failure?.error as string) ??
      (stderr.trim().split("\n").pop() || `julia exited with code ${code}`),
    ...(failure?.reason === "shared_globals" ? { reason: "shared_globals" } : {}),
  };
}

/** Runs one inference for a resolved spec on a resolved runtime invocation. */
export async function runFit(
  spec: ResolvedSpec,
  resolved: { command: string; args: string[] },
  io: FitIo,
): Promise<FitResult> {
  const startedAt = new Date().toISOString();
  const start = performance.now();
  const runtimeRequested = spec.backend.version;

  if (io.signal?.aborted) {
    return { status: "cancelled", runtimeRequested, elapsedMs: 0 };
  }
  if (io.resumeFrom && !io.resumeSha256) {
    throw new Error("resumeSha256 is required when resuming a checkpoint");
  }
  if (
    io.chainSelection &&
    (!Number.isInteger(io.chainSelection.index) ||
      !Number.isInteger(io.chainSelection.count) ||
      io.chainSelection.count < 1 ||
      io.chainSelection.index < 0 ||
      io.chainSelection.index >= io.chainSelection.count ||
      spec.sampler.chains !== 1 ||
      !io.checkpointDir ||
      io.resumeFrom)
  ) {
    throw new Error("chainSelection requires one checkpointed chain and a valid original index");
  }
  if (io.checkpointDir || io.resumeFrom) requireCheckpointScope(io);

  const request = fitRequest(spec, io.outPath, {
    streamDraws: io.onDraws !== undefined || io.checkpointDir !== undefined,
    drawBatchSize: io.drawBatchSize,
    checkpointDir: io.checkpointDir,
    checkpointScopeSha256: io.checkpointScopeSha256,
    resumeFrom: io.resumeFrom,
    resumeSha256: io.resumeSha256,
    chainSelection: io.chainSelection,
  });
  const batches = countBatches(io.onDraws);
  const { records, stderr, code, cancelled } = await spawnDriver(
    spec,
    resolved,
    { ...io, onDraws: batches.onDraws },
    request,
  );
  const elapsedMs = Math.round(performance.now() - start);

  if (cancelled) {
    return { status: "cancelled", runtimeRequested, elapsedMs };
  }

  if (code !== 0 || !existsSync(io.outPath)) {
    return { status: "error", runtimeRequested, elapsedMs, ...driverFailure(stderr, code) };
  }

  const provenance = records.at(-1);
  const result = finalizeOkFit(spec, resolved, io, provenance, startedAt, elapsedMs);
  return batches.check(result, provenance);
}

/**
 * Continues several chains of one checkpointed NUTS fit in a single Julia process, so the
 * model is loaded and compiled once. Each chain's draws are the same as when `runFit`
 * continues it alone. To keep that true, several chains are refused before sampling, with
 * `reason: "shared_globals"`, when the model file has a global that its code could change:
 * an array, a `Dict`, a `Ref`, or any use of the `global` keyword. A variable without `const`
 * counts when the file also uses `include`, `eval` or `setglobal!`. This also refuses a file
 * that only reads such a global. Not detected are state inside a package, in task-local
 * storage or outside the process, a function that an included file replaces with `global`,
 * an array that `@eval` places into a method, and changes to a constant `Expr`.
 *
 * With `parallel = "threads"` the chains run on Julia's threads, otherwise one after
 * another. Every checkpoint is verified before any chain samples. Later, a chain
 * that fails does not stop the others, and chains that finished before a cancel or a crash
 * stay "ok". The results are in the order of `chains`, and `elapsedMs` is the time of the
 * whole process.
 */
export async function runChains(
  spec: ResolvedSpec,
  resolved: { command: string; args: string[] },
  io: Omit<
    FitIo,
    "outPath" | "recordPath" | "resumeFrom" | "resumeSha256" | "chainSelection" | "checkpointDir"
  > & { checkpointDir: string },
  chains: ChainRun[],
): Promise<ChainResult[]> {
  const startedAt = new Date().toISOString();
  const start = performance.now();
  const runtimeRequested = spec.backend.version;

  requireCheckpointScope(io);
  if (chains.length === 0 || new Set(chains.map((run) => run.chain)).size !== chains.length) {
    throw new Error("runChains requires at least one chain, each listed once");
  }
  if (new Set(chains.map((run) => resolve(run.outPath))).size !== chains.length) {
    throw new Error("runChains requires a different outPath for each chain");
  }
  for (const { chain, resumeFrom, resumeSha256, chainCount } of chains) {
    if (!Number.isInteger(chain) || chain < 0) throw new Error(`invalid chain index: ${chain}`);
    if ((resumeFrom === undefined) === (chainCount === undefined)) {
      throw new Error(`chain ${chain} requires either resumeFrom or chainCount`);
    }
    if (resumeFrom !== undefined && !resumeSha256) {
      throw new Error(`chain ${chain}: resumeSha256 is required when resuming a checkpoint`);
    }
    if (chainCount !== undefined && !(Number.isInteger(chainCount) && chain < chainCount)) {
      throw new Error(`chain ${chain} requires a chainCount above its index`);
    }
  }
  if (io.signal?.aborted) {
    return chains.map(({ chain }) => ({
      chain,
      status: "cancelled",
      runtimeRequested,
      elapsedMs: 0,
    }));
  }

  const specs = chains.map((run) => ({
    ...spec,
    sampler: { ...spec.sampler, chains: 1, draws: run.draws ?? spec.sampler.draws },
  }));
  const { out: _, ...shared } = fitRequest(spec, "", {
    streamDraws: true,
    drawBatchSize: io.drawBatchSize,
    checkpointDir: io.checkpointDir,
    checkpointScopeSha256: io.checkpointScopeSha256,
  });
  const batches = countBatches(io.onDraws);
  const counted = { ...io, onDraws: batches.onDraws };
  const { records, stderr, code, cancelled } = await spawnDriver(spec, resolved, counted, {
    ...shared,
    chains: chains.map((run, i) => ({
      chain: run.chain,
      out: run.outPath,
      sampler: specs[i]?.sampler,
      ...(run.resumeFrom
        ? { resume_from: run.resumeFrom, resume_sha256: run.resumeSha256 }
        : { chain_selection: { index: run.chain, count: run.chainCount } }),
    })),
  });
  const elapsedMs = Math.round(performance.now() - start);

  const ended = new Map<number, Record<string, unknown>>();
  for (const record of records) ended.set(Number(record.chain), record);
  return chains.map((run, i): ChainResult => {
    const { chain, outPath } = run;
    const record = ended.get(chain);
    if (record?.ok) {
      const provenance = record.provenance as Record<string, unknown>;
      const fit = { outPath, dataFile: io.dataFile, dataSha256: io.dataSha256 };
      const own = specs[i] ?? spec;
      const result = finalizeOkFit(own, resolved, fit, provenance, startedAt, elapsedMs);
      return { chain, ...batches.check(result, provenance, chain) };
    }
    if (record) {
      const failure = { stage: toStage(record.stage), error: String(record.error) };
      return { chain, status: "error", runtimeRequested, elapsedMs, ...failure };
    }
    if (cancelled) return { chain, status: "cancelled", runtimeRequested, elapsedMs };
    return { chain, status: "error", runtimeRequested, elapsedMs, ...driverFailure(stderr, code) };
  });
}
