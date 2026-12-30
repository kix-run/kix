+++
kind = "changed"
packages = ["experimental/metabase"]
+++

`metabase` signs its sessions with the encryption key. Everybody has to sign in again once after the update. To use another key, set `env.MB_SESSION_SECRET_KEY`; a value that is already there stays.
