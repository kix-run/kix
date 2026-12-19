// The same expectations as worker.test.mjs, for the bunny.net middleware
// script (web/bunny/middleware.mjs).
import assert from 'node:assert/strict';
import { test } from 'node:test';

import { onClientRequest, onClientResponse } from '../bunny/middleware.mjs';

// Run a request through the pull zone the way bunny.net does: the client
// request hook, then the origin unless the hook answered, then the client
// response hook. `origin` stands in for the storage zone; by default every
// path is missing.
async function serve(path, { host = 'kix.run', method = 'GET', headers = {}, body, clientIp = '203.0.113.7', origin } = {}) {
  const seen = [];
  const answer = origin ?? (() => new Response('not found', { status: 404 }));
  const request = new Request(`https://${host}${path}`, { method, headers, body });
  request.bunny = { clientIp };
  const forwarded = await onClientRequest({ request });
  if (forwarded instanceof Response) {
    return { response: forwarded, seen };
  }
  seen.push(new URL(forwarded.url).pathname);
  const response = await onClientResponse({ request: forwarded, response: await answer(forwarded) });
  return { response, seen };
}

// Stand in for the network: record each request the script makes.
async function withFetch(handler, fn) {
  const sent = [];
  const realFetch = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    const request = new Request(input, init);
    sent.push({ request, body: await request.text() });
    return handler(request);
  };
  try {
    return { ...(await fn()), sent };
  } finally {
    globalThis.fetch = realFetch;
  }
}

test('redirects a release download to the storage host', async () => {
  for (const method of ['GET', 'HEAD']) {
    const { response, seen } = await serve('/download/0.8.4/kix-x86_64-linux.tar.gz', { method });
    assert.equal(response.status, 302);
    assert.equal(
      response.headers.get('location'),
      'https://github.com/kix-run/kix/releases/download/v0.8.4/kix-x86_64-linux.tar.gz',
    );
    assert.equal(response.headers.get('cache-control'), 'no-store');
    assert.deepEqual(seen, []);
  }
});

test('redirects a prerelease download', async () => {
  const { response } = await serve('/download/0.9.0-rc.1/kix-aarch64-darwin.tar.gz');
  assert.equal(response.status, 302);
  assert.equal(
    response.headers.get('location'),
    'https://github.com/kix-run/kix/releases/download/v0.9.0-rc.1/kix-aarch64-darwin.tar.gz',
  );
});

test('redirects a nightly download to the nightly repository', async () => {
  for (const version of ['0.14.0-nightly.20261219.0317', '0.14.0-rc.1.nightly.20261219.1442']) {
    const { response } = await serve(`/download/${version}/kix-x86_64-linux.tar.gz`);
    assert.equal(response.status, 302);
    assert.equal(
      response.headers.get('location'),
      `https://github.com/kix-run/kix-nightly/releases/download/v${version}/kix-x86_64-linux.tar.gz`,
    );
  }
});

test('passes other download paths to the origin', async () => {
  for (const path of [
    '/download/../x',
    '/download/0.8.4/..',
    '/download/0.8.4/.hidden',
    '/download/0.8.4/a/b',
    '/download/0.8.4/',
    '/download/0.8/kix-x86_64-linux.tar.gz',
    '/download/v0.8.4/kix-x86_64-linux.tar.gz',
    '/download/0.8.4/kix%2fx',
    '/download/0.9.0-/kix-x86_64-linux.tar.gz',
    '/download/0.9.0-rc..1/kix-x86_64-linux.tar.gz',
  ]) {
    const { response, seen } = await serve(path);
    assert.equal(response.status, 404, path);
    assert.equal(seen.length, 1, path);
  }
});

test('does not redirect a POST', async () => {
  const { response } = await serve('/download/0.8.4/kix-x86_64-linux.tar.gz', { method: 'POST' });
  assert.equal(response.status, 404);
});

test('serves the Markdown twin to a client that asks for Markdown', async () => {
  const origin = () =>
    new Response('# How-to', { status: 200, headers: { 'content-type': 'application/octet-stream' } });
  for (const [path, twin] of [
    ['/docs/how-to/', '/docs/how-to.md'],
    ['/docs/how-to', '/docs/how-to.md'],
    ['/docs/', '/docs/index.md'],
    ['/docs/main/', '/docs/main/index.md'],
    ['/docs/v0.9/concepts/x/', '/docs/v0.9/concepts/x.md'],
    ['/', '/docs/llms.txt'],
  ]) {
    const { response, seen } = await serve(path, { headers: { accept: 'text/markdown' }, origin });
    assert.deepEqual(seen, [twin], path);
    assert.equal(response.headers.get('vary'), 'Accept', path);
  }
  const { response } = await serve('/docs/how-to/', { headers: { accept: 'text/markdown' }, origin });
  assert.equal(response.headers.get('content-type'), 'text/markdown; charset=utf-8');
});

test('serves a docs file as it is to a client that asks for Markdown', async () => {
  const origin = () => new Response('# Kix', { status: 200, headers: { 'content-type': 'text/plain' } });
  for (const path of ['/docs/llms.txt', '/docs/main/llms.txt', '/docs/v0.11/llms.txt', '/docs/_astro/x.css', '/docs/how-to.md']) {
    const { response, seen } = await serve(path, { headers: { accept: 'text/markdown, text/html, */*' }, origin });
    assert.deepEqual(seen, [path], path);
    assert.equal(response.status, 200, path);
  }
  for (const [path, twin] of [['/docs/v0.11', '/docs/v0.11/index.md'], ['/docs/v0.11/', '/docs/v0.11/index.md']]) {
    const { seen } = await serve(path, { headers: { accept: 'text/markdown' }, origin });
    assert.deepEqual(seen, [twin], path);
  }
});

test('serves HTML to browsers and to a wildcard Accept', async () => {
  const origin = () => new Response('<html>', { status: 200, headers: { 'content-type': 'text/html' } });
  for (const accept of ['text/html,application/xhtml+xml,*/*;q=0.8', '*/*', '', 'text/markdownish']) {
    const { response, seen } = await serve('/docs/how-to/', { headers: { accept }, origin });
    assert.deepEqual(seen, ['/docs/how-to/'], accept);
    assert.equal(response.headers.get('vary'), 'Accept', accept);
  }
});

test('serves the install script as text and leaves release files as they are', async () => {
  const origin = () => new Response('body', { status: 200, headers: { 'content-type': 'application/octet-stream' } });
  const { response: install } = await serve('/install', { origin });
  assert.equal(install.headers.get('content-type'), 'text/plain; charset=utf-8');
  const { response: index } = await serve('/releases/index.json', { origin });
  assert.equal(index.headers.get('content-type'), 'application/octet-stream');
});

test('forwards a page view to the analytics host with the visitor address', async () => {
  const { response, sent, seen } = await withFetch(
    () => new Response(null, { status: 202 }),
    () =>
      serve('/p/event', {
        method: 'POST',
        clientIp: '2001:db8::7',
        headers: { 'content-type': 'text/plain', 'user-agent': 'Visitor/1.0', cookie: 'a=b' },
        body: '{"n":"pageview"}',
      }),
  );
  assert.equal(response.status, 202);
  assert.deepEqual(seen, []);
  assert.equal(sent.length, 1);
  const { request, body } = sent[0];
  assert.equal(request.url, 'https://lithus.eu/p/event');
  assert.equal(request.method, 'POST');
  assert.equal(request.headers.get('x-visitor-ip'), '2001:db8::7');
  assert.equal(request.headers.get('user-agent'), 'Visitor/1.0');
  assert.equal(request.headers.get('cookie'), null);
  assert.equal(request.headers.get('x-visitor-ip-key'), null);
  assert.equal(body, '{"n":"pageview"}');
});

test('proves the visitor address with the key, and never passes on a key from the visitor', async () => {
  const forwardEvent = (headers) =>
    withFetch(
      () => new Response(null, { status: 202 }),
      () => serve('/p/event', { method: 'POST', headers, body: '{}' }),
    );
  process.env.VISITOR_IP_KEY = 'edge-key';
  try {
    const { sent } = await forwardEvent({ 'x-visitor-ip-key': 'forged' });
    assert.equal(sent[0].request.headers.get('x-visitor-ip-key'), 'edge-key');
  } finally {
    delete process.env.VISITOR_IP_KEY;
  }
  const { sent } = await forwardEvent({ 'x-visitor-ip-key': 'forged' });
  assert.equal(sent[0].request.headers.get('x-visitor-ip-key'), null);
});

test('forwards the analytics script', async () => {
  const { response, sent } = await withFetch(
    () => new Response('script', { status: 200 }),
    () => serve('/p/script.js'),
  );
  assert.equal(response.status, 200);
  assert.equal(sent[0].request.url, 'https://lithus.eu/p/script.js');
  assert.equal(sent[0].request.method, 'GET');
});

test('leaves other /p/ paths to the origin', async () => {
  const { sent, seen } = await withFetch(
    () => new Response(null, { status: 500 }),
    () => serve('/p/other.js', { origin: () => new Response('js', { status: 200 }) }),
  );
  assert.deepEqual(sent, []);
  assert.deepEqual(seen, ['/p/other.js']);
});

test('redirects missing /explanation docs routes to /concepts', async () => {
  for (const [from, to] of [
    ['/docs/explanation', '/docs/concepts/'],
    ['/docs/explanation/', '/docs/concepts/'],
    ['/docs/explanation/the-dependency-graph/', '/docs/concepts/the-dependency-graph/'],
    ['/docs/main/explanation/dependency-injection/?v=3', '/docs/main/concepts/dependency-injection/?v=3'],
    ['/docs/explanation/network-policy.md', '/docs/concepts/network-policy.md'],
  ]) {
    const { response } = await serve(from);
    assert.equal(response.status, 301, from);
    assert.equal(response.headers.get('location'), to, from);
  }
});

test('redirects missing /working-with-coding-agents docs routes to Start section', async () => {
  for (const [from, to] of [
    ['/docs/working-with-coding-agents', '/docs/#working-with-coding-agents'],
    ['/docs/working-with-coding-agents/', '/docs/#working-with-coding-agents'],
    ['/docs/main/working-with-coding-agents/?nocache=1', '/docs/main/?nocache=1#working-with-coding-agents'],
    ['/docs/working-with-coding-agents.md', '/docs/index.md'],
  ]) {
    const { response } = await serve(from);
    assert.equal(response.status, 301, from);
    assert.equal(response.headers.get('location'), to, from);
  }
  const { response } = await serve('/docs/main/working-with-coding-agents/', { headers: { accept: 'text/markdown' } });
  assert.equal(response.status, 301);
  assert.equal(response.headers.get('location'), '/docs/main/index.md');
});

test('keeps serving /explanation routes on older versions where the file exists', async () => {
  const origin = () => new Response('<html>v0.9</html>', { status: 200, headers: { 'content-type': 'text/html' } });
  const { response } = await serve('/docs/v0.9/explanation/the-dependency-graph/', { origin });
  assert.equal(response.status, 200);
  assert.equal(await response.text(), '<html>v0.9</html>');
});

test("serves a docs version's own 404 page for a missing docs page", async () => {
  for (const [path, page] of [
    ['/docs/nope/', 'https://kix.run/docs/404.html'],
    ['/docs/main/nope/', 'https://kix.run/docs/main/404.html'],
    ['/docs/v0.9/nope/', 'https://kix.run/docs/v0.9/404.html'],
  ]) {
    const { response, sent } = await withFetch(
      () => new Response('<html>docs 404</html>', { status: 200, headers: { 'content-type': 'text/html' } }),
      () => serve(path),
    );
    assert.equal(response.status, 404, path);
    assert.equal(await response.text(), '<html>docs 404</html>', path);
    assert.deepEqual(sent.map((s) => s.request.url), [page], path);
  }
});

test('redirects a folder URL without its slash, as Pages does', async () => {
  const html = () => new Response('<html>', { status: 200, headers: { 'content-type': 'text/html' } });
  for (const [from, to] of [
    ['/docs/how-to', '/docs/how-to/'],
    ['/docs/main?x=1', '/docs/main/?x=1'],
    ['/about', '/about/'],
  ]) {
    const { response } = await serve(from, { origin: html });
    assert.equal(response.status, 308, from);
    assert.equal(response.headers.get('location'), to, from);
  }
  for (const path of ['/docs/how-to/', '/404.html', '/docs/llms.txt']) {
    const { response } = await serve(path, { origin: html });
    assert.equal(response.status, 200, path);
  }
  const binary = () => new Response('#!/bin/sh', { status: 200, headers: { 'content-type': 'application/octet-stream' } });
  const { response: install } = await serve('/install', { origin: binary });
  assert.equal(install.status, 200);
  const markdown = () => new Response('# How-to', { status: 200, headers: { 'content-type': 'application/octet-stream' } });
  const { response: twin } = await serve('/docs/how-to', { headers: { accept: 'text/markdown' }, origin: markdown });
  assert.equal(twin.status, 200);
});

test('adds the headers Cloudflare Pages adds to every response', async () => {
  const origin = () => new Response('<html>', { status: 200, headers: { 'content-type': 'text/html' } });
  for (const path of ['/', '/docs/how-to/', '/install', '/docs/explanation/x/']) {
    const { response } = await serve(path, { origin: path.includes('explanation') ? undefined : origin });
    assert.equal(response.headers.get('x-content-type-options'), 'nosniff', path);
    assert.equal(response.headers.get('referrer-policy'), 'strict-origin-when-cross-origin', path);
    assert.equal(response.headers.get('access-control-allow-origin'), '*', path);
  }
});

test("serves the site's 404 page outside the docs", async () => {
  const { response, sent } = await withFetch(
    () => new Response('<html>site 404</html>', { status: 200, headers: { 'content-type': 'text/html' } }),
    () => serve('/nope/'),
  );
  assert.equal(response.status, 404);
  assert.equal(await response.text(), '<html>site 404</html>');
  assert.deepEqual(sent.map((s) => s.request.url), ['https://kix.run/404.html']);
});

test('answers a missing 404.html with the plain 404, without fetching it again', async () => {
  const { response, sent } = await withFetch(
    () => new Response(null, { status: 500 }),
    () => serve('/docs/404.html'),
  );
  assert.equal(response.status, 404);
  assert.equal(await response.text(), 'not found');
  assert.deepEqual(sent, []);
});

test("passes Let's Encrypt's challenge on www.kix.run through to Bunny", async () => {
  const { response, seen } = await serve('/.well-known/acme-challenge/abc', {
    host: 'www.kix.run',
    origin: () => new Response('abc.key', { status: 200 }),
  });
  assert.equal(response.status, 200);
  assert.equal(await response.text(), 'abc.key');
  assert.deepEqual(seen, ['/.well-known/acme-challenge/abc']);
});

test('redirects www.kix.run to kix.run, keeping the path and query', async () => {
  const { response, seen } = await serve('/docs/how-to/?x=1', { host: 'www.kix.run' });
  assert.equal(response.status, 301);
  assert.equal(response.headers.get('location'), 'https://kix.run/docs/how-to/?x=1');
  assert.deepEqual(seen, []);
});
