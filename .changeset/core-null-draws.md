---
"@mcmcjs/core": patch
---

`parseArvizJson` and `fromChainArrays` read a null draw as 0 instead of NaN.
