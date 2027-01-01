# @mcmcjs/core

## 0.14.4

### Patch Changes

- 8c8818e: `parseArvizJson` and `fromChainArrays` now read a null draw as NaN. They used to read it as 0.
- dc8cccb: A Turing fit now warns when the model samples a variable that holds data instead of observing it. The warning is printed by `mcmc run`, `mcmc fit`, `mcmc sbc` and `mcmc show`, and saved as `warnings` in the run record and the JSON output.
- a73cb74: The `parseTuringCsv` documentation says that non-numeric cells become NaN in place.

## 0.14.3

### Patch Changes

- 1b06cff: Default Julia runs now use the shipped 1.12.7 package set, including MCMCChains.

## 0.14.2

### Patch Changes

- af6e349: NUTS max_depth is configurable for Julia, CmdStan, and browser Stan runs.

## 0.14.1

### Patch Changes

- ffda437: `RunKeyParts` takes the model's `evaluation_mode` and `monitor`, each left out of the key when unset so existing run keys are unchanged.

## 0.14.0

### Minor Changes

- 8486d73: Add `[model].monitor`, a list of deterministic quantities to store with the parameters, so a JuliaBUGS model that computes large arrays at every draw can keep its run bundle small.

## 0.13.1

### Patch Changes

- 7aad78a: Refuse an unobserved data entry inside the stan engine, so `mcmc fit` and every other entry point says why instead of only `mcmc run`

## 0.13.0

### Minor Changes

- 3a92e43: Accept an unobserved entry in canonical data, written as a JSON null or an empty/`NA` CSV cell, and report which variables carry one through `missingVariables`

## 0.12.0

### Minor Changes

- 2ac2ead: Accept the full JuliaBUGS sampler surface in a spec: HMC, HMCDA, MH, and Gibbs alongside NUTS and Prior, plus `sampler.adtype`, `sampler.initial_params`, and a new `model.evaluation_mode` (graph, generated, marginalized)
- 2ac2ead: Add the derivative-free Slice sampler for JuliaBUGS models, whole or as a Gibbs block component, with `slice_width` as its initial window

## 0.11.0

### Minor Changes

- 60ee073: The spec's sampler gains parallel = "serial" | "threads" for concurrent chain execution on the Julia backends, rejected for stan and for prior sampling.
- eaae25c: The spec's sampler grows to the full Turing surface: ESS, SMC, PG (with particles), Gibbs composed from [[sampler.blocks]] tables, and External for a model-exported MCMC_SAMPLER, plus parallel = "distributed" for one worker process per chain.

## 0.10.0

### Minor Changes

- ce4801f: The spec's sampler covers the wider Turing surface: HMC, HMCDA, and MH alongside NUTS and Prior, with step_size, leapfrog_steps, lambda, thin, adtype, and named initial_params, all cross-validated per algorithm and backend at parse time.

## 0.9.0

### Minor Changes

- c29759c: The spec's sampler accepts algorithm = "Prior" for drawing from the prior instead of running MCMC; the stan backend rejects it at parse time.

## 0.8.0

### Minor Changes

- 3376401: RunBundle: a self-contained single-file run format (ledger entry, resolved spec, model source, samples) with parseRunBundle validation, shared by the CLI exporter and the report web app.

## 0.7.0

### Minor Changes

- cd96f4d: Specs accept `backend.id = "stan"`: the runtime and default version channel are now derived per backend (julia channels for Turing/JuliaBUGS, the local CmdStan install for Stan), with validation that backends run on their own runtime and that package pins stay julia-only.
- 84cfd6b: Add `toStanName`, the inverse of `fromStanName`, mapping scalarized names like `theta[1,2]` back to Stan CSV notation.

### Patch Changes

- 824bf3c: Non-finite draws (serialized as JSON null in the MCMCChains format) now parse back as NaN instead of silently becoming 0, so diagnostics never run on fabricated zeros.

## 0.6.0

### Minor Changes

- e2a349c: ArviZ parser now honors an arbitrary chain/draw dimension order (e.g. transposed `draw,chain`) and skips variables lacking those dims. Add a `fromChainArrays` helper that builds `Samples` from `{ chain: { variable: number[] } }`.
- e2a349c: Add Stan (CmdStan) CSV ingestion: `fromStanCSV` and `fromStanCSVFiles` parse single or per-chain files, scalarize `a.1.2` to `a[1,2]`, and route the sampler diagnostics into `sampleStats` under canonical keys (energy, diverging, lp, ...).
- e2a349c: Add Turing.jl CSV ingestion: `parseTuringCsv` (and `parseSamples` auto-detect) reads the wide `iteration,chain`, wide `chain_,draw_`, and headerless long `chain,variable,iteration,value` layouts. Non-numeric cells become NaN in place so the result stays rectangular.
- d76de33: Add `dropWarmup(samples, n)` to discard the first n draws of every chain (rebuilding the chain-major layout) and `toChainArrays(samples)` to export model variables as a chain-major `{ chain_1: { variable: number[] } }` object (the inverse of `fromChainArrays`).

## 0.5.0

### Minor Changes

- b3b932b: Add the canonical model-data model: a flat object keyed by variable name whose values are finite numbers or rectangular row-major nested numeric arrays (the same language-neutral JSON a Stan model reads). Exposes `validateCanonicalData`, `loadDataFile`, and `resolveData` with `CanonicalData` types; JSON loads verbatim and CSV normalizes to it (deriving `N` from the row count). Missing, non-numeric, and ragged values are rejected with a path-named error.
- f7648a9: The default Julia channel a fit runs on is now a pinned version (`DEFAULT_JULIA_CHANNEL`, exported) rather than the moving `release` channel, so a default run reproduces the exact package set the toolchain ships. Override per spec (`backend.version`) or with `--julia-version`.

### Patch Changes

- a647be4: A run ledger entry can now record a `"cancelled"` status alongside `"ok"` and `"failed"`, for a fit that was stopped before finishing.

## 0.4.0

### Minor Changes

- 9cdac38: Add a top-level spec `data_file` (mutually exclusive with inline `[data]`), resolved to `dataFilePath` by parseSpec, and a `data_file` field on the run record, so data can be referenced by path instead of inlined.

### Patch Changes

- c678c9f: Run keys can include managed-package version pins (RunKeyParts.packages); the key is unchanged when no pins are present, preserving cache hits for existing runs.

## 0.3.0

### Minor Changes

- 65484ab: Add the project-local run store: store discovery and layout under a hidden self-gitignored .mcmc directory, an append-only run ledger with cached convergence summaries, content-based run keys, and run refs (latest, @N, id prefix).

## 0.2.0

### Minor Changes

- 84910a9: Allow `backend.id = "juliabugs"` in the spec (alongside `"turing"`).
- 4205801: Add the optional `[predict]` spec block (`PredictSpec`) and posterior fields to the run record.
- ebc1a69: Add `serializeSpecToml` to emit a spec object as TOML (the inverse of `parseSpec`'s TOML read).
- d81dd1a: Add the inference spec format and parser (`parseSpec`, `SpecSchema`, `hashSpec`) and the `RunRecord` reproducibility type.

## 0.1.0

### Minor Changes

- 6a95dfb: Initial release: the `Samples` data model, parsers for MCMCChains JSON and ArviZ InferenceData JSON, format auto-detection via `parseSamples`, and a round-trip serializer.
