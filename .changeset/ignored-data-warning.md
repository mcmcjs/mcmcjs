---
"@mcmcjs/core": patch
"@mcmcjs/engine": patch
"@mcmcjs/julia": patch
"mcmcjs": patch
---

A Turing fit now warns when the model samples a variable that holds data instead of observing it. The warning is printed by `mcmc run`, `mcmc fit`, `mcmc sbc` and `mcmc show`, and saved as `warnings` in the run record and the JSON output.
