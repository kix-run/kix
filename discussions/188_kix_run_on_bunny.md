# 188: Hosting kix.run on Bunny

**Status:** Accepted (tested 5 December 2026; decided 7 December 2026)
**Related:** `163_cli_install_versions_and_upgrades.md`, `.github/workflows/pages.yml`, `web/public/_worker.js`, `web/bunny/`, the monorepo's `kix-run` Terraform component

Today, Cloudflare Pages and a Cloudflare Worker serve `kix.run` (the landing page, the documentation, and the files that Kix and the install script download), while `media.kix.run` serves the site's videos behind Cloudflare. To move hosting to an EU company and reduce how many services see visitor requests, we tested serving both domains from Bunny (`bunny.net`, BunnyWay d.o.o., Slovenia).

In the test, Bunny served the production site build byte for byte. Publishing switched the whole site at once, and rolling back took 9 seconds. A middleware Edge Script (`web/bunny/`) reproduces the Cloudflare Worker and Cloudflare Pages behavior, and a parallel uploader (`web/bunny/site.py`) cuts full-site uploads from about 8 minutes to under a minute. At current traffic, hosting both `kix.run` and `media.kix.run` on Bunny costs the $1 monthly account minimum, and monthly bandwidth caps plus per-IP rate limits on each pull zone cap the worst-case bill. On 7 December 2026, we decided to migrate. Terraform creates the Bunny resources; [Migration steps](#migration-steps) gives the rollout order.

## How Cloudflare serves the site today

- **Cloudflare Pages** serves `_site/`, which `.github/workflows/pages.yml` builds from the landing page (`web/`), the release metadata, and every docs version (`/docs/`, `/docs/main/`, `/docs/vX.Y/`). The most recent deploy contained 5,732 files. Wrangler skips files it has already uploaded, so changing two files uploads only those two files.
- **The Cloudflare Worker** (`web/public/_worker.js`) handles five tasks:
  - Serves a docs page's `.md` file (or `/docs/llms.txt` at `/`) when a client sends `Accept: text/markdown`.
  - Redirects `/download/<version>/<file>` to the release archives on GitHub.
  - Forwards `/p/script.js` and `/p/event` to the analytics host (`p.kix.run`) with the visitor's IP address in `x-visitor-ip`.
  - Sets `Content-Type` and `Cache-Control` headers on `/install` and `/releases/*`.
  - Redirects legacy `/explanation/` and `/working-with-coding-agents/` docs paths from older releases to their current URLs.
- **`web/public/_headers`** sets `Content-Type` on `/install` and `Cache-Control` on `/releases/*` for requests that do not pass through the Worker.
- **Cloudflare DNS** hosts the `kix.run` zone and proxies `kix.run`, `media.kix.run` (homepage and docs videos), and `p.kix.run` (analytics).
- **Preview deploys** publish to `<branch>.kix-run.pages.dev` when `pages.yml` runs manually on a feature branch.

## Bunny equivalents

| Cloudflare today | On Bunny |
|---|---|
| Pages direct upload | Storage zone and pull zone created by Terraform; uploaded and published by `web/bunny/site.py` |
| Cloudflare Worker | Middleware Edge Script on the pull zone, running before the cache |
| `_headers` | Middleware script (`Content-Type`) and Edge Rules (`Cache-Control`) |
| Cloudflare DNS | Bunny DNS (free) |
| Preview deploys | A second Bunny site |

Each deploy is uploaded to its own `deploys/<id>/` folder in the storage zone. Publishing points an Edge Rule on the pull zone at that folder and purges the pull zone cache; rolling back points the rule at an earlier deploy. Our initial test used Bunny's CLI (`bunny sites`), which tracks all deploys, the live deploy, and the previous live deploy in `_bunny/site.json` inside the storage zone and switches traffic with `bunny sites deployments publish <id>`. Production does not use `bunny sites`: Terraform creates the zones, and `web/bunny/site.py` uploads and publishes deploys directly (see [Upload speed](#upload-speed)).

## Test setup and results

We created a test site on a `b-cdn.net` hostname with a storage zone, a pull zone, and a middleware script, using a scoped API key restricted to pull zones, storage zones, and Edge Scripts. We deployed three payloads in sequence:

1. **11 representative files** matching `kix.run`'s layout (folder `index.html` pages, `.md` pages, `llms.txt`, `/install`, the release index and its signature, and `404.html`) to check routing and headers.
2. **8,011 generated files (48 MB)** to measure upload throughput at `kix.run`'s scale.
3. **The real site build (2,455 files, 82 MB)**: the landing page, three docs versions built the same way `pages.yml` builds them, and the live release files.

### Serving and routing

- Folder URLs served their `index.html` at every path depth across all docs versions.
- All 2,455 files in the real build matched the local build byte for byte when fetched from Bunny (with each `index.html` requested at its folder URL).
- `web/bunny/check-site.py` passed against both the Bunny test site and live `kix.run`. It checks Markdown content negotiation (on `/`, `/docs/`, `/docs/main/`, and a docs page); redirects for legacy routes, downloads, and missing trailing slashes; root and docs `404` pages; `404` on `/_worker.js`; and Cloudflare Pages' default response headers. It also checks `/install`, `/docs/pagefind/pagefind.js`, and `/docs/llms.txt`, and verifies that `/releases/index.json` and `/releases/index.json.sig` match `kix.run` byte for byte.

Bunny storage alone differed from Cloudflare in four ways that the middleware script now handles:

| Cloudflare today | Bunny storage alone | Middleware script |
|---|---|---|
| Serves `.md` as `text/markdown` and `/install` as `text/plain` | Serves both as `application/octet-stream` | Sets `Content-Type` on both |
| Serves the nearest `404.html` above a missing path, giving each docs version its own 404 page | Serves one 404 page for every missing path | Fetches `<docs-root>/404.html` for missing paths under `/docs/`, and `/404.html` elsewhere |
| Redirects `/docs/how-to` (308) to `/docs/how-to/` so relative links resolve | Serves `index.html` at both URLs | Redirects extensionless HTML URLs (308) to add a trailing slash |
| Adds `x-content-type-options`, `referrer-policy`, and `access-control-allow-origin: *` to every response | Omits all three headers | Adds all three headers |

### Publishing and rollback

Publishing switches the entire site at once. During a publish, we polled `/releases/index.json` and `/releases/index.json.sig` every 500 ms from one location: we received 12 responses from the old deploy followed by 109 from the new one, and every index matched its signature. Rolling back with `bunny sites deployments publish --previous --force` took 9 seconds, and the next request served the previous deploy.

### Upload speed

`bunny sites deploy` uploads at most 8 files concurrently (`UPLOAD_CONCURRENCY = 8` in `packages/cli/src/commands/sites/uploader.ts`, with no flag to raise it). Each upload takes roughly 650 ms regardless of file size, so total time scales with file count. Because Bunny uploads every file into a new `deploys/<id>/` folder on each deploy, `bunny sites deploy` would take about 8 minutes on every deploy of the 5,732-file site, even when only one file changed.

| Uploader | Concurrent uploads | 8,011 files (48 MB) |
|---|---|---|
| `bunny sites deploy` | 8 | 657 s (12 files/s) |
| `upload.py` (test script) | 64 | 86 s (93 files/s) |
| `upload.py` (test script) | 128 | 48 s (166 files/s) |

With 128 concurrent uploads, the 2,455-file real build (82 MB) uploaded in 21 seconds, and publishing took another 10 seconds. At that speed, uploading the full 5,732-file site takes under a minute.

The test's `upload.py` recorded deploys in `bunny sites`' undocumented `_bunny/site.json` state file. `web/bunny/site.py` replaces it without a state file, uploading the 2,455-file build to the test site in 19 seconds:

- `upload` uploads 128 files concurrently into `deploys/<id>/`, where `<id>` is a hash of the files, then writes a completion marker to `uploaded/<id>` (outside `deploys/`, so the pull zone never serves it). If the marker already exists, it skips the upload.
- `publish` points the pull zone's "Serve the live deploy" Edge Rule at `deploys/<id>/`, purges the pull zone cache, and prints the previously live deploy ID so running `publish` with that ID rolls back.
- `prune` deletes old deploys beyond `--keep N` while always keeping the live deploy.
- `deploy-script` uploads and publishes the bundled middleware script when its code has changed.

### Middleware script

`web/bunny/middleware.mjs` ports `web/public/_worker.js` to Bunny's middleware hooks, and `web/bunny/main.mjs` wires those hooks to the pull zone. `web/scripts/bunny-middleware.test.mjs` runs the same behavior suite as `worker.test.mjs` against a mock pull zone.

- **`onClientRequest`** runs before the cache lookup (using the pull zone's before-cache execution phase, currently in preview). It redirects `www.kix.run` to `kix.run`, forwards `/p/script.js` and `/p/event` to `lithus.eu`'s `/p/` paths, redirects `/download/<version>/<file>` to GitHub, and rewrites `Accept: text/markdown` requests on `/` and docs pages to `/docs/llms.txt` or the page's `.md` path. Because Bunny keys its cache on the rewritten path, HTML and Markdown responses stay in separate cache entries; requesting Markdown and then HTML twice in a row returned the right format every time.
- **`onClientResponse`** adds `Vary: Accept` on negotiable routes, redirects `404` responses on legacy docs routes, and applies the four Cloudflare Pages compatibility behaviors in the table above (`Content-Type`, per-version `404.html`, trailing-slash redirects, and default headers).
- **Analytics IP forwarding** (in `onClientRequest`) copies `request.bunny.clientIp` (IPv4 or IPv6) into `x-visitor-ip`, sends the `VISITOR_IP_KEY` script secret in `x-visitor-ip-key`, and strips any `x-visitor-ip-key` header sent by the visitor.

### Browser cache times

Bunny's pull zone overwrites every outgoing `Cache-Control` header, so browser cache times are configured on the pull zone:

- **Default (`max-age=0`):** `CacheControlPublicMaxAgeOverride` is set to `0`. This covers HTML pages as well as `/releases/index.json` and `/releases/index.json.sig` (where Cloudflare sends `no-cache`); either header forces browsers to revalidate on every request so the index and its signature always come from the same deploy.
- **Static assets (24 hours):** Edge Rules set a 1-day browser cache on CSS, JavaScript, images, and fonts by file extension. Unhashed JavaScript files such as `/docs/pagefind/pagefind.js` therefore stay cached in browsers for 24 hours on Bunny instead of 4 hours on Cloudflare.
- **Install script and release checksums (5 minutes):** An Edge Rule (`OverrideBrowserCacheTime`, 300 seconds) for `*/install` and `*/releases/v*/*` preserves the 5-minute browser cache that `/install` and per-release checksum files use on Cloudflare.

At the CDN edge, Bunny holds all files until the next publish purges the pull zone.

### Media

`media.kix.run` serves the homepage tour videos, docs videos, poster images, and caption files from versioned paths behind Cloudflare. Because the `<video>` elements set `crossorigin="anonymous"` so their captions can load, browsers enforce CORS on the media files. `media.kix.run` allows only the origin `https://kix.run`; on any other origin (such as a preview or test hostname), browsers block the responses and videos do not play (Firefox reports "No video with supported format and MIME type found").

We copied all 48 referenced media files (184 MB) into a second Bunny storage zone fronted by a Volume network pull zone, and published a test copy of the site pointing at it. Videos and captions played in a browser once the media pull zone was configured with:

- **Built-in CORS headers disabled**, because Bunny's default sends `Access-Control-Allow-Origin: *` to every origin.
- **Per-origin CORS Edge Rules:** one rule per allowed origin setting `Access-Control-Allow-Origin` to that origin and exposing `Content-Length` and `Content-Range`, plus a rule adding `Vary: Origin`. Bunny's edge cache stores the response headers from the first request, so the production pull zone keeps one cached copy per `Origin` header (`cache_vary_headers`). Without `cache_vary_headers`, a request from one allowed origin could receive a cached `Access-Control-Allow-Origin` header for a different origin, and the browser would reject it.
- **Caption MIME type:** in the test, a standard Bunny storage zone served `.vtt` files as `application/octet-stream` (which Firefox rejects for captions) and needed an Edge Rule setting `Content-Type: text/vtt`. Production uses an S3 storage zone instead, which serves each file with the `Content-Type` it was uploaded with and lets `kix-run/kix-videos` keep its `boto3` upload code.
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
| Visitors and page views | 2,200 visitors and 4,400 page views/month (500 and 1,000/week) | 50,000 visitors and 100,000 page views/day |
| Page assets (including 5x human traffic for crawlers) | ~5 GB | ~20 GB |
| Video (one-third of visitors watch the tour) | ~11 GB | ~250 GB |
| Video (all visitors watch the tour) | ~33 GB | ~750 GB |
| CDN bandwidth at ~$0.015/GB Standard (mostly Europe and North America) | $0.25 to $0.60 | $4 to $12 |
| Edge Scripting | $0.22 | $0.40 |
| Storage | under $0.05 | under $0.05 |

At current traffic, the total bill is Bunny's $1 monthly minimum. A launch-day spike costs a few dollars, or about $12 if every visitor watches the full homepage tour. Serving `media.kix.run` from the Volume network ($0.005/GB globally, half the Europe and North America Standard rate) cuts the video portion further. Because the videos are plain MP4 files, standard storage and CDN delivery work without Bunny Stream. Cloudflare currently serves all of this at no cost.

Bunny charges nothing for uploads or API requests, so file count affects only deploy duration. Each deploy stores a full copy of the site (about 83 MB); keeping 30 daily deploys unpruned uses about 2.5 GB of storage ($0.03/month).

### Limiting the bill

Bunny bills per gigabyte and offers no account-level spending cap or billing alert. Using a prepaid balance does not cap spend either: once the balance runs out, Bunny keeps serving traffic, sends daily warning emails, and suspends the account after four days. Enabling auto-recharge tops up the balance with no ceiling. Bunny's documentation does not state whether attack traffic is billed, so we assume it is. Saturating video downloads at 1 Gbit/s transfers about 11 TB/day, which costs roughly $55/day on the Volume network or $110/day on the Standard network in Europe.

Each pull zone supports a monthly bandwidth cap; once reached, Bunny suspends the zone until the next billing cycle. A bandwidth cap trades an unbounded bill for a zone outage if an attacker floods the site. The test pull zones use these limits:

| Zone | Monthly cap | Requests per second per IP | Burst | Connections per IP |
|---|---|---|---|---|
| Site (Standard network) | 1 TB | 50 | 100 | 30 |
| Media (Volume network) | 2 TB | 20 | 50 | 10 |

Both caps sit well above the launch-day estimates and cap worst-case monthly traffic charges at roughly $70. Isolating `media.kix.run` in its own pull zone ensures a flood against video files stops only video playback while `kix.run`, the docs, and release metadata stay online. Per-IP rate and connection limits block single-host floods, though a distributed botnet can still exhaust a zone's monthly cap. Because the site pull zone limits each IP to 30 concurrent connections (extra connections stall until they time out), `web/bunny/check-site.py --stage` defaults to 8 connections.

Testing a throwaway pull zone with a 200 MB cap showed roughly 20 minutes of enforcement lag. After serving 454 MB in 30 seconds, Bunny's analytics reported the traffic immediately, whereas the quota counter stayed at 0 for 21 minutes before jumping to 471 MB and suspending the zone in the same minute (returning HTTP 403 with Bunny's "Domain suspended or not configured" page). During a 20-minute overrun at 1 Gbit/s, a zone serves roughly 150 GB of extra traffic, costing under $1.50 at Bunny's rates. Raising the cap via the Bunny API restored the zone immediately, so recovering from a legitimate traffic spike takes a single API call.

Because Bunny sends no alert before suspending a zone at its cap, our monitoring should poll each pull zone's `MonthlyBandwidthUsed` from the Bunny API and alert at 25% and 50% of the cap.

## Migration steps

The monorepo's `kix-run` Terraform component creates the Bunny resources. Its `bunny-site` module is designed to host `lithus.eu` later, making this migration a rehearsal for `lithus.eu`. Terraform owns the zones, their bandwidth caps and per-IP limits, the hostnames, the Edge Rules, and the middleware script's secrets. CI owns only which deploy is live and the middleware script's code.

1. **Apply the Terraform component.** Provision the production site, preview site, and media zones (all with bandwidth caps and per-IP limits), along with the Bunny DNS zone. Terraform generates the `VISITOR_IP_KEY` script secret and writes the same key into Lithus Secrets for the Lithus website. It also creates a scoped API key for CI (restricted to updating and purging the two site pull zones and deploying their scripts) and writes that key, the storage passwords, and the site configuration (`BUNNY_SITE` and `BUNNY_PREVIEW`) into this repository's GitHub Actions secrets and variables. Because `pages.yml` runs on GitHub-hosted runners with no fixed IP address, the CI key cannot be restricted by IP.
2. **Authenticate analytics requests.** Browsers continue sending page views to `kix.run/p/`, and the Bunny middleware script forwards them to `lithus.eu`'s `/p/` paths, retiring `p.kix.run`. Because all Bunny customers share Bunny's edge IP addresses, the script attaches `X-Visitor-IP-Key` alongside `X-Visitor-IP` to prove the request came from our script. Configure the Lithus website's Caddy to trust `X-Visitor-IP` when `X-Visitor-IP-Key` matches (keeping the Cloudflare Worker address rule until DNS moves) and to strip `X-Visitor-IP-Key` before forwarding to Plausible.
3. **Dual-publish from `pages.yml`.** Keep deploying to Cloudflare Pages, then upload the same `_site` build to Bunny with `web/bunny/site.py upload`, deploy the middleware script, and publish the new deploy. Run `web/bunny/check-site.py --stage _site` against the Bunny URL; if the check fails, publish the previous deploy again and stop. Prune old deploys (keeping 10) only after the check passes. Manual runs on feature branches publish to the Bunny preview site.
4. **Move the media.** Copy the R2 bucket's files into the media storage zone, write the upload key to 1Password with the component's `write-1password.py`, and point `kix-videos` at the zone's S3 endpoint.
5. **Point DNS at Bunny.** Because `kix.run` is registered with Cloudflare Registrar, it must use Cloudflare's nameservers until the domain is transferred. Switch `kix.run`, `www.kix.run`, and `media.kix.run` to unproxied Cloudflare DNS records pointing at the Bunny pull zones. Then enable `serve_custom_hostnames` in Terraform so Bunny adds the custom hostnames to the pull zones and issues their certificates. The middleware script redirects `www.kix.run` to `kix.run`.
6. **Transfer the domain.** Transfer `kix.run` to an EU registrar and switch its nameservers to the Bunny DNS zone created by Terraform. At that point, Cloudflare holds nothing for `kix.run`.
7. **Retire Cloudflare.** Remove the Cloudflare Pages deploy step from `pages.yml`, delete `web/public/_worker.js` and `web/public/_headers`, and delete the Cloudflare Pages project and R2 bucket. On the Lithus website's cluster, remove `p.kix.run` from the website, remove Caddy's Cloudflare Worker address rule, and remove `kix.run` from the cert-manager and external-dns zones.

## Decisions

6 December 2026:

- Authenticate forwarded analytics requests with the `VISITOR_IP_KEY` shared secret.
- Keep a 5-minute browser cache TTL on `/install` and `/releases/v*/*`.
- Serve all `media.kix.run` files from Bunny's Volume network.
- Host both `kix.run` and `media.kix.run` on Bunny with monthly bandwidth caps and per-IP rate and connection limits on every pull zone. If those caps prove insufficient, the fallback is serving `media.kix.run` from a Lithus dedicated server with unmetered bandwidth (included by Hetzner and OVHcloud), which removes per-GB bandwidth risk.

7 December 2026:

- Move `kix.run` and `media.kix.run` to Bunny, provisioned by Terraform in the monorepo as a rehearsal for `lithus.eu`, with the goal of leaving Cloudflare completely.
- Manage Bunny resources in Terraform and publish from CI with `web/bunny/site.py`; do not use `bunny sites` or its state file.
- Forward analytics to `lithus.eu`'s `/p/` paths and retire `p.kix.run`.
- Cut over hosting first using unproxied Cloudflare DNS records, then transfer the domain and move DNS to Bunny DNS.

## Open questions

1. **Daily full uploads.** `pages.yml` runs daily to sign a fresh release index and deploys the whole site to publish it. Because each deploy gets a new `deploys/<id>/` folder on Bunny, every daily run re-uploads all files (in under a minute) and stores another full copy of the site until old deploys are pruned. Is that acceptable as-is?
2. **Release archive hosting.** Should `/download/<version>/<file>` continue redirecting to GitHub Releases, or serve release archives from a Bunny storage zone? Kix verifies every archive against the signed `SHA256SUMS`, so either storage host is safe.
3. **Before-cache middleware preview.** Markdown content negotiation depends on running `onClientRequest` before the pull zone cache lookup, which Bunny currently marks as a preview feature whose behavior could change.
