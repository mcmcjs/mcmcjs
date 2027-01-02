---
"@mcmcjs/engine": patch
---

A fit no longer loses streamed draws, progress or warmup checkpoints when the model prints to stderr without a newline, as a progress bar does. The record after the printed text used to be read as a log line.
