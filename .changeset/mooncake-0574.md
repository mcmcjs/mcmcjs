---
"@mcmcjs/julia": patch
---

Resolve the shipped Julia environment against Mooncake 0.5.74, whose gradients of `inv`, `det`, `logabsdet` and `\` on a dense matrix no longer drop the entries outside a triangle when the matrix is triangular, and whose gradient of `x^p` for two floats no longer goes through a complex logarithm.
