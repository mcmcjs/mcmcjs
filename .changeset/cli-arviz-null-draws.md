---
"mcmcjs": patch
---

Commands that read ArviZ JSON, such as `mcmc diagnose`, now treat a null draw as a missing value. They used to count it as 0.
