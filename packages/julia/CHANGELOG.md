# @mcmcjs/julia

## 0.24.0

### Minor Changes

- 9d401a5: `runChains` continues several checkpointed Turing or JuliaBUGS NUTS chains in one Julia process, one after another or on threads. The model is loaded and compiled once instead of once per chain. Several chains are refused when the model file has a global variable that its code could change, because they would share it.

### Patch Changes

- 082a3cd: A fit with `onDraws` now ends with an error that names the chain when a streamed draw batch did not arrive. It used to report success with draws missing from the stream. The samples file was always complete. Fits whose model prints more than 64 MB keep their warnings and run details.
- Updated dependencies [082a3cd]
  - @mcmcjs/engine@0.7.5

## 0.23.15

### Patch Changes

- ff5827a: Resuming from a checkpoint written with other package versions now names the versions that differ, instead of failing with a Julia error.
- 5cb2634: JuliaBUGS models sampled with `MH` or `Gibbs` could return wrong results without a warning when two discrete parameters had to change together, because each was updated on its own and neither could move. Finite discrete parameters are now drawn together, exactly, which is also faster on models with many of them. A run now carries a warning when they are too strongly connected for that, or when a count or continuous parameter never changed. `MH` and `Gibbs` draws for the same seed can differ from earlier versions.
- 7b34a8a: Fits with Turing pinned to 0.43, 0.44 or 0.45 start again. A JuliaBUGS model in a project whose JuliaBUGS is too old now fails with an error that names the version it needs. Gibbs with discrete parameters needs JuliaBUGS 0.17.1: on older versions such a parameter could keep its starting value in every draw.
- c97f47a: Fits with Turing pinned to 0.43 or 0.44 work again. They used to sample and then fail.
- 19bc0c7: JuliaBUGS fits with `Slice`, `NUTS`, `HMC` or `HMCDA` and a discrete parameter that cannot be summed out, such as a `dpois` count, now stop with an error that names it. They could return draws where that parameter, or even every parameter, kept its starting value, with no warning.

## 0.23.14

### Patch Changes

- f0e8e96: The Julia driver is now a precompiled Julia package. Setting up a Julia environment compiles it once, and so does the first fit after an upgrade.
- ffefecf: Update the shipped Julia environment to JuliaBUGS 0.18.6. NUTS and HMC fits now start from the initial values that the model file passes to `JuliaBUGS.compile`, which they used to ignore, and a fit that finds no valid starting point stops with an error instead of returning chains that never moved. Large auto-marginalized models such as Cervix no longer overflow the stack, and ForwardDiff works on models such as Jaws, where a `dmnorm`, `dmt` or `dwish` matrix depends on the parameters. Draws for the same seed can differ from earlier versions.
- 6138985: The Julia driver is now several files instead of one. Fits and results stay the same.

## 0.23.13

### Patch Changes

- b39af90: Pointwise log-likelihoods, LOO, observed values and posterior predictions now work for a Turing model that uses a discrete parameter as an index, as in `m[z[i]]`, or a `Bernoulli` one as a condition. Before, they failed with errors such as `invalid index: 1.0 of type Float64`.

## 0.23.12

### Patch Changes

- a4bd9b5: Pointwise log-likelihoods, LOO and posterior predictions now work for a Turing model that samples a parameter one element at a time, as in `theta[i] ~ Normal(mu, tau)`, or has a null outcome. Before, they failed with a `convert` error. Nested names such as `y[2][1]` also work. Predictions now stop with an error when the fitted values do not fit the model, instead of drawing that parameter from its prior.
- dc8cccb: A Turing fit now warns when the model samples a variable that holds data instead of observing it. The warning is printed by `mcmc run`, `mcmc fit`, `mcmc sbc` and `mcmc show`, and saved as `warnings` in the run record and the JSON output.
- 20f0298: The Julia driver and pinned environment are inlined from their source files at build time instead of from a committed generated file. The published package behaves the same.
- 139e482: Turing NUTS fits that write checkpoints now work with Mooncake gradients. They used to fail when the first checkpoint was written.
- 2b141ea: A Turing model that reads its data in the body now samples a null entry. Before, the first value drawn for it was kept in the data and counted as an observation, which shifted the other parameters.
- 9ea2506: Turing fits that stream draws failed with `Inf not allowed to be written in JSON spec` when a parameter or sampler statistic was not finite. The value now streams as null, the same as in the samples file, and reads back as NaN.
- d15e7bb: Streamed draws now carry the same columns as the samples file when a variable is missing from some draws, or when a variable shares its name with a sampler statistic. In the second case the statistic is written as `sampler_<name>`. Output a model prints to stdout now reaches `onLog`, without the driver's own provenance line.
- dc8cccb: Update the shipped Julia environment to Turing 0.49.1, which fixes biased draws from the particle Gibbs (`PG`) sampler. Draws for the same seed can differ from earlier versions.
- Updated dependencies [8c8818e]
- Updated dependencies [d15e7bb]
- Updated dependencies [dc8cccb]
- Updated dependencies [a73cb74]
  - @mcmcjs/core@0.14.4
  - @mcmcjs/engine@0.7.4

## 0.23.11

### Patch Changes

- e38ab42: Resolve the shipped Julia environment against JuliaBUGS 0.18.4, where `step(0)` is 1, `rank` and `logfact` match BUGS, `dgev` no longer rejects valid parameters, and auto-marginalized fits no longer reserve a million cache entries on every evaluation or sum the model out again for every recovered latent.

## 0.23.10

### Patch Changes

- 1198920: Resolve the shipped Julia environment against JuliaBUGS 0.18.3, which keeps only complete initial values, no longer reads values from a previous evaluation in generated loops, sums multinomial latents out under auto-marginalization, and gives `dlogis`, `ddexp` and `dpar` their BUGS parameterizations.
- 1198920: Resolve the shipped Julia environment against Mooncake 0.5.74, whose gradients of `inv`, `det`, `logabsdet` and `\` on a dense matrix no longer drop the entries outside a triangle when the matrix is triangular, and whose gradient of `x^p` for two floats no longer goes through a complex logarithm.

## 0.23.9

### Patch Changes

- 1b06cff: Default Julia runs now use the shipped 1.12.7 package set, including MCMCChains.
- Updated dependencies [1b06cff]
  - @mcmcjs/core@0.14.3

## 0.23.8

### Patch Changes

- c9ce44b: `runObserved` captures observed Turing and JuliaBUGS model terms and their values at posterior draws.
- 4bc22e4: Unnamed Turing observations were omitted from `runObserved` output when a model also had named observations.

## 0.23.7

### Patch Changes

- b82363e: Turing NUTS fits interrupted again during warmup reused an older checkpoint instead of the latest step.

## 0.23.6

### Patch Changes

- 303a6aa: Turing NUTS fits interrupted during warmup could resume from their saved sampler state.
- Updated dependencies [303a6aa]
  - @mcmcjs/engine@0.7.3

## 0.23.5

### Patch Changes

- 0dc21e3: JuliaBUGS NUTS chains can continue from verified draw-batch checkpoints and replay an unsaved chain from its original seed.

## 0.23.4

### Patch Changes

- Updated dependencies [118f11d]
  - @mcmcjs/engine@0.7.2

## 0.23.3

### Patch Changes

- `chainSelection` runs one Turing NUTS chain with its original seed and chain number from a multi-chain fit.

## 0.23.2

### Patch Changes

- b9932a5: Draw streaming now waits for asynchronous consumers before reading more batches, keeping long fits bounded by the consumer's pace.
- Updated dependencies [b9932a5]
  - @mcmcjs/engine@0.7.1

## 0.23.1

### Patch Changes

- 127008b: Checkpointed Turing fits and resumed chains no longer emitted Julia 1.12 world-age warnings.

## 0.23.0

### Minor Changes

- db71dec: `runFit` can save per-chain Turing NUTS checkpoints with draw batches and resume a chain from its saved state and RNG.

### Patch Changes

- Updated dependencies [db71dec]
  - @mcmcjs/engine@0.7.0

## 0.22.1

### Patch Changes

- 2125c63: Threaded Turing and JuliaBUGS chains stream live draw batches, and `mcmc run --stream-out` accepts threaded fits.

## 0.22.0

### Minor Changes

- f41a05d: `instantiateProject` provisions an existing Julia Project and Manifest and lets callers seed the depot before precompilation.

### Patch Changes

- af6e349: NUTS max_depth is configurable for Julia, CmdStan, and browser Stan runs.
- Updated dependencies [af6e349]
  - @mcmcjs/core@0.14.2

## 0.21.2

### Patch Changes

- cc5b35f: Resolve the shipped Julia environment against JuliaBUGS 0.18.0, which brings its fixes for the BUGS censoring `C()` and for precision matrices that are a rounding error from symmetric

## 0.21.1

### Patch Changes

- Updated dependencies [ffda437]
  - @mcmcjs/core@0.14.1

## 0.21.0

### Minor Changes

- 82414f6: Add `resolveJulia`, which resolves a channel through juliaup when it is installed and otherwise to the `julia` on PATH when that is exactly the version asked for.

## 0.20.0

### Minor Changes

- 31b3add: JuliaBUGS fits with no evaluation mode or AD backend set pick the fastest gradient whose value at the start matches finite differences, the generated log density under Mooncake for most models and ForwardDiff or Mooncake for marginalized ones, compile from the spec's starting values, and redraw uninitialized parameters uniformly in unconstrained space when the start is not finite.

## 0.19.0

### Minor Changes

- 6bc169b: Fit `.bugs` programs directly, marginalize discrete finite latents for a gradient sampler when the spec sets no evaluation mode, and ignore starting values given for observed or deterministic nodes instead of refusing them.

## 0.18.0

### Minor Changes

- 8486d73: Honour `[model].monitor` for JuliaBUGS fits: the samples file keeps every parameter and only the deterministic quantities the spec names.

### Patch Changes

- Updated dependencies [8486d73]
  - @mcmcjs/core@0.14.0

## 0.17.1

### Patch Changes

- 7aad78a: Recognise the new `data` failure stage, so a driver that reports one is not narrowed away to an unknown stage
- Updated dependencies [7aad78a]
  - @mcmcjs/core@0.13.1
  - @mcmcjs/engine@0.6.1

## 0.17.0

### Minor Changes

- 3a92e43: Pass an unobserved data entry to both Julia PPLs as `missing`, promoting the array's observed entries to Float64 so a continuous latent is not handed an integer slot to live in

### Patch Changes

- Updated dependencies [3a92e43]
  - @mcmcjs/core@0.13.0

## 0.16.0

### Minor Changes

- 5512a24: Build a JuliaBUGS Metropolis block from AdvancedMH, which replaced the removed `IndependentMH` in 0.17: an adaptive random walk on a continuous block, a lattice walk on unbounded counts, and JuliaBUGS's own exact draw on a finite discrete one

### Patch Changes

- 0f5d921: Re-provision a managed Julia environment whenever the shipped Manifest is resolved anew, rather than when a hand-maintained counter changes, so an environment can no longer keep an older resolve

## 0.15.0

### Minor Changes

- 2ac2ead: Run JuliaBUGS models through every sampler JuliaBUGS offers (HMC, HMCDA, single-site MH, and Gibbs with per-block components), honour a spec's AD backend, initial values, and evaluation mode over whatever the model file chose, and resolve the shipped Julia environment against JuliaBUGS 0.16
- 2ac2ead: Add the derivative-free Slice sampler for JuliaBUGS models, whole or as a Gibbs block component, with `slice_width` as its initial window

### Patch Changes

- 2ac2ead: Record a sampler statistic that is array-valued (a slice sampler's proposal count per coordinate) as `name[i]` columns instead of dropping it from the samples file
- Updated dependencies [2ac2ead]
- Updated dependencies [2ac2ead]
  - @mcmcjs/core@0.12.0

## 0.14.1

### Patch Changes

- 5e35943: The Julia driver and the pinned environment are embedded in the bundle and written to a content-keyed cache directory on first use, instead of shipping as loose files beside it, so a single-file CLI binary can run a fit too.

## 0.14.0

### Minor Changes

- eaae25c: The driver runs the new samplers: Gibbs built from per-variable blocks (NUTS/HMC/HMCDA/MH/PG/ESS), SMC and PG, and externalsampler around the model file's MCMC_SAMPLER; parallel = "distributed" provisions worker processes with the model loaded and samples via MCMCDistributed.
- 60ee073: Chains can sample concurrently on Julia threads (sampler.parallel = "threads" adds --threads=auto and switches to MCMCThreads), and a Turing model file can declare its preferred AD backend via MCMC_DEFAULTS, which a spec or flag adtype overrides.

### Patch Changes

- Updated dependencies [60ee073]
- Updated dependencies [eaae25c]
  - @mcmcjs/core@0.11.0

## 0.13.0

### Minor Changes

- ce4801f: The driver runs HMC, HMCDA, and MH with per-algorithm options, selects the AD backend from the spec (ForwardDiff, ReverseDiff, or Mooncake; ReverseDiff joins the managed package set), thins draws, and seeds chains from named initial values.

### Patch Changes

- Updated dependencies [ce4801f]
  - @mcmcjs/core@0.10.0

## 0.12.0

### Minor Changes

- c29759c: The driver gains prior sampling (Turing Prior(), ancestral evaluation for JuliaBUGS) and a loglik mode that evaluates the pointwise log-likelihood at every posterior draw; non-finite draws now serialize as null instead of failing the JSON write.

### Patch Changes

- Updated dependencies [c29759c]
  - @mcmcjs/core@0.9.0

## 0.11.3

### Patch Changes

- Updated dependencies [3376401]
  - @mcmcjs/core@0.8.0

## 0.11.2

### Patch Changes

- 885bf43: Posterior prediction now runs through FlexiChains, Turing's default chain type, instead of the archived MCMCChains: the saved posterior is rebuilt into a VNChain and fed to predict, and MCMCChains is dropped from the Julia environment.

## 0.11.1

### Patch Changes

- 5593cd1: Loading a model no longer emits a Julia 1.12 world-age binding warning: the model file is loaded into its own module and its entry is resolved in the latest world. Each run's model is isolated, so repeated runs in the persistent worker cannot collide on global names.

## 0.11.0

### Minor Changes

- 81fe2b2: JuliaBUGS now streams draws live during sampling, like the Turing backend. Each batch carries named, constrained parameters, generated quantities, and sampler statistics, reconstructed to match the final samples file exactly.
- 84fd81b: runFit forwards an optional onLog callback through FitIo so callers can stream the sampler's raw output live.

### Patch Changes

- Updated dependencies [84fd81b]
  - @mcmcjs/engine@0.6.0

## 0.10.0

### Minor Changes

- 86a6841: Upgrade the JuliaBUGS backend to JuliaBUGS 0.15: fits sample into FlexiChains (like the Turing backend) through the shared FlexiChains wire-writer, generated quantities are recovered via gen_chains, and the recommended AD backend is Mooncake, added to the managed project. The pinned Julia environment re-resolves to Turing 0.46, DynamicPPL 0.42, and AbstractPPL 0.15.
- 079b540: JuliaBUGS posterior prediction in the driver: targets are blanked to latent nodes, the model is conditioned on the posterior parameter columns, and the targets are ancestral-sampled once per posterior draw with the run seed.

## 0.9.1

### Patch Changes

- Updated dependencies [824bf3c]
- Updated dependencies [cd96f4d]
- Updated dependencies [84cfd6b]
  - @mcmcjs/core@0.7.0

## 0.9.0

### Minor Changes

- dacb976: Streamed draw batches now include the sampler statistics (acceptance rate, tree depth, step size, ...) under the same names the samples file records as internals, so consumers get per-draw diagnostics without a second channel. `FitIo` gains `drawBatchSize` to control how many draws each streamed batch carries. The managed Julia environment now includes StatsFuns, whose `logistic`/`logit` helpers are common in model files.

## 0.8.0

### Minor Changes

- 8c57520: Condition Turing models on their data columns so a model that reads its outcome from the data table (`y = data["y"]; y[i] ~ dist`) observes it instead of sampling it, and fall back to `build_model` when the requested entry function is absent from the model file.

## 0.7.1

### Patch Changes

- Updated dependencies [e2a349c]
- Updated dependencies [e2a349c]
- Updated dependencies [e2a349c]
- Updated dependencies [d76de33]
  - @mcmcjs/core@0.6.0

## 0.7.0

### Minor Changes

- 99e5581: Sampling is cancellable through an `AbortSignal` threaded into `FitIo`. The one-shot driver kills the Julia process on abort; the persistent worker is killed by a pidfile it now writes beside its socket (a busy worker cannot answer a polite stop), so the next fit cold-starts a fresh one. Either way the run ends with a distinct `"cancelled"` status, and a cancelled run stops a version matrix.
- 5af3509: The Julia driver now emits draw batches as sampling proceeds (one batch per chunk of iterations, per chain), when the request asks for it. A chain's batches reconstruct that chain's columns in the final samples file exactly, by canonical leaf name. Works for both the one-shot and persistent-worker paths.
- 32a5ac5: Forward draw batches through the fit runners: `FitIo.onDraws` is threaded into the one-shot runner and the daemon worker reader (which now recognizes draw-batch lines alongside progress), so an embedding caller receives draws as the runtime emits them.
- 3d7186c: Bind model data so a Turing model can read a variable either as a property (`data.y`) or by index (`data["y"]` / `data[:y]`), with `haskey` and `keys` supported, so models written in either idiom run unchanged. JuliaBUGS continues to receive a plain NamedTuple.
- 6d66bd2: Ship a committed, resolved Julia environment (Project.toml + Manifest.toml) and instantiate it for a default provision, so every machine gets the exact same package versions instead of re-resolving the latest compatible ones. Existing managed environments re-provision onto the committed Manifest on their next run. A `--versions` matrix or any package pin still resolves fresh. `mcmc setup` now installs the pinned Julia version (via the installer's default channel, or `juliaup add`).

### Patch Changes

- 469da2e: Resolve the Julia driver and worker scripts from the in-repo source layout (`src/driver/`) when not running from the built bundle, so the package can be exercised directly from source (tests, tsx) without a build. The published `dist/` layout is unchanged.
- Updated dependencies [a647be4]
- Updated dependencies [80f5fab]
- Updated dependencies [b3b932b]
- Updated dependencies [b38a4e5]
- Updated dependencies [f7648a9]
  - @mcmcjs/core@0.5.0
  - @mcmcjs/engine@0.5.0

## 0.6.1

### Patch Changes

- Updated dependencies [acacc1a]
  - @mcmcjs/engine@0.4.0

## 0.6.0

### Minor Changes

- c678c9f: Support managed-package version pins: managedProjectDir/managedProjectReady/ensureProject take a PackagePins map, key the env by the pins, install pinned versions via Pkg.PackageSpec, and reject pins for unmanaged packages.
- 3e6ab56: Key the managed Julia environment by version (managedProjectDir(version)) so each Julia version resolves its own compatible Manifest; runMatrix now provisions per version via an injected ensure callback instead of sharing one env.

### Patch Changes

- 9cdac38: runFit/finalizeOkFit accept a data-file reference (FitIo.dataFile) and an override data hash (FitIo.dataSha256), recording the reference rather than a copy of the data.
- cf7f6d2: Harden the package-pin and matrix features from review: reject version strings that could inject Julia code (only safe version-spec characters allowed), make mcmc fit --versions honor a spec's package pins and record file-data references per version, reject --versions with --package-versions together, fail fast on unmanaged/unsafe pins, isolate juliaup under HOME in --strict sandboxes, and stop leaking the resolved dataFilePath into exported specs.
- Updated dependencies [9cdac38]
- Updated dependencies [c678c9f]
- Updated dependencies [e11251f]
  - @mcmcjs/core@0.4.0
  - @mcmcjs/engine@0.3.0

## 0.5.0

### Minor Changes

- 65484ab: Let fit callers choose the run record path (FitIo.recordPath) and report the channel's concrete Julia version from resolveVersion.
- 2a6e611: Stream per-chain sampling progress from the driver as JSON lines, clean up fit request dirs under a shared tmp parent, and add the opt-in persistent worker (runFitAuto, a Unix-socket worker.jl reusing the driver fit logic, automatic fallback to the one-shot driver).

### Patch Changes

- Updated dependencies [65484ab]
- Updated dependencies [2a6e611]
  - @mcmcjs/core@0.3.0
  - @mcmcjs/engine@0.2.0

## 0.4.0

### Minor Changes

- eaf569f: Serialize Turing fits natively from FlexiChains (Turing's default chain type) instead of converting through the MCMCChains bridge; the wire output is value-identical. MCMCChains remains only where it is still required: the JuliaBUGS backend and predict's chain reconstruction. The managed project now provisions FlexiChains and DimensionalData (existing environments heal automatically).

## 0.3.0

### Minor Changes

- ea72662: Add the Turing fit runner (`runFit`), the Julia driver, and managed-project provisioning (`ensureProject`); `juliaEngine` now reports the `fit` capability.
- 431d520: Add the JuliaBUGS backend: the fit driver dispatches on `backend.id`, the managed project provisions JuliaBUGS/AdvancedHMC/ForwardDiff (healing existing envs), and the request now carries the backend.
- 83e99b4: Add posterior prediction: a predict driver mode and `runPredict`; `juliaEngine` now reports the `predict` capability.
- 2fc817d: Add `runMatrix`, which runs the same spec across several Julia versions (one samples file per version, fail-soft).
- b69b192: Add Julia version management (list, add, remove, default, update, gc, resolve) over juliaup and the `juliaEngine` implementation.

### Patch Changes

- 956c62a: The fit driver samples into Turing's default chain type (a FlexiChain) and converts via FlexiChains' MCMCChains conversion, instead of forcing chain_type.
- Updated dependencies [84910a9]
- Updated dependencies [4205801]
- Updated dependencies [ebc1a69]
- Updated dependencies [d81dd1a]
- Updated dependencies [a1324b3]
- Updated dependencies [31e9b46]
- Updated dependencies [2c53eb2]
  - @mcmcjs/core@0.2.0
  - @mcmcjs/engine@0.1.0

## 0.2.0

### Minor Changes

- f94d19a: Add `runSetup`, `planSetup`, and `juliaupInstallCommand` to install the Julia toolchain (juliaup and Julia).

## 0.1.0

### Minor Changes

- 4cf6c51: Initial release: Julia toolchain detection (juliaup and Julia) via `detectJulia`, `detectJuliaup`, and `runDoctor`.
