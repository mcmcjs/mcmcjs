---
"@mcmcjs/core": patch
---

`parseArvizJson` and `fromChainArrays` now read a null draw as NaN. They used to read it as 0.
