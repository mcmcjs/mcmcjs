import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { canonicalJson, DEFAULT_JULIA_CHANNEL } from "@mcmcjs/core";
import { type CommandRunner, createRunner } from "@mcmcjs/engine";
import { loadPath, pinnedEnvDir, sha256 } from "./runner-common";

const PACKAGES = [
  "Turing",
  "FlexiChains",
  "DimensionalData",
  "MCMCChains",
  "JuliaBUGS",
  "AdvancedHMC",
  "SliceSampling",
  "ForwardDiff",
  "Mooncake",
  "ReverseDiff",
  "JSON",
  "StableRNGs",
  "StatsFuns",
];

/**
 * The FlexiChains versions the driver reads. Turing 0.44 does not limit FlexiChains,
 * so a fresh resolve would pair it with 0.7, which cannot convert its draws.
 */
const DRIVER_RANGES: PackagePins = { FlexiChains: "0.5-0.6" };

/** Version pins for managed packages, by name (e.g. { Turing: "0.45" }). */
export type PackagePins = Record<string, string>;

// Version strings are interpolated into Julia source for Pkg.add; this allows
// only the characters of a Julia version specifier (digits, letters, and the
// range operators) and notably excludes `$` and backticks, which would
// otherwise let a shared spec run arbitrary Julia via string interpolation.
const VERSION_RE = /^[0-9A-Za-z.+~^=<>,\s-]+$/;

/** Rejects a version string that could break out of the generated Julia literal. */
export function validateVersionString(name: string, version: string): void {
  if (!VERSION_RE.test(version)) {
    throw new Error(
      `invalid version "${version}" for package ${name}; a version may contain only digits, letters, and . + ~ ^ = < > , - and spaces`,
    );
  }
}

/** Rejects pins for unmanaged packages or with unsafe version strings. */
export function validatePins(pins: PackagePins | undefined): void {
  for (const [name, version] of Object.entries(pins ?? {})) {
    if (!PACKAGES.includes(name)) {
      throw new Error(
        `cannot pin unknown package "${name}"; managed packages are: ${PACKAGES.join(", ")}`,
      );
    }
    validateVersionString(name, version);
  }
}

function hasPins(pins?: PackagePins): pins is PackagePins {
  return pins !== undefined && Object.keys(pins).length > 0;
}

/**
 * The per-user directory holding a managed Julia project (Project + Manifest).
 * Keyed by the concrete Julia version AND any package pins, so each version
 * resolves its own compatible Manifest and each distinct set of pins gets its
 * own environment: a Manifest resolved by one Julia version (or package set)
 * can pin versions that fail to precompile under another. A missing version
 * and no pins falls back to the unversioned root.
 */
export function managedProjectDir(version?: string, pins?: PackagePins): string {
  const base = process.env.XDG_DATA_HOME || join(homedir(), ".local", "share");
  const root = join(base, "mcmcjs", "julia", "env");
  if (!version && !hasPins(pins)) return root;
  let leaf = (version ?? "default").replace(/[^A-Za-z0-9._-]/g, "_");
  if (hasPins(pins)) leaf += `-${sha256(canonicalJson(pins)).slice(0, 8)}`;
  return join(root, leaf);
}

// Records what a managed dir was provisioned with (package set + pins), so an
// env from an older set is healed (Pkg.add is additive) rather than left stale.
function sentinelPath(dir: string): string {
  return join(dir, ".mcmcjs-packages.json");
}

// Bumped when the provisioning changes shape so existing envs re-provision; e.g.
// generation 1 introduced instantiating the committed Manifest for the default,
// which a pre-existing fresh-resolved env must pick up.
const PROVISION_GENERATION = 2;

// The shipped Manifest's own hash, so re-resolving it re-provisions every managed
// env. A counter cannot carry this: two different resolves can be given the same
// number, and the env then keeps whichever it installed first.
function shippedManifestHash(): string {
  try {
    return sha256(readFileSync(join(pinnedEnvDir(), "Manifest.toml"), "utf8"));
  } catch {
    return "";
  }
}

function expectedSentinel(pins?: PackagePins): string {
  return canonicalJson({
    gen: PROVISION_GENERATION,
    manifest: shippedManifestHash(),
    packages: [...PACKAGES].sort(),
    pins: hasPins(pins) ? { ...DRIVER_RANGES, ...pins } : {},
  });
}

function provisioned(dir: string, pins?: PackagePins): boolean {
  try {
    return readFileSync(sentinelPath(dir), "utf8").trim() === expectedSentinel(pins);
  } catch {
    return false;
  }
}

/** Whether the managed project is present and provisioned with the current package set and pins. */
export function managedProjectReady(
  dir: string = managedProjectDir(),
  pins?: PackagePins,
): boolean {
  return existsSync(join(dir, "Project.toml")) && provisioned(dir, pins);
}

/**
 * The `Pkg.add` argument: a PackageSpec per managed package, version-pinned where
 * requested. Unpinned packages resolve to the newest compatible version, which is
 * what mcmcjs needs: a `version` here is an exact range, not a floor, so pinning
 * a minimum is not expressible. Features mcmcjs relies on (auto-marginalization
 * from JuliaBUGS 0.12, and the Metropolis kernels it exposes from 0.17.1) therefore
 * assume an unpinned resolve; an explicit pin to something older fails loudly,
 * either in the generated model file or when the sampler is built.
 */
function packageSpecsCode(pins?: PackagePins): string {
  const specs = PACKAGES.map((name) => {
    const version = pins?.[name] ?? DRIVER_RANGES[name];
    return version
      ? `Pkg.PackageSpec(name=${JSON.stringify(name)}, version=${JSON.stringify(version)})`
      : `Pkg.PackageSpec(name=${JSON.stringify(name)})`;
  });
  return `[${specs.join(", ")}]`;
}

/**
 * Whether a provision should instantiate the shipped, resolved env (exact
 * committed package set) rather than resolving fresh: only the unpinned default
 * on the pinned Julia version, and only when the shipped env is present. Other
 * versions (a `--versions` matrix) and any package pins must resolve fresh,
 * since the committed Manifest was resolved for one specific Julia version.
 */
function usesPinnedEnv(version: string | undefined, pins?: PackagePins): boolean {
  return !hasPins(pins) && version === DEFAULT_JULIA_CHANNEL && existsSync(pinnedEnvDir());
}

/** Precompiles the project, then the driver package, which no Manifest lists. */
function precompileCode(): string {
  const path = JSON.stringify(loadPath()).replaceAll("$", "\\$");
  return `Pkg.precompile(); include(${path})`;
}

/**
 * Ensures the managed Julia project exists with the inference packages installed
 * (version-pinned where `pins` requests). Idempotent: returns immediately when
 * already provisioned with the current set and pins. For the default env on the
 * pinned Julia version it instantiates the shipped, resolved Manifest (the exact
 * committed package set); otherwise it resolves and adds the packages fresh. The
 * first provision precompiles the project, which can take several minutes.
 */
export async function ensureProject(
  juliaBin: string,
  run: CommandRunner = createRunner(30 * 60_000),
  dir: string = managedProjectDir(),
  pins?: PackagePins,
  opts?: { version?: string },
): Promise<string> {
  validatePins(pins);
  if (managedProjectReady(dir, pins)) return dir;
  mkdirSync(dir, { recursive: true });
  if (usesPinnedEnv(opts?.version, pins)) {
    copyFileSync(join(pinnedEnvDir(), "Project.toml"), join(dir, "Project.toml"));
    copyFileSync(join(pinnedEnvDir(), "Manifest.toml"), join(dir, "Manifest.toml"));
    await run(juliaBin, [
      "--startup-file=no",
      `--project=${dir}`,
      "-e",
      `using Pkg; Pkg.instantiate(); ${precompileCode()}`,
    ]);
  } else {
    const code = `using Pkg; Pkg.add(${packageSpecsCode(pins)}); ${precompileCode()}`;
    await run(juliaBin, ["--startup-file=no", `--project=${dir}`, "-e", code]);
  }
  writeFileSync(sentinelPath(dir), expectedSentinel(pins));
  return dir;
}

/** Instantiates an existing Julia Project and Manifest, then precompiles it. */
export async function instantiateProject(
  juliaBin: string,
  dir: string,
  opts: {
    run?: CommandRunner;
    beforePrecompile?: (dir: string) => void | Promise<void>;
  } = {},
): Promise<string> {
  for (const name of ["Project.toml", "Manifest.toml"]) {
    if (!existsSync(join(dir, name))) throw new Error(`${name} is missing from ${dir}`);
  }
  const override = readdirSync(dir).find(
    (name) =>
      name === "JuliaProject.toml" ||
      name === "JuliaManifest.toml" ||
      /^(JuliaManifest|Manifest)-v\d+\.\d+\.toml$/.test(name),
  );
  if (override)
    throw new Error(`${override} would override Project.toml or Manifest.toml in ${dir}`);
  const manifestPath = join(dir, "Manifest.toml");
  const originalManifest = readFileSync(manifestPath);
  const assertManifestUnchanged = (): void => {
    if (readFileSync(manifestPath).equals(originalManifest)) return;
    writeFileSync(manifestPath, originalManifest);
    throw new Error("Pkg changed the supplied Manifest.toml during instantiate or precompile");
  };
  const run = opts.run ?? createRunner(30 * 60_000);
  const args = ["--startup-file=no", `--project=${dir}`, "-e"];
  try {
    await run(juliaBin, [
      ...args,
      `using Pkg, TOML
manifest = TOML.parsefile(joinpath(dirname(Base.active_project()), "Manifest.toml"))
resolved = get(manifest, "julia_version", nothing)
resolved === nothing && error("Manifest.toml is missing julia_version")
version = VersionNumber(resolved)
(version.major, version.minor) == (VERSION.major, VERSION.minor) || error("Manifest.toml was resolved for Julia $(resolved), not $(VERSION)")
Pkg.Operations.is_manifest_current(Pkg.Types.EnvCache(Base.active_project())) === true || error("Manifest.toml does not match Project.toml; resolve the environment before instantiating")
Pkg.instantiate(; allow_autoprecomp=false)`,
    ]);
  } finally {
    assertManifestUnchanged();
  }
  try {
    await opts.beforePrecompile?.(dir);
  } finally {
    assertManifestUnchanged();
  }
  try {
    await run(juliaBin, [...args, `using Pkg; ${precompileCode()}`]);
  } finally {
    assertManifestUnchanged();
  }
  return dir;
}
