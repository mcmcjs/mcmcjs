import { createHash, randomInt } from "node:crypto";
import {
  appendFileSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { basename, dirname, extname, join, relative, resolve, sep } from "node:path";
import {
  appendLedgerEntry,
  canonicalJson,
  computeRunKey,
  ensureStore,
  hashSpec,
  type LedgerDiagnostics,
  type LedgerEntry,
  latestOkEntry,
  makeRunId,
  missingDataRefusal,
  missingVariables,
  parseSamples,
  parseSpec,
  type ResolvedSpec,
  readLedger,
  resolveData,
  runDir,
  type Spec,
  SpecSchema,
  serializeSpecToml,
  storeDirFor,
  updateLedgerEntry,
} from "@mcmcjs/core";
import { createFitRunner, type DrawBatch, type EngineContext } from "@mcmcjs/engine";
import {
  ensureProject,
  managedProjectDir,
  type PackagePins,
  resolveJulia,
  runFitAuto,
  validatePins,
  validateVersionString,
} from "@mcmcjs/julia";
import { resolveCmdStan, runFit as runStanFit } from "@mcmcjs/stan";
import type { Command } from "commander";
import pc from "picocolors";
import { ZodError } from "zod";
import { pickModel } from "./browse";
import { convertGraph } from "./convert";
import { buildDiagnosticsReport, type DiagnosticsReport, formatReportHuman } from "./diagnose";
import { backendLabel, entryHelp, formatFitResult, formatWarnings } from "./fit";
import { installRunner } from "./julia";
import { parseFloatOption, parseIntOption } from "./options";
import { rendererFor } from "./progress";
import { openInBrowser, resolveAppUrl, stageReport } from "./report";
import { readRecord } from "./show";
import { timeAgo } from "./store-cli";

const INSTALL_TIMEOUT_MS = 30 * 60_000;
const MAX_SEED = 2_147_483_647;

/**
 * An NDJSON draw sink: truncates `path` on creation, then appends one batch per
 * line. Sampling must not depend on it, so a write failure degrades to a single
 * warning and silences the sink rather than throwing into the fit.
 */
export function makeDrawsSink(path: string): (batch: DrawBatch) => void {
  let live = true;
  try {
    writeFileSync(path, "");
  } catch (error) {
    live = false;
    process.stderr.write(`warning: cannot write draws to ${path}: ${(error as Error).message}\n`);
  }
  return (batch) => {
    if (!live) return;
    try {
      appendFileSync(path, `${JSON.stringify(batch)}\n`);
    } catch (error) {
      live = false;
      process.stderr.write(
        `warning: stopped writing draws to ${path}: ${(error as Error).message}\n`,
      );
    }
  };
}

/** Guess the PPL from the model source; undefined when neither marker is found. */
export function detectBackend(source: string): "turing" | "juliabugs" | undefined {
  if (/\bJuliaBUGS\b/.test(source)) return "juliabugs";
  if (/@model\b|\busing Turing\b/.test(source)) return "turing";
  return undefined;
}

type InputKind = "spec" | "model" | "graph" | "example";

function classifyInput(path: string): InputKind {
  if (existsSync(path) && statSync(path).isDirectory()) {
    if (existsSync(join(path, "model.bugs"))) return "example";
    throw new Error(
      `${path} is a directory without a model.bugs; a BUGS example folder holds model.bugs, data.json, and inits.json`,
    );
  }
  const ext = extname(path).toLowerCase();
  if (ext === ".toml") return "spec";
  if (ext === ".jl" || ext === ".stan" || ext === ".bugs") return "model";
  if (ext === ".json") {
    let doc: unknown;
    try {
      doc = JSON.parse(readFileSync(path, "utf8"));
    } catch (err) {
      throw new Error(`invalid JSON in ${path}: ${err instanceof Error ? err.message : err}`);
    }
    if (doc && typeof doc === "object" && ("elements" in doc || "graphJSON" in doc)) {
      return "graph";
    }
    return "spec";
  }
  throw new Error(
    `unsupported input (expected a .toml/.json spec, .jl/.stan/.bugs model, graph, or BUGS example folder): ${path}`,
  );
}

export interface RunCliOptions {
  data?: string;
  out?: string;
  streamOut?: string;
  draws?: number;
  warmup?: number;
  chains?: number;
  seed?: number;
  adaptDelta?: number;
  maxDepth?: number;
  prior?: boolean;
  algorithm?: string;
  thin?: number;
  adtype?: string;
  parallel?: string;
  backend?: string;
  entry?: string;
  evaluationMode?: string;
  monitor?: string[];
  inits?: string;
  timeout?: number;
  refit?: boolean;
  report?: boolean;
  store?: string;
  daemon?: boolean;
  package?: string[];
  verbose?: boolean;
  juliaVersion?: string;
  json?: boolean;
}

/** Parses repeated `name=version` flags into a pins record, or undefined when none. */
export function parsePackagePins(flags: string[] | undefined): PackagePins | undefined {
  if (!flags || flags.length === 0) return undefined;
  const pins: PackagePins = {};
  for (const flag of flags) {
    const at = flag.indexOf("=");
    if (at <= 0 || at === flag.length - 1) {
      throw new Error(`--package expects name=version, got "${flag}"`);
    }
    const name = flag.slice(0, at).trim();
    const version = flag.slice(at + 1).trim();
    validateVersionString(name, version);
    pins[name] = version;
  }
  return pins;
}

/** Merges flag pins over any spec pins (flags win); undefined when the result is empty. */
export function mergePins(
  specPins: PackagePins | undefined,
  flagPins: PackagePins | undefined,
): PackagePins | undefined {
  const merged = { ...specPins, ...flagPins };
  return Object.keys(merged).length > 0 ? merged : undefined;
}

function validated(spec: Record<string, unknown>): Spec {
  try {
    return SpecSchema.parse(spec);
  } catch (error) {
    if (error instanceof ZodError) {
      const detail = error.issues
        .map((i) => `${i.path.join(".") || "(root)"}: ${i.message}`)
        .join("; ");
      throw new Error(`invalid run settings: ${detail}`);
    }
    throw error;
  }
}

/** Layers CLI flags over a spec; flags always win. */
function applyOverrides(spec: Spec, opts: RunCliOptions): Spec {
  // Switching to a backend on another runtime invalidates the spec's runtime
  // and version, so they re-derive from the new backend's defaults.
  const crossesRuntime =
    opts.backend !== undefined && (opts.backend === "stan") !== (spec.backend.id === "stan");
  return validated({
    ...spec,
    ...(opts.seed !== undefined ? { seed: opts.seed } : {}),
    backend: {
      ...spec.backend,
      ...(opts.backend ? { id: opts.backend } : {}),
      ...(crossesRuntime ? { runtime: undefined, version: undefined } : {}),
    },
    model: {
      ...spec.model,
      ...(opts.entry ? { entry: opts.entry } : {}),
      ...(opts.evaluationMode ? { evaluation_mode: opts.evaluationMode } : {}),
      ...(opts.monitor?.length ? { monitor: opts.monitor } : {}),
    },
    sampler: {
      ...spec.sampler,
      ...(opts.algorithm ? { algorithm: opts.algorithm } : {}),
      ...(opts.prior ? { algorithm: "Prior" } : {}),
      ...(opts.thin !== undefined ? { thin: opts.thin } : {}),
      ...(opts.adtype ? { adtype: opts.adtype } : {}),
      ...(opts.parallel ? { parallel: opts.parallel } : {}),
      ...(opts.draws !== undefined ? { draws: opts.draws } : {}),
      ...(opts.warmup !== undefined ? { warmup: opts.warmup } : {}),
      ...(opts.chains !== undefined ? { chains: opts.chains } : {}),
      ...(opts.adaptDelta !== undefined ? { adapt_delta: opts.adaptDelta } : {}),
      ...(opts.maxDepth !== undefined ? { max_depth: opts.maxDepth } : {}),
    },
  });
}

/** The effective data-file reference: a --data override wins over a spec's data_file. */
function dataFileFor(opts: RunCliOptions, specDataFile?: string): string | undefined {
  return opts.data ? resolve(opts.data) : specDataFile;
}

/**
 * Named starting values from a JSON object. An entry holding a null anywhere is
 * left out: the store keeps the spec as TOML, which has no null, and a partly
 * missing array starts from the prior just as well as no array at all.
 */
export function readInits(path: string): { params: Record<string, unknown>; dropped: string[] } {
  let doc: unknown;
  try {
    doc = JSON.parse(readFileSync(path, "utf8"));
  } catch (err) {
    throw new Error(`invalid JSON in ${path}: ${err instanceof Error ? err.message : err}`);
  }
  if (!doc || typeof doc !== "object" || Array.isArray(doc)) {
    throw new Error(`${path} must hold a JSON object of starting values by variable name`);
  }
  const hasNull = (v: unknown): boolean =>
    v === null || (Array.isArray(v) && v.some((x) => hasNull(x)));
  const params: Record<string, unknown> = {};
  const dropped: string[] = [];
  for (const [name, value] of Object.entries(doc)) {
    if (hasNull(value)) dropped.push(name);
    else params[name] = value;
  }
  return { params, dropped };
}

/** Base names of the quantities a BUGS example published summaries for, from its reference.json. */
export function publishedQuantities(path: string): string[] {
  if (!existsSync(path)) return [];
  const doc = JSON.parse(readFileSync(path, "utf8")) as Record<string, unknown>;
  return [...new Set(Object.keys(doc).map((k) => k.split("[")[0] ?? k))];
}

/** A sibling data file conventionally paired with a bare model, when one exists. */
export function autoDetectDataFile(modelPath: string): string | undefined {
  const dir = dirname(modelPath);
  const base = basename(modelPath, extname(modelPath));
  for (const name of [`${base}.csv`, "data.csv", "data.json"]) {
    const candidate = join(dir, name);
    if (existsSync(candidate)) return candidate;
  }
  return undefined;
}

export interface RunConfig {
  spec: Spec;
  /** Absolute path to the model file that will run. */
  modelPath: string;
  /** The juliaup channel the fit runs on. */
  channel: string;
  /** Absolute path to a referenced data file, when the data is not inline. */
  dataFile?: string;
  specSource: "input" | "sibling" | "defaults";
  notes: string[];
  /**
   * A path whose directory anchors the run store, when the model's own directory
   * should not: a BUGS example folder may sit inside a read-only artifact.
   */
  storeAnchor?: string;
}

/**
 * Resolves what to run: defaults, then an optional spec file (the input itself
 * or a sibling `<model>.toml` the user authored), then flags. Never scaffolds.
 */
export function buildRunConfig(inputPath: string, opts: RunCliOptions): RunConfig {
  const config = buildRunConfigWithoutInits(inputPath, opts);
  if (!opts.inits) return config;
  const { params, dropped } = readInits(resolve(opts.inits));
  const notes = [
    ...config.notes,
    `starting from the values in ${displayPath(resolve(opts.inits))}`,
  ];
  if (dropped.length > 0) {
    notes.push(`${dropped.join(", ")} left out of the starting values: they hold missing entries`);
  }
  const spec = validated({
    ...config.spec,
    sampler: { ...config.spec.sampler, initial_params: params },
  });
  return { ...config, spec, notes };
}

/**
 * A folder holding a BUGS example as the JuliaBUGS repository keeps them:
 * `model.bugs`, and beside it `data.json`, `inits.json`, and `reference.json`
 * where the example has them. The published initial values start the chains
 * unless --inits says otherwise, and the run stores the parameters plus the
 * quantities the example published summaries for unless --monitor says otherwise.
 */
function fromExampleFolder(dir: string, opts: RunCliOptions): RunConfig {
  if (opts.backend && opts.backend !== "juliabugs") {
    throw new Error(`a BUGS example runs on the juliabugs backend, not --backend ${opts.backend}`);
  }
  const modelPath = join(dir, "model.bugs");
  const notes = [`running the BUGS example in ${displayPath(dir)}`];
  const monitor = opts.monitor?.length
    ? opts.monitor
    : publishedQuantities(join(dir, "reference.json"));
  if (!opts.monitor?.length) {
    notes.push(
      monitor.length > 0
        ? `storing the parameters and the published quantities ${monitor.join(", ")} (pass --monitor to change)`
        : "storing the parameters alone (pass --monitor to keep derived quantities)",
    );
  }
  const sampler: Record<string, unknown> = {
    algorithm: opts.prior ? "Prior" : (opts.algorithm ?? "NUTS"),
    ...(opts.thin !== undefined ? { thin: opts.thin } : {}),
    ...(opts.adtype ? { adtype: opts.adtype } : {}),
    ...(opts.parallel ? { parallel: opts.parallel } : {}),
    draws: opts.draws ?? 1000,
    warmup: opts.warmup ?? 1000,
    chains: opts.chains ?? 4,
    ...(opts.adaptDelta !== undefined ? { adapt_delta: opts.adaptDelta } : {}),
    ...(opts.maxDepth !== undefined ? { max_depth: opts.maxDepth } : {}),
  };
  const initsPath = join(dir, "inits.json");
  if (!opts.inits && !opts.prior && existsSync(initsPath)) {
    const { params, dropped } = readInits(initsPath);
    if (Object.keys(params).length > 0) sampler.initial_params = params;
    notes.push("starting from the example's published initial values (pass --inits to override)");
    if (dropped.length > 0) {
      notes.push(
        `${dropped.join(", ")} left out of the starting values: they hold missing entries`,
      );
    }
  }
  const spec = validated({
    schema_version: "0",
    seed: opts.seed ?? randomInt(0, MAX_SEED),
    backend: { id: "juliabugs" },
    model: {
      kind: "file",
      path: "./model.bugs",
      monitor,
      ...(opts.evaluationMode ? { evaluation_mode: opts.evaluationMode } : {}),
    },
    sampler,
  });
  let dataFile = dataFileFor(opts);
  if (!dataFile && existsSync(join(dir, "data.json"))) {
    dataFile = join(dir, "data.json");
    notes.push("using the example's data.json (pass --data to override)");
  }
  return {
    spec,
    modelPath,
    channel: opts.juliaVersion ?? spec.backend.version,
    dataFile,
    specSource: "defaults",
    notes,
    storeAnchor: join(process.cwd(), "run"),
  };
}

function buildRunConfigWithoutInits(inputPath: string, opts: RunCliOptions): RunConfig {
  const kind = classifyInput(inputPath);
  const notes: string[] = [];

  if (kind === "example") return fromExampleFolder(resolve(inputPath), opts);

  if (kind === "graph") {
    for (const flag of ["data", "backend", "entry"] as const) {
      if (opts[flag] !== undefined) {
        throw new Error(`--${flag} does not apply to a graph; it carries its own data and model`);
      }
    }
    const specPath = `${inputPath.replace(/\.json$/i, "")}.toml`;
    if (!existsSync(specPath)) {
      const result = convertGraph(inputPath, undefined, opts.seed ?? randomInt(0, MAX_SEED), {
        draws: opts.draws ?? 1000,
        warmup: opts.warmup ?? 1000,
        chains: opts.chains ?? 4,
      });
      notes.push(`converted ${basename(inputPath)} -> ${result.modelPath}`);
      notes.push(`wrote ${result.specPath}`);
    } else {
      notes.push(`using settings from ${specPath}; flags override`);
    }
    const config = fromSpecFile(specPath, opts);
    return { ...config, notes: [...notes, ...config.notes] };
  }

  if (kind === "spec") return fromSpecFile(inputPath, opts);

  const modelPath = resolve(inputPath);
  const sibling = join(dirname(modelPath), `${basename(modelPath, extname(modelPath))}.toml`);
  if (existsSync(sibling)) {
    const config = fromSpecFile(sibling, opts);
    // The model named on the command line wins over the spec's model.path, and
    // its language wins over the spec's backend: a .stan model next to a spec
    // authored for a Julia backend runs on the stan backend (and vice versa the
    // spec's Julia backend applies only to a .jl model), with the runtime and
    // version re-derived for the new backend.
    const stanModel = extname(modelPath).toLowerCase() === ".stan";
    const stanSpec = config.spec.backend.id === "stan";
    const crossesRuntime = stanModel !== stanSpec;
    const notes = [`using settings from ${sibling}; flags override`];
    let backend = config.spec.backend;
    if (crossesRuntime) {
      if (!stanModel) {
        throw new Error(
          `${basename(sibling)} declares the stan backend, but ${basename(modelPath)} is not a .stan model`,
        );
      }
      backend = { ...backend, id: "stan", runtime: undefined, version: undefined } as never;
      notes.push(
        `running the .stan model on the stan backend (the spec declares ${config.spec.backend.id})`,
      );
    }
    const spec = validated({
      ...config.spec,
      backend,
      model: { ...config.spec.model, path: `./${basename(modelPath)}` },
    });
    return {
      spec,
      modelPath,
      channel: crossesRuntime ? spec.backend.version : config.channel,
      dataFile: config.dataFile,
      specSource: "sibling",
      notes,
    };
  }

  const source = readFileSync(modelPath, "utf8");
  const isStanFile = extname(modelPath).toLowerCase() === ".stan";
  const isBugsFile = extname(modelPath).toLowerCase() === ".bugs";
  if (isStanFile && opts.backend && opts.backend !== "stan") {
    throw new Error(`a .stan model runs on the stan backend, not --backend ${opts.backend}`);
  }
  if (isBugsFile && opts.backend && opts.backend !== "juliabugs") {
    throw new Error(`a .bugs program runs on the juliabugs backend, not --backend ${opts.backend}`);
  }
  if (!isStanFile && opts.backend === "stan") {
    throw new Error("--backend stan expects a .stan model file");
  }
  const backend = isStanFile
    ? "stan"
    : isBugsFile
      ? "juliabugs"
      : (opts.backend ?? detectBackend(source));
  if (!backend) {
    throw new Error(
      `could not detect the backend from ${inputPath}; pass --backend turing|juliabugs`,
    );
  }
  const spec = validated({
    schema_version: "0",
    seed: opts.seed ?? randomInt(0, MAX_SEED),
    backend: { id: backend },
    model: {
      kind: "file",
      path: `./${basename(modelPath)}`,
      ...(opts.entry ? { entry: opts.entry } : {}),
      ...(opts.evaluationMode ? { evaluation_mode: opts.evaluationMode } : {}),
      ...(opts.monitor?.length ? { monitor: opts.monitor } : {}),
    },
    sampler: {
      algorithm: opts.prior ? "Prior" : (opts.algorithm ?? "NUTS"),
      ...(opts.thin !== undefined ? { thin: opts.thin } : {}),
      ...(opts.adtype ? { adtype: opts.adtype } : {}),
      ...(opts.parallel ? { parallel: opts.parallel } : {}),
      draws: opts.draws ?? 1000,
      warmup: opts.warmup ?? 1000,
      chains: opts.chains ?? 4,
      ...(opts.adaptDelta !== undefined ? { adapt_delta: opts.adaptDelta } : {}),
      ...(opts.maxDepth !== undefined ? { max_depth: opts.maxDepth } : {}),
    },
  });
  // With no spec and no --data, fall back to a sibling data file (e.g. data.csv
  // next to the model) so the bare `mcmc run model.jl` works; --data still wins.
  let dataFile = dataFileFor(opts);
  if (!dataFile) {
    const detected = autoDetectDataFile(modelPath);
    if (detected) {
      dataFile = detected;
      notes.push(`using data from ${displayPath(detected)} (pass --data to override)`);
    }
  }
  return {
    spec,
    modelPath,
    channel: opts.juliaVersion ?? spec.backend.version,
    dataFile,
    specSource: "defaults",
    notes,
  };
}

function fromSpecFile(specPath: string, opts: RunCliOptions): RunConfig {
  const parsed = parseSpec(specPath);
  const spec = applyOverrides(parsed, opts);
  return {
    spec,
    modelPath: parsed.modelPath,
    channel: opts.juliaVersion ?? spec.backend.version,
    dataFile: dataFileFor(opts, parsed.dataFilePath),
    specSource: "input",
    notes: [],
  };
}

function sha256(text: string): string {
  return createHash("sha256").update(text).digest("hex");
}

function finiteOrNull(values: number[], pick: (vs: number[]) => number): number | null {
  const finite = values.filter((v) => Number.isFinite(v));
  return finite.length > 0 ? pick(finite) : null;
}

/** Condenses a diagnostics report into the summary cached in the ledger. */
export function diagnosticsSummary(report: DiagnosticsReport): LedgerDiagnostics {
  return {
    converged: report.converged,
    rhat_max: finiteOrNull(
      report.variables.map((v) => v.rhat),
      (vs) => Math.max(...vs),
    ),
    ess_bulk_min: finiteOrNull(
      report.variables.map((v) => v.essBulk),
      (vs) => Math.min(...vs),
    ),
    ess_tail_min: finiteOrNull(
      report.variables.map((v) => v.essTail),
      (vs) => Math.min(...vs),
    ),
    divergences: report.divergences,
  };
}

/** The spec frozen into the run dir: effective channel, model path pointing at the snapshot. */
export function frozenSpecFor(
  spec: Spec,
  channel: string,
  modelFileName: string,
  dataFile?: string,
): Spec {
  const frozen: Spec = {
    ...spec,
    backend: { ...spec.backend, version: channel },
    model: { ...spec.model, path: `./${modelFileName}` },
  };
  // A referenced data file is recorded by path, not inlined into the frozen spec.
  if (dataFile) return { ...frozen, data: {}, data_file: dataFile };
  return frozen;
}

/**
 * Whether a prior same-key run can be reused. A seed is "pinned" when it was
 * given explicitly (--seed or any spec file); a pinned seed must match.
 */
export function canReuse(
  prior: LedgerEntry | undefined,
  seed: number,
  seedPinned: boolean,
): boolean {
  if (!prior) return false;
  return !seedPinned || prior.seed === seed;
}

export interface RunInputs {
  model_sha256: string;
  data_sha256: string;
  sampler: LedgerEntry["sampler"];
  channel: string;
  seed: number;
}

/** What changed versus a previous run of the same model, for the refit message. */
export function refitReasons(prev: LedgerEntry, next: RunInputs, seedPinned: boolean): string[] {
  const reasons: string[] = [];
  if (prev.model_sha256 !== next.model_sha256) reasons.push("the model changed");
  if (prev.data_sha256 !== next.data_sha256) reasons.push("the data changed");
  for (const field of ["draws", "warmup", "chains", "adapt_delta"] as const) {
    if (prev.sampler[field] !== next.sampler[field]) {
      reasons.push(`${field} ${prev.sampler[field]} -> ${next.sampler[field]}`);
    }
  }
  if (prev.sampler.max_depth !== next.sampler.max_depth) {
    reasons.push(
      `max_depth ${prev.sampler.max_depth ?? "default"} -> ${next.sampler.max_depth ?? "default"}`,
    );
  }
  if (prev.backend.version !== next.channel) {
    reasons.push(`runtime ${prev.backend.version} -> ${next.channel}`);
  }
  if (seedPinned && prev.seed !== next.seed) reasons.push(`seed ${prev.seed} -> ${next.seed}`);
  return reasons;
}

/** The key a run is stored under: a later run with the same key reuses it instead of sampling. */
export function runKeyFor(
  spec: Spec,
  inputs: RunInputs,
  pins: Record<string, string> | undefined,
): string {
  return computeRunKey({
    backend: { id: spec.backend.id, version: inputs.channel },
    model_sha256: inputs.model_sha256,
    entry: spec.model.entry,
    evaluation_mode: spec.model.evaluation_mode,
    monitor: spec.model.monitor,
    sampler: spec.sampler,
    data_sha256: inputs.data_sha256,
    packages: pins,
  });
}

function fitBanner(config: RunConfig, runtimeLabel: string): string {
  const s = config.spec.sampler;
  const backend = backendLabel(config.spec.backend.id);
  const warmup = s.algorithm === "Prior" ? "" : ` + ${s.warmup} warmup`;
  return `Fitting ${basename(config.modelPath)} with ${backend} (${s.algorithm}, ${s.chains} chains x ${s.draws} draws${warmup}, seed ${config.spec.seed}) on ${runtimeLabel}...`;
}

function displayPath(path: string): string {
  const rel = relative(process.cwd(), path);
  return rel === "" ? "." : rel.startsWith("..") ? path : rel;
}

export function registerRun(program: Command, ctx: EngineContext): void {
  program
    .command("run")
    .summary("full workflow: fit, diagnose, record a run")
    .helpGroup("Run inference:")
    .argument(
      "[input]",
      "model file (.jl/.stan/.bugs), spec file (.toml/.json), DoodleBUGS graph (.json), or BUGS example folder; omit to pick one",
    )
    .description("Run the whole workflow: fit, diagnose, and record the run in the project store")
    .option("--data <file>", "data file (.json object or .csv columns)")
    .option("-o, --out <file>", "also export the samples file to this path")
    .option(
      "--stream-out <file>",
      "stream sampled draws as NDJSON (one batch per line) to a file, or to stdout with -",
    )
    .option("--draws <n>", "posterior draws (default 1000)", parseIntOption)
    .option("--warmup <n>", "warmup iterations (default 1000)", parseIntOption)
    .option("--chains <n>", "number of chains (default 4)", parseIntOption)
    .option("--adapt-delta <x>", "NUTS target acceptance rate (default 0.8)", parseFloatOption)
    .option("--max-depth <n>", "NUTS tree depth limit (default 10)", parseIntOption)
    .option("--prior", "draw from the prior instead of running MCMC (no warmup)")
    .option(
      "--algorithm <name>",
      "sampler: NUTS | HMC | HMCDA | MH | ESS | SMC | PG | Slice | Gibbs | External | Prior (default NUTS)",
    )
    .option("--thin <n>", "keep every thin-th draw", parseIntOption)
    .option(
      "--adtype <name>",
      "AD backend for gradient samplers: forwarddiff | reversediff | mooncake",
    )
    .option(
      "--parallel <mode>",
      "chain execution: serial | threads | distributed (distributed is Turing-only)",
    )
    .option("--seed <n>", "random seed (default: drawn fresh and recorded)", parseIntOption)
    .option("--backend <id>", "backend (default: detected from the model)")
    .option("--entry <name>", "model entry function for Julia backends (default build_model)")
    .option(
      "--evaluation-mode <mode>",
      "JuliaBUGS log-density evaluation: graph | generated | marginalized (default: the model file's own choice)",
    )
    .option(
      "--monitor <name>",
      "JuliaBUGS deterministic quantity to store with the parameters (repeatable; default: all of them)",
      (value, prev: string[]) => [...prev, value],
      [] as string[],
    )
    .option(
      "--inits <file>",
      "JSON object of starting values by variable name, used by every chain",
    )
    .option("--timeout <minutes>", "give up on a fit after this long (default 30)", parseIntOption)
    .option("--refit", "fit even when nothing changed since the last run")
    .option("--report", "open the finished run in the report web app (or set MCMC_REPORT_OPEN=1)")
    .option(
      "--daemon",
      "fit through a persistent Julia worker (Julia backends; or set MCMC_DAEMON=1)",
    )
    .option("--verbose", "show the full raw install/precompile output, not a collapsed spinner")
    .option(
      "--package <name=version>",
      "pin a managed package version (repeatable, e.g. --package Turing=0.45)",
      (value, prev: string[]) => [...prev, value],
      [],
    )
    .option("--store <dir>", "run store directory (default: nearest .mcmc, or beside the model)")
    .option("--julia-version <channel>", "Julia version/channel to run (overrides the spec)")
    .option("--json", "print results as JSON")
    .addHelpText(
      "after",
      "\nExit codes: 0 = converged, 1 = error, 2 = ran but not converged." +
        "\nArtifacts go to the hidden .mcmc/ store; inspect with `mcmc runs` and `mcmc show`," +
        "\nmaterialize files with `mcmc export`. Settings come from flags (always honored)" +
        "\nover an optional spec file. An unchanged model+data+settings reuses the last run.",
    )
    .action(async (input: string | undefined, opts: RunCliOptions) => {
      // `--stream-out -` reserves stdout for the draw stream, so human output
      // (status lines, the report) goes to stderr and --json (which also owns
      // stdout) is rejected.
      const streamToStdout = opts.streamOut === "-";
      if (streamToStdout && opts.json) {
        throw new Error(
          "--stream-out - writes the draw stream to stdout, which conflicts with --json; use a file path for --stream-out, or drop --json",
        );
      }
      const humanOut = streamToStdout ? process.stderr : process.stdout;
      const say = (line: string) => {
        if (!opts.json) humanOut.write(`${line}\n`);
      };
      // With no input named, offer the project's models rather than failing.
      const target = input ?? (opts.json ? undefined : await pickModel());
      if (!target) {
        throw new Error(
          "no model given; pass a model file, spec, or graph (see `mcmc run --help`)",
        );
      }
      const inputPath = resolve(target);
      const config = buildRunConfig(inputPath, opts);
      if (opts.streamOut && config.spec.sampler.parallel === "distributed") {
        throw new Error(
          "--stream-out is unavailable for distributed chains; use serial or threaded chains",
        );
      }
      for (const note of config.notes) say(note);

      // Fail clearly on a missing data file (a --data typo or a stale data_file)
      // rather than letting the loader throw a raw ENOENT mid-run.
      if (config.dataFile && !existsSync(config.dataFile)) {
        throw new Error(`data file not found: ${displayPath(config.dataFile)}`);
      }

      // Flag pins win over spec pins; the effective pins are recorded in the run.
      const pins = mergePins(config.spec.backend.packages, parsePackagePins(opts.package));
      validatePins(pins); // fail fast on a bad spec/flag pin
      if (pins) config.spec.backend.packages = pins;
      else delete config.spec.backend.packages;

      const isStan = config.spec.backend.id === "stan";
      if (isStan) {
        for (const [set, flag] of [
          [opts.daemon, "--daemon"],
          [opts.juliaVersion, "--julia-version"],
          [pins, "--package"],
        ] as const) {
          if (set) throw new Error(`${flag} does not apply to a Stan model`);
        }
      }

      // A referenced data file is loaded for the fit but recorded by path + hash,
      // not inlined into the spec or the store.
      const resolvedData = resolveData(config.spec.data, config.dataFile);
      config.spec.data = resolvedData.data;
      // The engines refuse this too, but saying it here keeps a runtime from
      // being started and a model compiled for a run that cannot proceed.
      const refusal = missingDataRefusal(config.spec.backend.id, resolvedData.data);
      if (refusal) throw new Error(refusal);

      const storeDir = storeDirFor(
        config.storeAnchor ?? config.modelPath,
        opts.store ?? process.env.MCMC_STORE,
      );
      ensureStore(storeDir);

      const modelSource = readFileSync(config.modelPath, "utf8");
      const inputs: RunInputs = {
        model_sha256: sha256(modelSource),
        data_sha256: resolvedData.dataSha256 ?? sha256(canonicalJson(config.spec.data)),
        sampler: config.spec.sampler,
        channel: config.channel,
        seed: config.spec.seed,
      };
      const runKey = runKeyFor(config.spec, inputs, pins);
      const seedPinned = opts.seed !== undefined || config.specSource !== "defaults";
      const modelRel = relative(dirname(storeDir), config.modelPath).split(sep).join("/");

      const finish = async (
        report: DiagnosticsReport,
        runId: string,
        cached: boolean,
        fit: unknown,
        spec: Spec,
      ): Promise<void> => {
        const dir = runDir(storeDir, runId);
        if (opts.out) {
          try {
            copyFileSync(join(dir, "samples.json"), resolve(opts.out));
            say(`exported samples to ${opts.out}`);
          } catch (error) {
            process.stderr.write(
              `warning: could not export samples to ${opts.out}: ${(error as Error).message}\n`,
            );
          }
        }
        const warnings = readRecord(dir)?.warnings;
        if (opts.json) {
          const run = { id: runId, dir, cached, ...(warnings ? { warnings } : {}) };
          const payload = { run, spec, fit: fit ?? null, report };
          process.stdout.write(`${JSON.stringify(payload, null, 2)}\n`);
        } else {
          humanOut.write(formatReportHuman(report));
          say("");
          if (opts.report ?? process.env.MCMC_REPORT_OPEN === "1") {
            try {
              const url = await stageReport(storeDir, runId, resolveAppUrl());
              openInBrowser(url);
              // The link is long and the browser already has it; `mcmc report
              // --no-open` prints it for anyone who needs to paste it.
              say(`${pc.dim("view:")} opening the report in your browser`);
            } catch (error) {
              process.stderr.write(
                `warning: could not open the report: ${(error as Error).message}\n`,
              );
            }
          } else {
            // The command, not a 200-character URL: the link only works while
            // the store server is up, and `mcmc report` is what brings it up.
            say(`${pc.dim("view:")} mcmc report`);
          }
        }
        process.stderr.write(formatWarnings(warnings));
        process.exitCode = report.converged ? 0 : 2;
      };

      const ledger = readLedger(storeDir);
      if (!opts.refit) {
        const prior = latestOkEntry(ledger, runKey);
        if (canReuse(prior, config.spec.seed, seedPinned) && prior) {
          const samplesPath = join(runDir(storeDir, prior.id), "samples.json");
          if (existsSync(samplesPath)) {
            say(
              `unchanged since run ${prior.id} (${timeAgo(prior.started_at)}); reusing (--refit to force)`,
            );
            if (opts.streamOut) {
              say("--stream-out is skipped on a reused run; pass --refit to stream fresh draws");
            }
            say("");
            await finish(
              buildDiagnosticsReport(parseSamples(readFileSync(samplesPath, "utf8"))),
              prior.id,
              true,
              null,
              { ...config.spec, seed: prior.seed },
            );
            return;
          }
        }
      }

      const previous = [...ledger.runs]
        .reverse()
        .find((e) => e.status === "ok" && e.model_path === modelRel);
      if (previous) {
        const reasons = refitReasons(previous, inputs, seedPinned);
        if (reasons.length > 0) say(`refitting: ${reasons.join(", ")} since run ${previous.id}`);
      }

      // Like the juliaup resolution below, CmdStan resolves after the reuse
      // check so replaying a cached run never needs the toolchain.
      const stan = isStan ? resolveCmdStan(config.channel) : undefined;
      let resolved: Awaited<ReturnType<typeof resolveJulia>> | undefined;
      let projectDir: string | undefined;
      if (!stan) {
        resolved = await resolveJulia(config.channel, ctx.run);
        projectDir = managedProjectDir(resolved.version, pins);
        await ensureProject(
          resolved.command,
          installRunner({
            label: "preparing the Julia environment",
            timeoutMs: INSTALL_TIMEOUT_MS,
            json: opts.json,
            verbose: opts.verbose,
          }),
          projectDir,
          pins,
          { version: resolved.version },
        );
      }

      const runtimeName = stan ? "CmdStan" : "Julia";
      say(
        fitBanner(
          config,
          stan
            ? `CmdStan ${stan.version}`
            : `Julia ${resolved?.version ?? `channel "${config.channel}"`}`,
        ),
      );

      const startedAt = new Date();
      let runId = makeRunId(startedAt, runKey);
      for (let n = 2; existsSync(runDir(storeDir, runId)); n += 1) {
        runId = `${makeRunId(startedAt, runKey)}-${n}`;
      }
      const dir = runDir(storeDir, runId);
      mkdirSync(dir, { recursive: true });

      // Snapshot the inputs before fitting so even a failed run is debuggable.
      // The frozen spec references a data file by path; the spec the fit runs
      // on keeps the loaded data so the model still receives it.
      // Inline data with an unobserved entry has no TOML form, so it is
      // snapshotted as JSON beside the spec and referenced from there.
      let snapshotDataFile = config.dataFile;
      if (!snapshotDataFile && missingVariables(resolvedData.data).length > 0) {
        writeFileSync(join(dir, "data.json"), `${JSON.stringify(resolvedData.data, null, 2)}\n`);
        snapshotDataFile = "./data.json";
      }
      const frozen = frozenSpecFor(
        config.spec,
        config.channel,
        basename(config.modelPath),
        snapshotDataFile,
      );
      const specHash = hashSpec(frozen);
      writeFileSync(join(dir, basename(config.modelPath)), modelSource);
      writeFileSync(join(dir, "spec.toml"), serializeSpecToml(frozen));

      const resolvedSpec: ResolvedSpec = {
        ...frozen,
        data: config.spec.data,
        specPath: join(dir, "spec.toml"),
        modelPath: config.modelPath,
        specHash,
      };
      const progress = rendererFor(opts.json, backendLabel(config.spec.backend.id), runtimeName);
      if (streamToStdout) {
        // A downstream consumer closing the pipe (e.g. `| head`) must not crash the run.
        process.stdout.on("error", () => {});
      }
      const drawsSink = opts.streamOut
        ? streamToStdout
          ? (batch: DrawBatch) => {
              process.stdout.write(`${JSON.stringify(batch)}\n`);
            }
          : makeDrawsSink(resolve(opts.streamOut))
        : undefined;
      if (opts.streamOut) {
        // Confirm where the stream goes and name the format, so it is not a
        // silent write to an unfamiliar NDJSON file.
        const dest = streamToStdout ? "stdout" : displayPath(resolve(opts.streamOut));
        say(`streaming draws to ${dest} as NDJSON (one JSON object per line)`);
      }
      // During sampling, Ctrl+C cancels the fit gracefully (recorded as a
      // "cancelled" run) rather than hard-exiting and leaving Julia running.
      const controller = new AbortController();
      const onSigint = () => controller.abort();
      process.once("SIGINT", onSigint);
      let fit: Awaited<ReturnType<typeof runFitAuto>>;
      try {
        fit = stan
          ? await runStanFit(resolvedSpec, stan, {
              outPath: join(dir, "samples.json"),
              recordPath: join(dir, "run.json"),
              onProgress: progress.onProgress,
              onDraws: drawsSink,
              signal: controller.signal,
              dataFile: config.dataFile,
              dataSha256: resolvedData.dataSha256,
            })
          : await runFitAuto(resolvedSpec, resolved as NonNullable<typeof resolved>, {
              spawn: createFitRunner(opts.timeout ? opts.timeout * 60_000 : undefined),
              projectDir: projectDir as string,
              outPath: join(dir, "samples.json"),
              recordPath: join(dir, "run.json"),
              onProgress: progress.onProgress,
              onDraws: drawsSink,
              signal: controller.signal,
              daemon: opts.daemon ?? process.env.MCMC_DAEMON === "1",
              notify: (line) => say(line),
              dataFile: config.dataFile,
              dataSha256: resolvedData.dataSha256,
            });
      } finally {
        process.removeListener("SIGINT", onSigint);
        progress.finish();
      }

      const entry: LedgerEntry = {
        id: runId,
        run_key: runKey,
        spec_hash: specHash,
        status: fit.status === "ok" ? "ok" : fit.status === "cancelled" ? "cancelled" : "failed",
        model_path: modelRel,
        model_sha256: inputs.model_sha256,
        data_sha256: inputs.data_sha256,
        seed: config.spec.seed,
        backend: { id: config.spec.backend.id, version: config.channel },
        sampler: config.spec.sampler,
        ...(stan ? {} : { julia: fit.status === "ok" ? fit.runtimeActual : resolved?.version }),
        started_at: startedAt.toISOString(),
        elapsed_ms: fit.elapsedMs,
      };

      if (fit.status === "cancelled") {
        appendLedgerEntry(storeDir, entry);
        if (opts.json) {
          process.stdout.write(
            `${JSON.stringify({ run: { id: runId, dir, cached: false }, fit }, null, 2)}\n`,
          );
        } else {
          say(`${pc.yellow("cancelled")}: run ${runId} stopped before finishing`);
        }
        process.exitCode = 130;
        return;
      }

      if (fit.status !== "ok") {
        appendLedgerEntry(storeDir, { ...entry, error: fit.error });
        if (opts.json) {
          process.stdout.write(
            `${JSON.stringify({ run: { id: runId, dir, cached: false }, fit }, null, 2)}\n`,
          );
        } else {
          humanOut.write(`${formatFitResult(fit, config.channel, join(dir, "run.json"))}\n`);
          const help = entryHelp(fit.error, config.modelPath, config.spec.model.entry);
          if (help) humanOut.write(`${help}\n`);
          // A data-field error with no data provided almost always means the
          // model needs data nobody passed; point at the fix instead of the raw error.
          const noData = !config.dataFile && Object.keys(config.spec.data).length === 0;
          if (noData && /has no field|NamedTuple has no fields/i.test(fit.error ?? "")) {
            const detected = autoDetectDataFile(config.modelPath);
            humanOut.write(
              `${pc.dim(
                detected
                  ? `hint: this model needs data; try: mcmc run ${basename(config.modelPath)} --data ${displayPath(detected)}`
                  : "hint: this model reads data fields, but no --data or [data] block was provided",
              )}\n`,
            );
          }
        }
        process.exitCode = 1;
        return;
      }

      // Record the run before diagnostics so a late failure cannot orphan it.
      appendLedgerEntry(storeDir, entry);
      const samples = parseSamples(readFileSync(join(dir, "samples.json"), "utf8"));
      const report = buildDiagnosticsReport(samples);
      updateLedgerEntry(storeDir, { ...entry, diagnostics: diagnosticsSummary(report) });

      say(
        `${pc.green("ok:")} run ${runId} (${(fit.elapsedMs / 1000).toFixed(1)} s, ${runtimeName} ${fit.runtimeActual ?? config.channel}) saved to ${displayPath(storeDir)}`,
      );
      say("");
      await finish(report, runId, false, fit, frozen);
    });
}
