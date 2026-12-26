# 2026-12-22 · `docs/package-lock.json` on the version branches · The released docs still build with an Astro and a Vite that have critical advisories.

`pages.yml` builds each release's docs from its version branch. The branches
`0.5` to `0.13` lock Astro 6.3.7, Vite 7.3.3, and sharp 0.34.5
(GHSA-26w7-cxv4-gfx2 and CVE-2026-140097). GitHub reports alerts for main only,
so nothing shows this. The build reads only images and pages from this
repository and starts no development server, so the risk is low.
