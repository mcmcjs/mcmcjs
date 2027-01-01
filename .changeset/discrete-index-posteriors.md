---
"@mcmcjs/julia": patch
---

Pointwise log-likelihoods, LOO, observed values and posterior predictions now work for a Turing model that uses a discrete parameter as an index, as in `m[z[i]]`, or a `Bernoulli` one as a condition. Before, they failed with errors such as `invalid index: 1.0 of type Float64`.
