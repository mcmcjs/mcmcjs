---
"@mcmcjs/julia": patch
---

Update the shipped Julia environment to JuliaBUGS 0.18.6. NUTS and HMC fits now start from the initial values that the model file passes to `JuliaBUGS.compile`, which they used to ignore, and a fit that finds no valid starting point stops with an error instead of returning chains that never moved. Large auto-marginalized models such as Cervix no longer overflow the stack, and ForwardDiff works on models such as Jaws, where a `dmnorm`, `dmt` or `dwish` matrix depends on the parameters. Draws for the same seed can differ from earlier versions.
