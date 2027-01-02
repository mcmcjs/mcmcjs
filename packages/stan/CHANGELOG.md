# @mcmcjs/stan

## 0.1.18

### Patch Changes

- Updated dependencies [082a3cd]
  - @mcmcjs/engine@0.7.5

## 0.1.17

### Patch Changes

- Updated dependencies [8c8818e]
- Updated dependencies [d15e7bb]
- Updated dependencies [dc8cccb]
- Updated dependencies [a73cb74]
  - @mcmcjs/core@0.14.4
  - @mcmcjs/engine@0.7.4

## 0.1.16

### Patch Changes

- Updated dependencies [1b06cff]
  - @mcmcjs/core@0.14.3

## 0.1.15

### Patch Changes

- Updated dependencies [303a6aa]
  - @mcmcjs/engine@0.7.3

## 0.1.14

### Patch Changes

- Updated dependencies [118f11d]
  - @mcmcjs/engine@0.7.2

## 0.1.13

### Patch Changes

- Updated dependencies [b9932a5]
  - @mcmcjs/engine@0.7.1

## 0.1.12

### Patch Changes

- Updated dependencies [db71dec]
  - @mcmcjs/engine@0.7.0

## 0.1.11

### Patch Changes

- af6e349: NUTS max_depth is configurable for Julia, CmdStan, and browser Stan runs.
- Updated dependencies [af6e349]
  - @mcmcjs/core@0.14.2

## 0.1.10

### Patch Changes

- Updated dependencies [ffda437]
  - @mcmcjs/core@0.14.1

## 0.1.9

### Patch Changes

- Updated dependencies [8486d73]
  - @mcmcjs/core@0.14.0

## 0.1.8

### Patch Changes

- 7aad78a: Refuse an unobserved data entry inside the stan engine, so `mcmc fit` and every other entry point says why instead of only `mcmc run`
- Updated dependencies [7aad78a]
  - @mcmcjs/core@0.13.1
  - @mcmcjs/engine@0.6.1

## 0.1.7

### Patch Changes

- Updated dependencies [3a92e43]
  - @mcmcjs/core@0.13.0

## 0.1.6

### Patch Changes

- Updated dependencies [2ac2ead]
- Updated dependencies [2ac2ead]
  - @mcmcjs/core@0.12.0

## 0.1.5

### Patch Changes

- Updated dependencies [60ee073]
- Updated dependencies [eaae25c]
  - @mcmcjs/core@0.11.0

## 0.1.4

### Patch Changes

- ce4801f: The sampler's thin setting is passed through to CmdStan.
- Updated dependencies [ce4801f]
  - @mcmcjs/core@0.10.0

## 0.1.3

### Patch Changes

- Updated dependencies [c29759c]
  - @mcmcjs/core@0.9.0

## 0.1.2

### Patch Changes

- Updated dependencies [3376401]
  - @mcmcjs/core@0.8.0

## 0.1.1

### Patch Changes

- Updated dependencies [84fd81b]
  - @mcmcjs/engine@0.6.0

## 0.1.0

### Minor Changes

- 4cec81d: New package: the native Stan engine. Resolves a local CmdStan install (managed, `~/.cmdstan`, or `MCMCJS_CMDSTAN`), compiles models through CmdStan's make with content-hash caching, runs NUTS with one process per chain, streams per-chain progress and draw batches by tailing the CSVs, and writes the standard samples file and run record. `runSetup` provisions CmdStan from the official release tarball.
- 2d321f0: Full engine parity: `runPredict` draws posterior-predictive samples through CmdStan's generate_quantities (the model's generated quantities block re-runs per posterior draw and `[predict].targets` selects the kept variables), `listVersions`/`addVersion`/`removeVersion` manage installed CmdStan versions, and `runMatrix` fits one spec across several CmdStan versions.

### Patch Changes

- Updated dependencies [824bf3c]
- Updated dependencies [cd96f4d]
- Updated dependencies [84cfd6b]
  - @mcmcjs/core@0.7.0
