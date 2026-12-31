---
"@mcmcjs/julia": patch
---

Streamed draws now carry the same columns as the samples file when a variable is missing from some draws, or when a variable shares its name with a sampler statistic. In the second case the statistic is written as `sampler_<name>`. Output a model prints to stdout now reaches `onLog`, without the driver's own provenance line.
