// What kix.run's Cloudflare Worker (web/public/_worker.js) does, as the two
// hooks of a bunny.net middleware script. main.mjs attaches them to the pull
// zone. The pull zone must run the script before its cache, so that
// onClientRequest sees cache hits too: the Markdown rewrite has to happen
// before the cache lookup.

import process from 'node:process';

const DOCS_PREFIX = '/docs/';

// lithus.eu's Caddy proxies /p/script.js and /p/event to Plausible, as it
// does for lithus.eu's own pages.
const ANALYTICS_ORIGIN = 'https://lithus.eu';

const CANONICAL_HOST = 'kix.run';
const REDIRECTED_HOSTS = new Set(['www.kix.run']);
// Bunny answers Let's Encrypt's HTTP challenge for each hostname's
// certificate. This script runs first, so it must let the challenge through
// on a redirected host, or the certificate can never be issued or renewed.
const ACME_CHALLENGE = '/.well-known/acme-challenge/';
const ANALYTICS_PATHS = new Set(['/p/script.js', '/p/event']);

const DOWNLOAD_ORIGIN = 'https://github.com/kix-run/kix/releases/download/';
// Nightly builds, such as 0.14.0-nightly.20261219.0317, are stored in another
// repository, so they stay out of the release list of kix-run/kix.
const NIGHTLY_DOWNLOAD_ORIGIN = 'https://github.com/kix-run/kix-nightly/releases/download/';
const NIGHTLY_VERSION = /[-.]nightly\.\d{8}\.\d{4}$/;
const DOWNLOAD_PATH = /^\/download\/(\d+\.\d+\.\d+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)\/([A-Za-z0-9_-][A-Za-z0-9._-]*)$/;

const VERSION_ROOT = /^\/docs(?:\/(?:main|v\d+\.\d+))?(?=\/|$)/;
const DOCS_ROOT = /^\/docs(?:\/(?:main|v\d+\.\d+))?(?=\/)/;
const EXPLANATION_PATH = /^(\/docs(?:\/(?:main|v\d+\.\d+))?)\/explanation(?=\/|\.md$|$)(.*)$/;
const CODING_AGENTS_PATH = /^(\/docs(?:\/(?:main|v\d+\.\d+))?)\/working-with-coding-agents(\.md)?\/?$/;

// Set on a request that onClientRequest rewrote to its Markdown twin, so
// onClientResponse knows the client asked for Markdown.
const NEGOTIATED = 'x-kix-negotiated';

function prefersMarkdown(accept) {
  return /(?:^|[\s,])text\/markdown(?=$|[\s,;])/i.test(accept || '');
}

function markdownPathFor(pathname) {
  if (pathname === '/' || pathname === '') {
    return '/docs/llms.txt';
  }
  const path = pathname.replace(/\/+$/, '');
  const root = path.match(VERSION_ROOT)[0];
  return path === root ? `${root}/index.md` : `${path}.md`;
}

// Return true for a docs page, which has a Markdown twin. A file such as
// llms.txt or a stylesheet has none: its last segment has an extension, and
// no docs page slug has a dot. A version root such as /docs/v0.11 is a page.
function isNegotiablePage(pathname) {
  if (pathname === '/') {
    return true;
  }
  if (!pathname.startsWith(DOCS_PREFIX)) {
    return false;
  }
  const path = pathname.replace(/\/+$/, '');
  const root = path.match(VERSION_ROOT)?.[0];
  if (!root) {
    return false;
  }
  return path === root || pathname.endsWith('/') || !path.slice(path.lastIndexOf('/') + 1).includes('.');
}

function lacksFolderSlash(pathname) {
  const last = pathname.slice(pathname.lastIndexOf('/') + 1);
  return last !== '' && !last.includes('.');
}

function isReadOnly(request) {
  return request.method === 'GET' || request.method === 'HEAD';
}

function downloadRedirect(url) {
  const match = url.pathname.match(DOWNLOAD_PATH);
  if (!match) {
    return null;
  }
  const [, version, file] = match;
  return new Response(null, {
    status: 302,
    headers: {
      location: `${NIGHTLY_VERSION.test(version) ? NIGHTLY_DOWNLOAD_ORIGIN : DOWNLOAD_ORIGIN}v${version}/${file}`,
      'cache-control': 'no-store',
    },
  });
}

function legacyDocsRedirectLocation(url, accept) {
  const explanation = url.pathname.match(EXPLANATION_PATH);
  if (explanation) {
    const [, root, rest] = explanation;
    return `${root}/concepts${rest === '' ? '/' : rest}${url.search}`;
  }
  const agents = url.pathname.match(CODING_AGENTS_PATH);
  if (agents) {
    const [, root, mdExt] = agents;
    if (mdExt || prefersMarkdown(accept)) {
      return `${root}/index.md${url.search}`;
    }
    return `${root}/${url.search}#working-with-coding-agents`;
  }
  return null;
}

// The analytics host cannot see the visitor's address on a request from
// this script, so the script sends it in x-visitor-ip. Bunny's edge servers
// have no fixed address for the analytics host to trust, so the script also
// sends the VISITOR_IP_KEY secret, and the host trusts x-visitor-ip only
// when the key matches. A visitor's own x-visitor-ip-key is never passed on.
async function forwardAnalytics(request, url) {
  const headers = new Headers(request.headers);
  headers.delete('host');
  headers.delete('cookie');
  headers.delete('x-visitor-ip-key');
  headers.set('x-visitor-ip', request.bunny?.clientIp || '');
  const key = process.env.VISITOR_IP_KEY;
  if (key) {
    headers.set('x-visitor-ip-key', key);
  }
  return fetch(new URL(url.pathname, ANALYTICS_ORIGIN), {
    method: request.method,
    headers,
    body: isReadOnly(request) ? undefined : await request.arrayBuffer(),
    redirect: 'manual',
  });
}

function withHeaders(response, set) {
  const headers = new Headers(response.headers);
  for (const [name, value] of Object.entries(set)) {
    headers.set(name, value);
  }
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
}

function withVaryAccept(response) {
  const vary = response.headers.get('vary') || '';
  if (vary.split(',').some((token) => token.trim().toLowerCase() === 'accept')) {
    return response;
  }
  return withHeaders(response, { vary: vary ? `${vary}, Accept` : 'Accept' });
}

// Cloudflare Pages serves the nearest 404.html above a missing path, so each
// docs version shows its own not-found page. Bunny's storage serves a plain
// page of its own, so fetch the docs version's 404.html, or the site's.
async function notFound(request, url, response) {
  if (url.pathname.endsWith('/404.html')) {
    return response;
  }
  const root = url.pathname.match(DOCS_ROOT)?.[0] || '';
  const host = request.headers.get('host') || url.host;
  const page = await fetch(`https://${host}${root}/404.html`);
  if (!page.ok) {
    return response;
  }
  return new Response(page.body, { status: 404, headers: page.headers });
}

/** Answer analytics and downloads here, and rewrite a Markdown request to its twin. */
export async function onClientRequest({ request }) {
  const url = new URL(request.url);

  if (REDIRECTED_HOSTS.has(url.hostname) && !url.pathname.startsWith(ACME_CHALLENGE)) {
    return new Response(null, {
      status: 301,
      headers: { location: `https://${CANONICAL_HOST}${url.pathname}${url.search}` },
    });
  }
  if (ANALYTICS_PATHS.has(url.pathname)) {
    return forwardAnalytics(request, url);
  }
  if (!isReadOnly(request)) {
    return request;
  }
  const download = downloadRedirect(url);
  if (download) {
    return download;
  }
  if (isNegotiablePage(url.pathname) && prefersMarkdown(request.headers.get('accept'))) {
    const twin = new URL(url);
    twin.pathname = markdownPathFor(url.pathname);
    const rewritten = new Request(twin.toString(), request);
    rewritten.headers.set(NEGOTIATED, url.pathname);
    return rewritten;
  }
  return request;
}

// Cloudflare Pages adds these to every response it serves.
const PAGES_DEFAULT_HEADERS = {
  'access-control-allow-origin': '*',
  'referrer-policy': 'strict-origin-when-cross-origin',
  'x-content-type-options': 'nosniff',
};

/** Set content types and cache headers, add Vary, and handle misses. */
export async function onClientResponse(ctx) {
  return withHeaders(await respond(ctx), PAGES_DEFAULT_HEADERS);
}

async function respond({ request, response }) {
  const url = new URL(request.url);
  const negotiated = request.headers.has(NEGOTIATED) || isNegotiablePage(url.pathname);
  const vary = (r) => (negotiated ? withVaryAccept(r) : r);

  if (isReadOnly(request) && response.status === 404) {
    const location = legacyDocsRedirectLocation(url, request.headers.get('accept'));
    if (location) {
      return new Response(null, { status: 301, headers: { location } });
    }
    return vary(await notFound(request, url, response));
  }

  // Storage serves a folder's index.html at the URL without the slash too.
  // Pages redirects that URL to the slash form, where relative links resolve.
  if (isReadOnly(request) && response.status === 200 && !request.headers.has(NEGOTIATED) && lacksFolderSlash(url.pathname)
      && (response.headers.get('content-type') || '').startsWith('text/html')) {
    return new Response(null, { status: 308, headers: { location: `${url.pathname}/${url.search}` } });
  }

  // Storage serves both as application/octet-stream. Browser cache times are
  // not set here, because the pull zone replaces Cache-Control on the way
  // out. Its Edge Rules set them.
  if (url.pathname === '/install') {
    response = withHeaders(response, { 'content-type': 'text/plain; charset=utf-8' });
  } else if (url.pathname.endsWith('.md')) {
    response = withHeaders(response, { 'content-type': 'text/markdown; charset=utf-8' });
  }
  return vary(response);
}
