#!/usr/bin/env bash
# Write or read test data in clusters/test-betterdb.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-betterdb.data.sh write|read <label>
# covers: experimental.betterdb experimental.stackgres-cluster experimental.stackgres-database
#
# Both sign in to the BetterDB that stores its data in PostgreSQL, as the owner
# from its bootstrapAdmin secret. `write` adds a connection to the Valkey with
# its password, and a disabled webhook with a secret and a header, each named
# after the label. `read` checks that BetterDB is connected through that
# connection, so it could decrypt the password, and that the webhook's row in
# PostgreSQL still has its secret and header. The API returns the secret masked.
set -euo pipefail

case "${1:-} ${2:+label}" in
  "write label" | "read label") ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac

kubectl -n betterdb exec -i deployment/betterdb -c betterdb -- node - "$1" "$2" <<'JS'
const { randomBytes } = require('crypto');
const { readFileSync } = require('fs');
const { createRequire } = require('module');
const { Client } = createRequire('/app/apps/api/package.json')('pg');
const [action, label] = process.argv.slice(2);
const env = process.env;
const api = `http://127.0.0.1:${env.PORT}/api`;
const name = `upgrade-${label}`;
const secret = `secret-of-${label}`;
const cookies = new Map();
// BetterDB limits sign-ins by the address the ingress controller forwards, and
// the test runs this script several times in a row. Each run is a new visitor.
const visitor = `10.${[...randomBytes(3)].join('.')}`;

async function call(method, path, body) {
  const response = await fetch(api + path, {
    method,
    headers: {
      'content-type': 'application/json',
      origin: env.AUTH_PUBLIC_URL,
      'x-forwarded-for': visitor,
      cookie: [...cookies].map((each) => each.join('=')).join('; '),
    },
    body: body && JSON.stringify(body),
  });
  const text = await response.text();
  if (!response.ok) throw new Error(`${method} ${path}: ${response.status} ${text}`);
  for (const each of response.headers.getSetCookie()) {
    const [, key, value] = /^([^=]+)=([^;]*)/.exec(each);
    cookies.set(key, value);
  }
  return JSON.parse(text);
}

const connection = async () =>
  (await call('GET', '/connections')).connections.find((each) => each.name === name);

async function webhook() {
  const db = new Client({
    connectionString: env.STORAGE_URL,
    ssl: env.STORAGE_SSL_NO_VERIFY === 'true' ? { rejectUnauthorized: false } : undefined,
  });
  await db.connect();
  try {
    return (await db.query('SELECT * FROM webhooks WHERE name = $1', [name])).rows[0];
  } finally {
    await db.end();
  }
}

async function write() {
  if (!(await connection())) {
    await call('POST', '/connections', {
      name,
      host: env.DB_HOST,
      port: Number(env.DB_PORT),
      password: env.DB_PASSWORD,
      dbIndex: 1,
    });
  }
  if (!(await webhook())) {
    await call('POST', '/webhooks', {
      name,
      url: 'https://example.com/betterdb',
      secret,
      enabled: false,
      events: ['instance.down'],
      headers: { 'X-Upgrade': label },
    });
  }
}

async function read() {
  const found = await connection();
  if (!found?.isConnected) throw new Error(`connection ${name}: ${JSON.stringify(found)}`);
  console.log(`connection ${name}: connected`);
  const row = await webhook();
  if (row?.secret !== secret || row.headers?.['X-Upgrade'] !== label || row.enabled) {
    throw new Error(`webhook ${name}: ${JSON.stringify(row)}`);
  }
  console.log(`webhook ${name}: secret and header intact`);
}

(async () => {
  await call('POST', '/auth/sign-in/email', {
    email: readFileSync(env.AUTH_BOOTSTRAP_EMAIL_FILE, 'utf8').trim(),
    password: readFileSync(env.AUTH_BOOTSTRAP_PASSWORD_FILE, 'utf8').trim(),
  });
  await (action === 'write' ? write() : read());
})().catch((error) => {
  console.error(error.message);
  process.exit(1);
});
JS
