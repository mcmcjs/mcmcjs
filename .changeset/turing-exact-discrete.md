---
"@mcmcjs/julia": minor
---

Turing models sampled with `Gibbs` now draw the finite discrete parameters in `MH` blocks by evaluating the model at each value, and parameters found to depend on each other are drawn together from their exact conditional distribution. Before, `MH` rarely accepted a new value for a vector of labels, and two parameters in separate blocks that had to change together kept their starting values in every draw, with no warning. A fit now stops with an error when more than 5,000 combinations of values have to be drawn together, and a run carries a warning when a dependence turns up only after the warmup, or when a discrete parameter never changed within a chain but differs between chains. Draws for the same seed can differ from earlier versions.
