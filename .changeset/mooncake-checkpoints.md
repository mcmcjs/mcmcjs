---
"@mcmcjs/julia": patch
---

Turing NUTS fits that write checkpoints now work with Mooncake gradients. They used to fail when the first checkpoint was written.
