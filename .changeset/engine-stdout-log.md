---
"@mcmcjs/engine": patch
---

`createFitRunner` now passes stdout lines to `onLog`. A character that arrives split across two chunks of output stays whole.
