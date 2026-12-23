# 2026-12-22 · `web/package-lock.json`, `docs/package-lock.json` · Vulnerability alerts for `domutils` and `css-what` wait for a new `svgo`.

`astro` uses `svgo` 4.1.0, the newest release, which needs `css-select` 6 and
`css-what` 7. The fixes are in `domutils` 4.1.0 and `css-what` 8.1.0, which
only `css-select` 7 accepts. An npm override would force versions that
`svgo` was not written for.

The risk is low: `svgo` runs only while the sites are built, on SVG files from
this repository, and the alerts are about hostile documents and selectors.
Update `svgo` in both folders once a release uses `css-select` 7.

The alert for `@hono/node-server` in `web/` is similar:
`@bunny.net/edgescript-sdk` 0.13.0, the newest release, needs version 1, and
the fix is in 2.1.3. It is a development dependency, and `web/bunny/main.mjs`
does not use the affected `serveStatic`.
