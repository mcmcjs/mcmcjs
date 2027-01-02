---
"doodleppl": patch
---

The editor starts and keeps working when `localStorage` is full or blocked, where it used to stay on "Initializing". A graph opened from a `data:` URL no longer puts the whole document in the name of every stored entry, and graphs already stored that way are carried over.
