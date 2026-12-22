+++
kind = "silent"
packages = ["experimental/immich"]
+++
Some apps, scripts, and pages that work with Immich 3.4.3 stop working with Immich 4.0.1, which `immich` now installs. Before you upgrade, update every Immich mobile app to version 3 or 4, because the server no longer supports version 2. Change scripts that call Immich's API to send JSON with `Content-Type: application/json`, and to set `allowUpload: true` when they create a shared link that accepts uploads. Shared links you already have keep their setting. Immich's v4 migration guide (https://immich.app/blog/v4-migration) lists the other API changes. The server now sends security headers by default, which stop other sites from showing Immich in a frame and stop the map from loading a custom style from another host. To keep the old behavior, set `env.IMMICH_HELMET_FILE = "false"` on the `immich` instance.
