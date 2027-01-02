---
"@mcmcjs/julia": patch
---

JuliaBUGS models sampled with `MH` or `Gibbs` could return wrong results without a warning when two discrete parameters had to change together, because each was updated on its own and neither could move. Finite discrete parameters are now drawn together, exactly, which is also faster on models with many of them. A run now carries a warning when they are too strongly connected for that, or when a count or continuous parameter never changed. `MH` and `Gibbs` draws for the same seed can differ from earlier versions.
