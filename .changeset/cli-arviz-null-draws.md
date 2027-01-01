---
"mcmcjs": patch
---

Commands that read ArviZ JSON, such as `mcmc diagnose`, counted a null draw as 0 instead of a missing value.
