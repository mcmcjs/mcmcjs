---
"@mcmcjs/julia": patch
---

Turing fits that would silently ignore data now stop with an error that names the variable. This covers data read into a variable with another name (`y = data["obs"]; y[i] ~ ...`), a transformed local that shares its name with a data key, and a model variable `N` that the row count of the data would fix.
