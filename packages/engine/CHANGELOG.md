# @mcmcjs/engine

## 0.7.5

### Patch Changes

- 082a3cd: A fit no longer loses streamed draws, progress or warmup checkpoints when the model prints to stderr without a newline, as a progress bar does. The record after the printed text used to be read as a log line.

## 0.7.4

### Patch Changes

- d15e7bb: `createFitRunner` now passes stdout lines to `onLog`. A character that arrives split across two chunks of output stays whole.
- dc8cccb: A Turing fit now warns when the model samples a variable that holds data instead of observing it. The warning is printed by `mcmc run`, `mcmc fit`, `mcmc sbc` and `mcmc show`, and saved as `warnings` in the run record and the JSON output.

## 0.7.3

### Patch Changes

- 303a6aa: Turing NUTS fits interrupted during warmup could resume from their saved sampler state.

## 0.7.2

### Patch Changes

- 118f11d: Missing or non-finite streamed draws were read as zero instead of NaN.

## 0.7.1

### Patch Changes

- b9932a5: Draw streaming now waits for asynchronous consumers before reading more batches, keeping long fits bounded by the consumer's pace.

## 0.7.0

### Minor Changes

- db71dec: `DrawBatch` carries a checkpoint path and SHA-256 digest when the sampler writes one.

## 0.6.1

### Patch Changes

- 7aad78a: Refuse an unobserved data entry inside the stan engine, so `mcmc fit` and every other entry point says why instead of only `mcmc run`

## 0.6.0

### Minor Changes

- 84fd81b: FitRunner gains an onLog callback that receives the sampler's raw console lines as they arrive, with the structured progress and draws lines filtered out.

## 0.5.0

### Minor Changes

- 80f5fab: The fit contract is now cancellable: `FitRunner` accepts an `AbortSignal`, and on abort the child process (and its group) is killed and the result carries `cancelled: true`. `FitResult.status` gains a distinct `"cancelled"` outcome, separate from `"ok"` and `"error"`. When a signal is supplied the caller owns interruption, so the hard-exit guard is not installed.
- b38a4e5: Add a live draw-batch stream to the fit contract: a `DrawBatch` type (chain, monotonic per-chain seq, iteration, and parameter-leaf-name to values) and an `onDraws` callback on the fit runner, dispatched from the same line protocol as progress (`parseDrawBatchLine`). A runtime that emits draw batches as sampling proceeds is now surfaced to an embedding caller.

## 0.4.0

### Minor Changes

- acacc1a: Ctrl+C now stops a running subprocess. Long-lived children (fit/predict sampling and streamed installs) are spawned in their own process group and force-killed on SIGINT/SIGTERM, so an interrupt takes down Julia (and any precompile workers) instead of leaving it running after the CLI exits. Adds `killTree` and `interruptGuard` helpers.

## 0.3.0

### Minor Changes

- e11251f: Add createStreamingRunner: a CommandRunner that streams a long subprocess's stdout/stderr live to this process's stderr (for install/precompile logs) instead of buffering them.

## 0.2.0

### Minor Changes

- 2a6e611: Stream runtime subprocesses instead of buffering them: the fit runner now spawns with line-wise stderr handling, routes mcmcjs progress lines to an onProgress callback, and keeps them out of the error buffer.

## 0.1.0

### Minor Changes

- a1324b3: Add `FitRunner` and `createFitRunner` (a capturing spawn with stderr and exit code) and the `FitResult` type.
- 31e9b46: Initial release: the runtime/PPL engine contract (`Engine`, `EngineCapabilities`, `HealthReport`) and a static engine registry.

### Patch Changes

- 2c53eb2: Widen `FitResult.stage` with the `load_samples` and `predict` stages.
