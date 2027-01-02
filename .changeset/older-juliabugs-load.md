---
"@mcmcjs/julia": patch
---

Fits with Turing pinned to 0.43, 0.44 or 0.45 start again. A JuliaBUGS model in a project whose JuliaBUGS is too old now fails with an error that names the version it needs. Gibbs with discrete parameters needs JuliaBUGS 0.17.1: on older versions such a parameter could keep its starting value in every draw.
