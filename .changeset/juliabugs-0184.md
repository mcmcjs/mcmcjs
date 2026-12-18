---
"@mcmcjs/julia": patch
---

Resolve the shipped Julia environment against JuliaBUGS 0.18.4, where `step(0)` is 1, `rank` and `logfact` match BUGS, `dgev` no longer rejects valid parameters, and auto-marginalized fits no longer reserve a million cache entries on every evaluation or sum the model out again for every recovered latent.
