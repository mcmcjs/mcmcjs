---
"@mcmcjs/julia": patch
---

Turing models sampled with `Gibbs` now draw the finite discrete parameters in `MH` blocks from their exact distribution. Before, `MH` rarely accepted a new value for a vector of labels, and two parameters in separate blocks that had to change together kept their starting values in every draw, with no warning. A fit stops with an error when the parameters are too strongly connected to draw together. Draws for the same seed can differ from earlier versions.
