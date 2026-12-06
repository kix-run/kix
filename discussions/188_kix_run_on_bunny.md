# 188: Hosting kix.run on Bunny

**Status:** Draft (hosting test on 5 December 2026; decisions recorded 6 December 2026)
**Related:** `163_cli_install_versions_and_upgrades.md`, `.github/workflows/pages.yml`, `web/public/_worker.js`, `web/bunny/`

Cloudflare Pages and a Cloudflare Worker currently serve `kix.run`, the documentation, and the files that Kix and the install script download, while `media.kix.run` serves the site's videos behind Cloudflare. To move hosting to an EU company and reduce the number of services that see visitor requests, we tested serving both from Bunny (`bunny.net`, BunnyWay d.o.o., Slovenia).

The real site build served byte for byte from Bunny, publishing switched the whole site at once, and rollback took 9 seconds. A middleware Edge Script (`web/bunny/`) reproduces the Cloudflare Worker and Cloudflare Pages behavior, and a parallel uploader (`web/bunny/upload.py`) cuts full-site uploads from about 8 minutes to under a minute. At current traffic, hosting both `kix.run` and `media.kix.run` on Bunny costs the $1 monthly account minimum, with pull-zone bandwidth caps and per-IP limits bounding worst-case spend. Before migrating, we still need to choose a DNS provider, decide where to store release archives, and decide whether to rely on `upload.py`, daily full-site uploads, and Bunny's preview features.

## How Cloudflare serves the site today

- **Cloudflare Pages** serves `_site/`, which `.github/workflows/pages.yml` builds from the landing page (`web/`), the release metadata, and every docs version (`/docs/`, `/docs/main/`, `/docs/vX.Y/`). The most recent deploy held 5,732 files. Wrangler skips files it has already uploaded, so changing two files uploads only those two files.
- **The Cloudflare Worker** (`web/public/_worker.js`) handles five tasks:
  - Serves a docs page's `.md` file (or `/docs/llms.txt` at `/`) when a client sends `Accept: text/markdown`.
  - Redirects `/download/<version>/<file>` to the release archives on GitHub.
  - Forwards `/p/script.js` and `/p/event` to the analytics host (`p.kix.run`) with the visitor's IP address in `x-visitor-ip`.
  - Sets `Content-Type` and `Cache-Control` headers on `/install` and `/releases/*`.
  - Redirects legacy `/explanation/` and `/working-with-coding-agents/` docs paths from older releases to their current URLs.
- **`web/public/_headers`** sets `Content-Type` on `/install` and `Cache-Control` on `/releases/*` for requests that do not pass through the Worker.
- **Cloudflare DNS** hosts the `kix.run` zone and proxies `kix.run`, `media.kix.run` (homepage and docs videos), and `p.kix.run` (analytics).
- **Preview deploys** publish to `<branch>.kix-run.pages.dev` when someone triggers `pages.yml` on another branch.

## Bunny equivalents

| Cloudflare today | On Bunny |
|---|---|
| Pages direct upload | Storage zone and pull zone managed with `bunny sites` (Bunny CLI, in public preview) |
| Cloudflare Worker | Middleware Edge Script on the pull zone, running before the cache |
| `_headers` | Middleware script (`Content-Type`) and Edge Rules (`Cache-Control`) |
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
- `web/bunny/check-site.py` passed against both the Bunny test site and live `kix.run`. It checks Markdown content negotiation (on `/`, `/docs/`, `/docs/main/`, and a docs page), legacy-route, download, and trailing-slash redirects, root and docs `404` pages, `404` on `/_worker.js`, and Cloudflare Pages' default response headers. It also verifies `/install`, `/docs/pagefind/pagefind.js`, `/docs/llms.txt`, and byte-for-byte matches against `kix.run` for `/releases/index.json` and `/releases/index.json.sig`.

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
- **Analytics IP forwarding** (in `onClientRequest`) copies `request.bunny.clientIp` (IPv4 or IPv6) into `x-visitor-ip`, sends the `VISITOR_IP_KEY` script secret in `x-visitor-ip-key`, and strips any `x-visitor-ip-key` header sent by the visitor.

### Browser cache times

Bunny's pull zone replaces every outgoing `Cache-Control` header. `bunny sites` sets `CacheControlPublicMaxAgeOverride` to `0` on the pull zone, giving HTML and every other file `max-age=0`, and creates one Edge Rule that sets a browser cache time of one day on CSS, JavaScript, images, and fonts (by file extension). Our test added a second Edge Rule (`OverrideBrowserCacheTime`, 300 seconds) for `*/install` and `*/releases/v*/*`, which preserves the 5-minute browser cache that `/install` and per-release checksum files use on Cloudflare. `/releases/index.json` and `/releases/index.json.sig` fall under the `max-age=0` default (where Cloudflare sends `no-cache`); either header forces browsers to revalidate on every request so the index and its signature always come from the same deploy.

Bunny's edge cache holds all files until the next publish purges the pull zone. In browsers, unhashed JavaScript files such as `/docs/pagefind/pagefind.js` stay cached for 24 hours on Bunny instead of 4 hours on Cloudflare.

### Media

`media.kix.run` serves the homepage tour videos, docs videos, poster images, and caption files from versioned paths behind Cloudflare. The `<video>` elements set `crossorigin="anonymous"` so that their captions load; that attribute makes the browser apply CORS to the media files. `media.kix.run` allows only the origin `https://kix.run`, so on any other origin, such as a preview or test hostname, the browser refuses the files and the videos do not play (Firefox reports "No video with supported format and MIME type found").

We copied all 48 referenced media files (184 MB) into a second Bunny storage zone fronted by a Volume network pull zone, and published a test copy of the site pointing at it. Videos and captions played in a browser once the media pull zone was configured with:

- **Built-in CORS headers disabled**, because Bunny's default sends `Access-Control-Allow-Origin: *` to every origin.
- **Per-origin CORS Edge Rules:** one rule per allowed origin setting `Access-Control-Allow-Origin` to that origin and exposing `Content-Length` and `Content-Range`, plus a rule adding `Vary: Origin`. Because Bunny's edge cache stores the response headers from the first request, an unallowed origin can receive a cached `Access-Control-Allow-Origin` header naming an allowed origin; browsers still reject the response because the origin does not match.
- **Caption MIME type:** an Edge Rule setting `Content-Type: text/vtt` on `.vtt` files. Bunny storage serves `.vtt` as `application/octet-stream`, which Firefox refuses for captions.
- **1-year browser and edge cache TTLs**, safe because media paths are versioned.

## Cost

Bunny's prices (`bunny.net/pricing`, December 2026):

| Item | Price |
|---|---|
| CDN traffic, Standard network | $0.01/GB in Europe and North America, $0.03/GB in Asia and Oceania, $0.045/GB in South America, $0.06/GB in the Middle East and Africa; no request fees |
| CDN traffic, Volume network (10 locations) | $0.005/GB globally |
| Storage, Standard tier | $0.01/GB per month in one region; no upload, API request, or storage-to-CDN transfer fees |
| Edge Scripting | $0.20 per million requests and $0.02 per 1,000 CPU seconds, rounded up to whole units ($0.22/month minimum when active) |
| DNS | Free up to 500 zones |
| Account | $1/month minimum |

Measured payload sizes on live `kix.run`:

- A page view without video transfers 0.1 to 0.2 MB compressed across 8 to 11 requests (HTML, CSS, scripts, fonts, and a video poster image).
- The six homepage tour videos total 15 MB, and the dependency graph explainer in the docs is 15 MB. Homepage videos download nothing until a visitor presses play.

| | Current monthly traffic | Launch-day spike |
|---|---|---|
| Visitors and page views | 2,200 visitors, 4,400 page views/month (500 and 1,000/week) | 50,000 visitors, 100,000 page views/day |
| Page assets (including 5x human traffic for crawlers) | ~5 GB | ~20 GB |
| Video (one-third of visitors watch the tour) | ~11 GB | ~250 GB |
| Video (all visitors watch the tour) | ~33 GB | ~750 GB |
| CDN bandwidth at ~$0.015/GB Standard (mostly Europe and North America) | $0.25 to $0.60 | $4 to $12 |
| Edge Scripting | $0.22 | $0.40 |
| Storage | under $0.05 | under $0.05 |

At current traffic, the total bill is Bunny's $1 monthly minimum. A launch-day spike costs a few dollars, or about $12 if every visitor watches every video. Serving `media.kix.run` from the Volume network ($0.005/GB globally, half the Europe and North America Standard rate) cuts the video portion further. Because the videos are plain MP4 files, standard storage and CDN delivery work without Bunny Stream. Cloudflare currently serves all of this at no cost.

Bunny charges nothing for uploads or API requests, so file count affects only deploy duration. Each deploy stores a full copy of the site (about 83 MB); keeping 30 daily deploys unpruned uses about 2.5 GB of storage ($0.03/month).

### Limiting the bill

Bunny bills per gigabyte and offers no account-level spending cap or billing alert. Using a prepaid balance does not cap spend either: once the balance runs out, Bunny keeps serving traffic, sends daily warning emails, and suspends the account after four days. Enabling auto-recharge tops up the balance with no ceiling. Bunny's documentation does not state whether attack traffic is billed, so we assume it is. Saturating video downloads at 1 Gbit/s transfers about 11 TB/day, which costs roughly $55/day on the Volume network or $110/day on the Standard network in Europe.

Each pull zone supports a monthly bandwidth cap that suspends the zone until the next billing cycle once reached. A bandwidth cap trades an unbounded bill for a zone outage if an attacker floods the site. The test pull zones use these limits:

| Zone | Monthly cap | Requests per second per IP | Burst | Connections per IP |
|---|---|---|---|---|
| Site (Standard network) | 1 TB | 50 | 100 | 30 |
| Media (Volume network) | 2 TB | 20 | 50 | 10 |

Both caps sit well above the launch-day estimates above and bound worst-case monthly traffic charges to roughly $70. Isolating `media.kix.run` in its own pull zone ensures a flood against video files stops only video playback while `kix.run`, the docs, and release metadata stay online. Per-IP rate and connection limits block single-host floods, though a distributed botnet can still exhaust a zone's monthly cap. Because the site pull zone limits each IP to 30 concurrent connections (extra connections stall until they time out), `web/bunny/check-site.py --stage` defaults to 8 connections.

Testing a throwaway pull zone with a 200 MB cap showed roughly 20 minutes of enforcement lag. After serving 454 MB in 30 seconds, Bunny's analytics reported the traffic immediately, whereas the quota counter stayed at 0 for 21 minutes before jumping to 471 MB and suspending the zone in the same minute (returning HTTP 403 with Bunny's "Domain suspended or not configured" page). During a 20-minute overrun at 1 Gbit/s, a zone serves roughly 150 GB of extra traffic, costing under $1.50 at Bunny's rates. Raising the cap via the Bunny API restored the zone immediately, so recovering from a legitimate traffic spike takes a single API call.

Because Bunny sends no alert before suspending a zone at its cap, our monitoring should poll each pull zone's `MonthlyBandwidthUsed` from the Bunny API and alert at 25% and 50% of the cap.

## Migration steps

1. **Create the production site.** Run `bunny sites create`, apply the 1 TB monthly cap and per-IP limits from [Limiting the bill](#limiting-the-bill), attach `kix.run` as a custom hostname, attach the middleware script in the before-cache execution phase, and add the 300-second `OverrideBrowserCacheTime` Edge Rule for `*/install` and `*/releases/v*/*`.
2. **Update `pages.yml`.** Keep the build and staging steps unchanged. Replace the Wrangler upload step with `web/bunny/upload.py` followed by `bunny sites deployments publish`, and bundle and run `bunny scripts deploy` whenever `web/bunny/` changes. Store a scoped Bunny API key restricted to the site's storage zone, pull zone, and Edge Script. Because `pages.yml` runs on ephemeral GCE VMs managed by Spindle, that key can be IP-restricted only if Spindle VMs egress from a fixed IP (not yet verified).
3. **Authenticate analytics requests.** Today `p.kix.run` trusts `x-visitor-ip` only from Cloudflare's fixed Worker IP. Because Bunny Edge Scripts connect from rotating edge IPs shared across all Bunny customers, switch to a shared secret: generate a random key, store it as the script secret `VISITOR_IP_KEY`, and configure Caddy on `p.kix.run` to trust `X-Visitor-IP` when `X-Visitor-IP-Key` matches (keeping the Cloudflare IP rule until cutover) and strip `X-Visitor-IP-Key` before forwarding to Plausible.
4. **Move the media.** Copy the media bucket into a Bunny storage zone behind a Volume network pull zone configured as in [Media](#media), attach `media.kix.run`, and allow `https://kix.run` (plus the preview hostname from step 6).
5. **Move DNS.** Either transfer the `kix.run` zone to Bunny DNS or keep DNS on Cloudflare with unproxied records pointing at the Bunny pull zones. `p.kix.run` is also proxied through Cloudflare today and needs a direct DNS record.
6. **Create a preview site.** Set up a second Bunny site, publish branch previews to it from `pages.yml`, and add its hostname to the media pull zone's CORS Edge Rules so preview videos play.
7. **Verify deploys before publishing to production.** Run `web/bunny/check-site.py --stage _site` against the preview site to check routes, headers, and every staged file before publishing to `kix.run`.
8. **Retire Cloudflare.** Once `kix.run` is live on Bunny, delete `web/public/_worker.js`, `web/public/_headers`, and the Cloudflare Pages project.

## Decisions (6 December 2026)

- Authenticate analytics requests to `p.kix.run` with the `VISITOR_IP_KEY` shared secret.
- Keep a 5-minute browser cache TTL on `/install` and `/releases/v*/*`.
- Serve all `media.kix.run` files from Bunny's Volume network.
- Host both `kix.run` and `media.kix.run` on Bunny with monthly bandwidth caps and per-IP rate and connection limits on every pull zone. If those caps prove insufficient, the fallback is serving `media.kix.run` from a Lithus dedicated server with unmetered bandwidth (included by Hetzner and OVHcloud), which removes per-GB bandwidth risk.

## Open questions

1. **Uploader.** Should we keep `web/bunny/upload.py` (which depends on Bunny's undocumented `_bunny/site.json` state file) or ask Bunny to add a concurrency flag to `bunny sites deploy` so we can drop the script?
2. **Daily full uploads.** `pages.yml` runs every day to sign a fresh release index and deploys the whole site to publish it. On Bunny, each daily run uploads every file again (under a minute) and stores another full copy of the site until old deploys are pruned. Is that acceptable as-is?
3. **DNS provider.** Should we move the `kix.run` zone to Bunny DNS, or leave DNS at Cloudflare with unproxied records (which keeps Cloudflare in the request path for DNS lookups)?
4. **Release archive hosting.** Should `/download/<version>/<file>` continue redirecting to GitHub Releases, or serve release archives from a Bunny storage zone? Kix verifies every archive against the signed `SHA256SUMS`, so either storage host is safe.
5. **Preview features on Bunny.** Bunny marks both `bunny sites` and before-cache middleware execution as previews, so their behavior or CLI interface could change. Are we comfortable depending on them now?
