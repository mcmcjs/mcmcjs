---
"@mcmcjs/julia": patch
---

Update the shipped Julia environment to Turing 0.49.1, which fixes biased draws from the particle Gibbs (`PG`) sampler. Draws for the same seed can differ from earlier versions.
