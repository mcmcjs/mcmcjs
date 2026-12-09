---
"@mcmcjs/julia": patch
---

Resolve the shipped Julia environment against JuliaBUGS 0.18.3, which keeps only complete initial values, no longer reads values from a previous evaluation in generated loops, sums multinomial latents out under auto-marginalization, and gives `dlogis`, `ddexp` and `dpar` their BUGS parameterizations.
