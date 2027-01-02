#!/usr/bin/env bash
# Write or read test data in clusters/test-n8n.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-n8n.data.sh write|read <label>
# covers: experimental.n8n
#
# `write` creates the owner account, a header credential, and a published
# workflow that carry the label, and runs the workflow once. The workflow is a
# webhook that asks for the header, followed by a JavaScript and a Python Code
# node.
#
# `read` logs in, compares the stored workflow, and looks for the result of
# that first run. It then calls the webhook again. n8n answers only when it can
# decrypt the credential, and when a worker and both its task runners run the
# code.
set -euo pipefail

case "${1:-} ${2:+label}" in
  "write label" | "read label") ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac

# Node runs in the n8n container, so the test needs no route and no port-forward.
kubectl -n n8n exec -i deploy/n8n -c n8n -- node - "$1" "$2" <<'JS'
const [action, label] = process.argv.slice(2);
const base = 'http://127.0.0.1:5678';
// Test values only; they protect nothing.
const owner = { email: 'owner@example.com', password: 'Upgrade-test-1' };
const name = `upgrade-${label}`;
const secret = `header-value-${label}`;
const code =
  `return [{ json: { label: '${label}', echo: $input.first().json.body.text, sum: [1, 2, 3].reduce((a, b) => a + b) } }];`;
const pythonCode = 'return [{"json": {**_items[0]["json"], "squares": sum(n * n for n in range(4))}}]';

let cookie = '';
async function call(method, path, body) {
  const res = await fetch(base + path, {
    method,
    headers: { 'content-type': 'application/json', 'browser-id': 'upgrade-test', cookie },
    body: body && JSON.stringify(body),
  });
  const set = res.headers.getSetCookie().find((c) => c.startsWith('n8n-auth='));
  if (set) cookie = set.split(';')[0];
  const text = await res.text();
  if (!res.ok) throw new Error(`${method} ${path}: ${res.status} ${text.slice(0, 500)}`);
  return JSON.parse(text).data;
}

function check(ok, what) {
  if (!ok) throw new Error(`wrong: ${what}`);
  console.log(`ok: ${what}`);
}

const hook = (value, text) =>
  fetch(`${base}/webhook/${name}`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'x-upgrade': value },
    body: JSON.stringify({ text }),
  });

async function runWorkflow(text) {
  const res = await hook(secret, text);
  const answer = await res.text();
  check(
    res.ok && answer.includes(`"label":"${label}"`) && answer.includes(`"echo":"${text}"`) && answer.includes('"sum":6') && answer.includes('"squares":14'),
    `the webhook ran the JavaScript and Python Code nodes: ${res.status} ${answer.slice(0, 200)}`,
  );
}

const login = () => call('POST', '/rest/login', { emailOrLdapLoginId: owner.email, password: owner.password });

async function findWorkflow() {
  const filter = encodeURIComponent(JSON.stringify({ name }));
  const found = await call('GET', `/rest/workflows?filter=${filter}`);
  return found.find((w) => w.name === name);
}

async function write() {
  const { data } = await (await fetch(`${base}/rest/settings`)).json();
  if (data.userManagement.showSetupOnFirstLoad) {
    await call('POST', '/rest/owner/setup', { ...owner, firstName: 'Upgrade', lastName: 'Test' });
  }
  await login();
  if (!(await findWorkflow())) {
    const credential = await call('POST', '/rest/credentials', {
      name,
      type: 'httpHeaderAuth',
      data: { name: 'x-upgrade', value: secret },
    });
    const workflow = await call('POST', '/rest/workflows', {
      name,
      nodes: [
        {
          id: `${name}-hook`,
          name: 'Webhook',
          type: 'n8n-nodes-base.webhook',
          typeVersion: 2,
          position: [0, 0],
          webhookId: name,
          parameters: { httpMethod: 'POST', path: name, authentication: 'headerAuth', responseMode: 'lastNode' },
          credentials: { httpHeaderAuth: { id: credential.id, name } },
        },
        {
          id: `${name}-code`,
          name: 'Code',
          type: 'n8n-nodes-base.code',
          typeVersion: 2,
          position: [220, 0],
          parameters: { jsCode: code },
        },
        {
          id: `${name}-python`,
          name: 'Python',
          type: 'n8n-nodes-base.code',
          typeVersion: 2,
          position: [440, 0],
          parameters: { language: 'pythonNative', pythonCode },
        },
      ],
      connections: {
        Webhook: { main: [[{ node: 'Code', type: 'main', index: 0 }]] },
        Code: { main: [[{ node: 'Python', type: 'main', index: 0 }]] },
      },
      settings: { saveDataSuccessExecution: 'all' },
    });
    await call('POST', `/rest/workflows/${workflow.id}/activate`, { versionId: workflow.versionId });
    // n8n registers the webhook after it has answered the publish request.
    // A wrong header gets 404 before that and 403 after it, and runs nothing.
    const end = Date.now() + 30000;
    while ((await hook('wrong', 'x')).status === 404 && Date.now() < end) {
      await new Promise((r) => setTimeout(r, 500));
    }
  }
  await runWorkflow(`written-${label}`);
}

async function read() {
  const user = await login();
  check(user.email === owner.email, 'the owner can log in');
  const found = await findWorkflow();
  check(found, 'the workflow exists');
  const workflow = await call('GET', `/rest/workflows/${found.id}`);
  const parameters = (node) => workflow.nodes.find((n) => n.name === node)?.parameters;
  check(
    parameters('Code')?.jsCode === code && parameters('Python')?.pythonCode === pythonCode,
    'the workflow is unchanged',
  );
  const filter = encodeURIComponent(JSON.stringify({ workflowId: found.id }));
  const list = await call('GET', `/rest/executions?limit=100&filter=${filter}`);
  const first = list.results.reduce((a, b) => (Number(a.id) < Number(b.id) ? a : b));
  const run = await call('GET', `/rest/executions/${first.id}`);
  check(
    run.status === 'success' && JSON.stringify(run.data).includes(`written-${label}`),
    `execution ${first.id} still has its data`,
  );
  const refused = await hook('wrong', 'x');
  check(refused.status === 403, 'the webhook refuses a wrong header');
  await runWorkflow(`read-${label}-${Date.now()}`);
}

(action === 'write' ? write() : read()).catch((e) => {
  console.error(e.message);
  process.exit(1);
});
JS
