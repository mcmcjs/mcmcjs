---
"@mcmcjs/julia": patch
---

Pointwise log-likelihoods, LOO and posterior predictions now work for a Turing model that samples a parameter one element at a time, as in `theta[i] ~ Normal(mu, tau)`, or has a null outcome. Before, they failed with a `convert` error. Nested names such as `y[2][1]` also work. Predictions now stop with an error when the fitted values do not fit the model, instead of drawing that parameter from its prior.
