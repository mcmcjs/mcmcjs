---
"@mcmcjs/julia": minor
---

`runChains` continues several checkpointed Turing or JuliaBUGS NUTS chains in one Julia process, one after another or on threads. The model is loaded and compiled once instead of once per chain. Several chains are refused when the model file has a global variable that its code could change, because they would share it.
