---
"@mcmcjs/julia": patch
---

A Turing model that reads its data in the body now samples a null outcome. Before, the first value drawn for it was kept in the data and counted as an observation, which shifted the other parameters.
