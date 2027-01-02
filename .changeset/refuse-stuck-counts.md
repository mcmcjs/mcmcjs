---
"@mcmcjs/julia": patch
---

JuliaBUGS fits with `Slice`, `NUTS`, `HMC` or `HMCDA` and a discrete parameter that cannot be summed out, such as a `dpois` count, now stop with an error that names it. They could return draws where that parameter, or even every parameter, kept its starting value, with no warning.
