---
"@mcmcjs/julia": patch
---

A fit with `onDraws` now ends with an error that names the chain when a streamed draw batch did not arrive. It used to report success with draws missing from the stream. The samples file was always complete. Fits whose model prints more than 64 MB keep their warnings and run details.
