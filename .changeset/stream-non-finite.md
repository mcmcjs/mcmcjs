---
"@mcmcjs/julia": patch
---

Turing fits that stream draws failed with `Inf not allowed to be written in JSON spec` when a parameter or sampler statistic was not finite. The value now streams as null, the same as in the samples file, and reads back as NaN.
