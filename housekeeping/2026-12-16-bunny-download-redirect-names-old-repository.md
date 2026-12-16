# 2026-12-16 · `web/bunny/middleware.mjs` · The Bunny site redirects downloads to `kix-run/kix-releases`, but the Cloudflare Worker redirects them to `kix-run/kix`.

`DOWNLOAD_ORIGIN` differs between `web/bunny/middleware.mjs:23` and `web/public/_worker.js:45`. kix.run is served by Bunny now, so `/download/<version>/<file>` goes to the old repository. That works only while releases are still copied there. `web/bunny/check-site.py:160` expects the old address, so the check does not catch it. The two files repeat the same routing logic by hand, and a change to one does not reach the other.
