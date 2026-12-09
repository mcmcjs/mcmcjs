---
"@mcmcjs/diagnostics": patch
---

`rhat`, `essBulk` and `essTail` returned NaN, and `diagnoseChains` reported `varies: false`, for a well-mixed discrete variable whenever every split chain started on the same value.
