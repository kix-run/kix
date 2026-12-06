# 188: Hosting kix.run on Bunny

**Status:** Draft (analysis of a hosting test, 5 December 2026)
**Related:** `163_cli_install_versions_and_upgrades.md`, `.github/workflows/pages.yml`, `web/public/_worker.js`, `web/bunny/`

Cloudflare Pages and a Cloudflare Worker currently serve `kix.run`, the documentation, and the files that Kix and the install script download. To move hosting to an EU company and reduce the number of services that see visitor requests, we tested serving the same site from Bunny (`bunny.net`, BunnyWay d.o.o., Slovenia).

The real site build served byte for byte from Bunny, publishing switched the whole site at once, and rollback took 9 seconds. A middleware Edge Script (`web/bunny/`) reproduces the Cloudflare Worker and Cloudflare Pages behavior, and a parallel uploader (`web/bunny/upload.py`) cuts full-site uploads from about 8 minutes to under a minute. The main open items before migrating are authenticating analytics requests to `p.kix.run`, choosing a DNS setup, and deciding how to handle daily full-site deploys and browser cache headers.

## How Cloudflare serves the site today

- **Cloudflare Pages** serves `_site/`, which `.github/workflows/pages.yml` builds from the landing page (`web/`), the release metadata, and every docs version (`/docs/`, `/docs/main/`, `/docs/vX.Y/`). The most recent deploy held 5,732 files. Wrangler skips files it has already uploaded, so changing two files uploads only those two files.
- **The Cloudflare Worker** (`web/public/_worker.js`) handles five tasks:
  - Serves a docs page's `.md` file (or `/docs/llms.txt` at `/`) when a client sends `Accept: text/markdown`.
  - Redirects `/download/<version>/<file>` to the release archives on GitHub.
  - Forwards `/p/script.js` and `/p/event` to the analytics host (`p.kix.run`) with the visitor's IP address in `x-visitor-ip`.
  - Sets `Content-Type` and `Cache-Control` headers on `/install` and `/releases/*`.
  - Redirects legacy `/explanation/` and `/working-with-coding-agents/` docs paths from older releases to their current URLs.
- **`web/public/_headers`** sets `Content-Type` on `/install` and `Cache-Control` on `/releases/*` for requests that do not pass through the Worker.
- **Cloudflare DNS** hosts the `kix.run` zone and proxies `kix.run`, `media.kix.run` (homepage videos), and `p.kix.run` (analytics).
- **Preview deploys** publish to `<branch>.kix-run.pages.dev` when someone triggers `pages.yml` on another branch.

## Bunny equivalents

| Cloudflare today | On Bunny |
|---|---|
| Pages direct upload | Storage zone and pull zone managed with `bunny sites` (Bunny CLI, in public preview) |
| Cloudflare Worker | Middleware Edge Script on the pull zone, running before the cache |
| `_headers` | Middleware script or Edge Rules |
| Cloudflare DNS | Bunny DNS (free) |
| Preview deploys | A second Bunny site |

`bunny sites` uploads each deploy to its own `deploys/<id>/` folder in the storage zone. Publishing points an Edge Rule at that folder and purges the pull zone cache. The CLI tracks state in `_bunny/site.json` inside the storage zone, recording all deploys, the live deploy, and the previous live deploy. Running `bunny sites deployments publish <id>` switches traffic to any recorded deploy, so rollback uses the same command.

## Test setup and results

We created a test site on its `b-cdn.net` hostname with a storage zone, a pull zone, and a middleware script, using a scoped API key restricted to pull zones, storage zones, and Edge Scripts. We deployed three payloads in sequence:

1. **11 representative files** matching `kix.run`'s layout (folder `index.html` pages, `.md` pages, `llms.txt`, `/install`, the release index and its signature, and `404.html`) to check routing and headers.
2. **8,011 generated files (48 MB)** to measure upload throughput at `kix.run`'s scale.
3. **The real site build (2,455 files, 82 MB)**: the landing page, three docs versions built the same way `pages.yml` builds them, and the live release files.

### Serving and routing

- Folder URLs served their `index.html` at every path depth across all docs versions.
- All 2,455 files in the real build matched the local build byte for byte when fetched from Bunny (with each `index.html` requested at its folder URL).
- `web/bunny/check-site.py` passed against both the Bunny test site and live `kix.run`. It verifies Markdown content negotiation on `/`, `/docs/`, and `/docs/main/`; legacy-route, download, and trailing-slash redirects; `/install`; `/releases/index.json` and `/releases/index.json.sig` byte for byte against `kix.run`; search (`/docs/pagefind/pagefind.js`); `/docs/llms.txt`; root and docs `404` pages; `404` on `/_worker.js`; and Cloudflare Pages' default response headers.

Bunny storage alone differed from Cloudflare in four ways that the middleware script now handles:

| Cloudflare today | Bunny storage alone | Middleware script |
|---|---|---|
| Serves `.md` as `text/markdown` and `/install` as `text/plain` | Serves both as `application/octet-stream` | Sets `Content-Type` on both |
| Serves the nearest `404.html` above a missing path, giving each docs version its own 404 page | Serves the root `404.html` for every missing path | Fetches `<docs-root>/404.html` for missing paths under `/docs/` |
| Redirects `/docs/how-to` (308) to `/docs/how-to/` so relative links resolve | Serves `index.html` at both URLs | Redirects extensionless HTML URLs (308) to add a trailing slash |
| Adds `x-content-type-options`, `referrer-policy`, and `access-control-allow-origin: *` to every response | Omits all three headers | Adds all three headers |

### Publishing and rollback

Publishing switches the entire site at once. Polling `/releases/index.json` and `/releases/index.json.sig` every 500 ms from one location during a publish saw 12 responses from the old deploy and then 109 from the new one, and every index and signature pair matched. Rolling back with `bunny sites deployments publish --previous --force` took 9 seconds, and the next request served the previous deploy.

### Upload speed

`bunny sites deploy` uploads at most 8 files concurrently (`UPLOAD_CONCURRENCY = 8` in `packages/cli/src/commands/sites/uploader.ts`, with no flag to raise it). Each upload takes roughly 650 ms regardless of file size, so total time scales with file count. Because Bunny uploads every file into a new `deploys/<id>/` folder on each deploy, `bunny sites deploy` would take about 8 minutes on every deploy of the 5,732-file site, even when only one file changed.

| Uploader | Concurrent uploads | 8,011 files (48 MB) |
|---|---|---|
| `bunny sites deploy` | 8 | 657 s (12 files/s) |
| `web/bunny/upload.py` | 64 | 86 s (93 files/s) |
| `web/bunny/upload.py` | 128 | 48 s (166 files/s) |

With `web/bunny/upload.py --concurrency 128`, the 2,455-file real build (82 MB) uploaded in 21 seconds, and publishing took another 10 seconds. At that speed, uploading the full 5,732-file site takes under a minute.

`web/bunny/upload.py` replaces only the upload step. It hashes the local files, computes the same 12-character content hash ID as the Bunny CLI, skips uploading if a deploy with that hash already exists, sends each file's SHA-256 in `Checksum` for Bunny storage to verify, and writes the deploy record to `_bunny/site.json`. Afterward, `bunny sites deployments publish <id>` makes the deploy live, and the CLI's list, rollback, and prune commands work with it normally. The trade-off is relying on `_bunny/site.json`, which Bunny does not document. If Bunny adds a concurrency flag to `bunny sites deploy`, we can delete `upload.py`.

### Middleware script

`web/bunny/middleware.mjs` ports `web/public/_worker.js` to Bunny's middleware hooks, and `web/bunny/main.mjs` wires those hooks to the pull zone. `web/scripts/bunny-middleware.test.mjs` runs the same behavior suite as `worker.test.mjs` against a mock pull zone.

- **`onClientRequest`** runs before the cache lookup (using the pull zone's before-cache execution phase, currently in preview). It forwards `/p/script.js` and `/p/event` to `p.kix.run`, redirects `/download/<version>/<file>` to GitHub, and rewrites `Accept: text/markdown` requests on `/` and docs pages to `/docs/llms.txt` or the page's `.md` path. Because Bunny keys its cache on the rewritten path, HTML and Markdown responses stay in separate cache entries; requesting Markdown and then HTML twice in a row returned the right format every time.
- **`onClientResponse`** sets `Content-Type` and `Vary: Accept`, redirects `404` responses on legacy docs routes, and applies the four Pages compatibility behaviors in the table above.
- **`request.bunny.clientIp`** supplies the visitor's IPv4 or IPv6 address for `x-visitor-ip`. The script also sends the script secret `VISITOR_IP_KEY` in `x-visitor-ip-key`, and drops any `x-visitor-ip-key` the visitor sent.

### Browser cache times

Bunny's pull zone replaces every outgoing `Cache-Control` header, so Edge Rules set browser cache times, not the middleware script. `bunny sites` creates rules that give HTML and everything else `max-age=0`, and CSS, JavaScript, images, and fonts one day. The test added one rule of the same kind (`OverrideBrowserCacheTime`, 300 seconds, URL patterns `*/install` and `*/releases/v*/*`), so `/install` and the release files keep the five minutes they have on Cloudflare. The release index and its signature get `max-age=0` where Cloudflare sends `no-cache`. Both make the browser check every time, which keeps the two files from the same build.

One difference remains. A JavaScript file without a content hash in its name, such as `/docs/pagefind/pagefind.js`, stays in browsers for a day on Bunny and four hours on Cloudflare. Bunny's edge cache keeps every file until the next publish purges it.

### Media

`media.kix.run` holds the homepage tour videos, the docs videos, their posters, and their captions, under versioned paths. It sits behind Cloudflare today. The videos use `crossorigin="anonymous"` so their captions load, and `media.kix.run` allows only `https://kix.run` to read them. So on any other host, such as the test site, the browser refuses the video ("No video with supported format and MIME type found" in Firefox).

The test copied the 48 media files the site refers to (184 MB) into a second storage zone, behind a pull zone on Bunny's Volume network, and published a copy of the site that points at it. The video played with its captions in a browser. The media pull zone needed:

- Bunny's own CORS header turned off, because it answers `*` to every origin.
- One Edge Rule per allowed origin that sets `Access-Control-Allow-Origin` to that origin and exposes `Content-Length` and `Content-Range`, and one that adds `Vary: Origin`. The edge cache keeps the header of the first request, so an origin that is not allowed can see another origin's value. Browsers reject that mismatch.
- An Edge Rule that serves `.vtt` files as `text/vtt`. Storage serves them as `application/octet-stream`, and Firefox refuses captions of any other type.
- Browser and edge cache times of one year, which the versioned paths allow.

## Cost

Bunny's prices (bunny.net/pricing, December 2026):

| Item | Price |
|---|---|
| CDN traffic, Standard network | $0.01/GB from Europe and North America, $0.03 Asia and Oceania, $0.045 South America, $0.06 Middle East and Africa. No request fees. |
| CDN traffic, Volume network (10 locations) | $0.005/GB anywhere |
| Storage, Standard tier | $0.01/GB a month in one region. No fees for API requests or uploads, and no charge for traffic from storage to the CDN. |
| Edge Scripting | $0.20 per million requests and $0.02 per 1,000 s of CPU, billed in whole millions and whole 1,000 s, so at least $0.22 a month |
| DNS | Free up to 500 zones |
| Account | $1 a month minimum |

What kix.run sends, measured on the live site:

- A page view without video is about 0.1 to 0.2 MB compressed: the HTML, CSS, scripts, fonts, and a video poster image, in 8 to 11 requests.
- The six homepage tour videos total 15 MB, and the dependency graph explainer in the docs is 15 MB. The homepage videos load nothing until someone presses play.

| | Now | A launch day |
|---|---|---|
| Traffic | 2,200 visitors and 4,400 page views a month (500 and 1,000 a week) | 50,000 visitors and 100,000 page views in a day |
| Pages, with crawlers at five times the people | about 5 GB | about 20 GB |
| Video, if a third of visitors watch the tour | about 11 GB | about 250 GB |
| Video, if every visitor watches it | about 33 GB | about 750 GB |
| CDN traffic at about $0.015/GB (mostly Europe and North America) | $0.25 to $0.60 | $4 to $12 |
| Edge Scripting | $0.22 | $0.40 |
| Storage | under $0.05 | under $0.05 |

At today's traffic the bill is the $1 account minimum. A launch day costs a few dollars, and about $12 if every visitor watches every video. Media goes on the Volume network ($0.005/GB everywhere), which halves the video part. Bunny Stream is not needed: the videos are single MP4 files, not adaptive streams. Cloudflare charges nothing for this today.

Uploads cost nothing. Bunny charges no fee per upload or API request, so the number of files affects how long a deploy takes, not what it costs. Each deploy stores a full copy of the site (about 83 MB). Thirty unpruned daily deploys would hold 2.5 GB, about $0.03 a month.

### Limiting the bill

Bunny bills each GB and has no spending cap and no spending alert. A prepaid balance does not stop the bill: when it runs out, Bunny keeps serving, emails every day, and disables the account after four days. Auto-recharge, if it is on, tops up with no limit. Bunny's docs do not say whether it charges for attack traffic, so assume it does. Pulling the videos at a steady 1 Gbit/s moves about 11 TB a day, which costs about $55 a day on the Volume network and $110 a day on the Standard network in Europe.

Each pull zone has a monthly traffic cap, and reaching it takes the zone offline until the next billing cycle. A cap therefore turns a large bill into an outage of that zone, and an attacker can still stop the zone. The test zones now have these limits:

| Zone | Monthly cap | Requests per second per IP | Burst | Connections per IP |
|---|---|---|---|---|
| Site (Standard network) | 1 TB | 50 | 100 | 30 |
| Media (Volume network) | 2 TB | 20 | 50 | 10 |

Each cap is above the launch-day estimate in Cost, and together they hold the worst month to about $70 of traffic. Media has a zone of its own, so an attack on the videos stops only the videos. The per-IP limits stop one machine, not a botnet. With them in place, `web/bunny/check-site.py --stage` has to stay under 30 connections, or the extra connections stall until they time out (it uses 8).

A throwaway zone with a 200 MB cap showed how a cap behaves. It served 454 MB in half a minute. Bunny's statistics showed the traffic at once, but the counter the cap reads stayed at 0 for 21 minutes. It then jumped to 471 MB, and the zone stopped that minute, answering 403 with Bunny's "Domain suspended or not configured" page. So a zone serves past its cap for about 20 minutes. At 1 Gbit/s that is about 150 GB more, under $1.50 at Bunny's rates. Raising the cap through the API turned the zone back on at once, so a real spike that reaches the cap needs one API call.

Bunny sends no alert before a zone reaches its cap, so our monitoring should read each zone's `MonthlyBandwidthUsed` from the API and alert at a quarter and at half of the cap.

## Migration steps

1. **Create the production site.** Run `bunny sites create`, set the zone's traffic cap and per-IP limits from Limiting the bill, attach `kix.run` as a custom hostname, attach the middleware script with its execution phase set to run before the cache, and add the five-minute Edge Rule from Browser cache times.
2. **Update `pages.yml`.** Keep the build and staging steps as they are. Replace the Wrangler step with `web/bunny/upload.py` followed by `bunny sites deployments publish`, and bundle and run `bunny scripts deploy` when `web/bunny/` changes. Store a scoped Bunny API key limited to the site's storage zone, pull zone, and Edge Script. `pages.yml` runs on self-hosted Spindle runners (ephemeral GCE VMs). The scoped key can be restricted by IP only if those Spindle VMs reach Bunny from a fixed address, which is not yet known.
3. **Authenticate analytics requests.** Today `p.kix.run` trusts `x-visitor-ip` only from Cloudflare's fixed Worker IP. Bunny's Edge Scripts connect from many edge IPs, so the trust check becomes a shared secret. Generate a random key, store it as the script secret `VISITOR_IP_KEY`, and give it to `p.kix.run`. There, Caddy trusts `X-Visitor-IP` when `X-Visitor-IP-Key` matches the key (keeping the Cloudflare address rule until the move), and removes `X-Visitor-IP-Key` before forwarding to Plausible. A list of Bunny's edge addresses was the alternative, but Bunny changes that list, and every Bunny customer's scripts share those addresses.
4. **Move the media.** Copy the media bucket into a storage zone behind a Volume network pull zone set up as in Media, attach `media.kix.run`, and allow only `https://kix.run`.
5. **Move DNS.** Either move the `kix.run` zone to Bunny DNS or keep the zone on Cloudflare with unproxied DNS records pointing at the Bunny pull zone. `p.kix.run` also sits behind the Cloudflare proxy today and needs its own record.
6. **Create a preview site.** Set up a second Bunny site, publish branch previews to it from `pages.yml`, and add its hostname to the media CORS rules so its videos play.
7. **Verify deploys before publishing to production.** Run `web/bunny/check-site.py --stage _site` against the preview site to check routes, headers, and every staged file before publishing to `kix.run`.
8. **Retire Cloudflare.** Delete `web/public/_worker.js`, `web/public/_headers`, and the Cloudflare Pages project once `kix.run` is live on Bunny.

## Open questions

1. **Uploader.** Should we keep `web/bunny/upload.py` (which depends on Bunny's undocumented `_bunny/site.json` state file) or ask Bunny to add a concurrency flag to `bunny sites deploy` so we can drop the script?
2. **Daily full uploads.** `pages.yml` runs every day to sign a fresh release index and deploys the whole site to publish it. On Bunny, each daily run uploads every file again (under a minute) and stores another full copy of the site until old deploys are pruned. Is that acceptable as-is?
3. **DNS provider.** Should we move the `kix.run` zone to Bunny DNS, or leave DNS at Cloudflare with unproxied records (which keeps Cloudflare in the request path for DNS lookups)?
4. **Release archive hosting.** Should `/download/<version>/<file>` continue redirecting to GitHub Releases, or serve release archives from a Bunny storage zone? Kix verifies every archive against the signed `SHA256SUMS`, so either storage host is safe.
5. **Preview features on Bunny.** Bunny marks both `bunny sites` and before-cache middleware execution as previews, so their behavior or CLI interface could change. Are we comfortable depending on them now?

Decided on 6 December 2026: the shared secret for analytics trust, five minutes of browser cache for `/install` and the release files, the Volume network for all media, and keeping the site and the media on Bunny with traffic caps and per-IP limits on every zone. Serving media from a Lithus server with unmetered traffic (Hetzner and OVHcloud include it on dedicated servers) would remove the bill risk, and stays the fallback if the caps are not enough.
