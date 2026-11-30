+++
kind = "note"
packages = ["experimental/spegel"]
+++
The first deploy of `spegel` 0.8.2 restarts each Spegel pod once, because the image changes. Each pod keeps its key and rewrites its mirror configuration with the same content, so no node loses its mirror. You do not need to do anything.
