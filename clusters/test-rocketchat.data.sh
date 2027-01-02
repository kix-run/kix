#!/usr/bin/env bash
# Write or read test data in clusters/test-rocketchat.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-rocketchat.data.sh write|read <label>
# covers: experimental.rocketchat
#
# `write` creates a user, a channel with that user in it, a message, and a
# message with an uploaded file, all of which carry the label. It does so in
# `rocketchat`, which keeps files in the Garage bucket, and in
# `rocketchat-small`, which keeps them in MongoDB.
#
# `read` logs in as the administrator and as the user, and compares the
# message and the file. It then listens to the channel over the WebSocket
# connection that browsers use, sends a new message, and waits for it.
set -euo pipefail

case "${1:-} ${2:+label}" in
  "write label" | "read label") ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac

# Node runs in the Rocket.Chat container, so the test needs no route and no
# port-forward.
program=$(
  cat <<'JS'
const { createHash } = require('node:crypto');
const [action, label] = process.argv.slice(2);
const base = 'http://127.0.0.1:3000';
// Test values only; they protect nothing.
const admin = { user: 'admin', password: 'rocketchat-dev-password' };
const member = { user: `member-${label}`, password: `Upgrade-test-1-${label}` };
const channel = `upgrade-${label}`;
const text = `message-${label}`;
const fileText = `file-${label}\n`.repeat(5000);

function check(ok, what) {
  if (!ok) throw new Error(`wrong: ${what}`);
  console.log(`ok: ${what}`);
}

async function request(who, method, path, body) {
  const headers = { 'x-user-id': who?.userId ?? '', 'x-auth-token': who?.authToken ?? '' };
  if (who) {
    // Rocket.Chat asks for the password again before it creates a user.
    headers['x-2fa-method'] = 'password';
    headers['x-2fa-code'] = createHash('sha256').update(who.password).digest('hex');
  }
  const form = body instanceof FormData;
  if (body && !form) headers['content-type'] = 'application/json';
  return fetch(base + path, { method, headers, body: form ? body : body && JSON.stringify(body) });
}

async function call(who, method, path, body) {
  const res = await request(who, method, `/api/v1/${path}`, body);
  const answer = await res.text();
  if (!res.ok) throw new Error(`${method} ${path}: ${res.status} ${answer.slice(0, 500)}`);
  return JSON.parse(answer);
}

const login = async (account) => ({ ...account, ...(await call(null, 'POST', 'login', account)).data });

async function findRoom(who) {
  const { channels } = await call(who, 'GET', 'channels.list.joined?count=100');
  return channels.find((c) => c.name === channel);
}

const messages = async (who, room) =>
  (await call(who, 'GET', `channels.messages?roomId=${room._id}&count=100`)).messages;

async function write() {
  const who = await login(admin);
  const { users } = await call(who, 'GET', 'users.list?count=100');
  if (!users.some((u) => u.username === member.user)) {
    await call(who, 'POST', 'users.create', {
      name: member.user,
      username: member.user,
      email: `${member.user}@localtest.me`,
      password: member.password,
      // A verified address would make the login ask for a code sent by mail.
      verified: false,
      requirePasswordChange: false,
    });
  }
  let room = await findRoom(who);
  if (!room) {
    room = (await call(who, 'POST', 'channels.create', { name: channel, members: [member.user] })).channel;
  }
  const sent = await messages(who, room);
  if (!sent.some((m) => m.msg === text)) {
    await call(who, 'POST', 'chat.postMessage', { roomId: room._id, text });
  }
  if (!sent.some((m) => m.file)) {
    const form = new FormData();
    form.append('file', new Blob([fileText], { type: 'text/plain' }), `${label}.txt`);
    const { file } = await call(who, 'POST', `rooms.media/${room._id}`, form);
    await call(who, 'POST', `rooms.mediaConfirm/${room._id}/${file._id}`, { msg: `file-${label}` });
  }
  console.log(`wrote the data of ${label}`);
}

// Send a message over REST and wait for it on a WebSocket connection.
function live(who, room) {
  const news = `live-${label}-${Date.now()}`;
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(`${base.replace('http', 'ws')}/websocket`);
    const timer = setTimeout(() => reject(new Error('no message on the WebSocket in 20 seconds')), 20000);
    const send = (m) => socket.send(JSON.stringify(m));
    const fail = (e) => {
      clearTimeout(timer);
      reject(e);
    };
    socket.onerror = () => fail(new Error('the WebSocket connection failed'));
    socket.onopen = () => send({ msg: 'connect', version: '1', support: ['1'] });
    socket.onmessage = ({ data }) => {
      const m = JSON.parse(data);
      if (m.msg === 'ping') send({ msg: 'pong' });
      if (m.msg === 'connected') send({ msg: 'method', method: 'login', id: 'login', params: [{ resume: who.authToken }] });
      if (m.msg === 'result' && m.id === 'login') {
        if (m.error) return fail(new Error(`login on the WebSocket: ${m.error.message}`));
        send({ msg: 'sub', id: 'room', name: 'stream-room-messages', params: [room._id, false] });
      }
      if (m.msg === 'nosub') fail(new Error(`the subscription was refused: ${data}`));
      if (m.msg === 'ready' && m.subs.includes('room')) {
        call(who, 'POST', 'chat.postMessage', { roomId: room._id, text: news }).catch(fail);
      }
      if (m.msg === 'changed' && m.fields?.args?.[0]?.msg === news) {
        clearTimeout(timer);
        socket.close();
        resolve();
      }
    };
  });
}

async function read() {
  check((await login(admin)).userId, 'the administrator can log in');
  const who = await login(member);
  check(who.userId, 'the user can log in');
  const room = await findRoom(who);
  check(room, 'the user is in the channel');
  const sent = await messages(who, room);
  check(sent.some((m) => m.msg === text), 'the message is there');
  const upload = sent.find((m) => m.file);
  check(upload, 'the message with the file is there');
  const res = await request(who, 'GET', upload.attachments[0].title_link);
  check(res.ok && (await res.text()) === fileText, 'the file is unchanged');
  await live(who, room);
  check(true, 'a new message arrives over the WebSocket');
}

(action === 'write' ? write() : read()).then(
  () => process.exit(0),
  (e) => {
    console.error(e.message);
    process.exit(1);
  },
);
JS
)

for where in chat/rocketchat chat-small/rocketchat-small; do
  echo "$where:"
  kubectl -n "${where%/*}" exec -i "deploy/${where#*/}" -c rocketchat -- node - "$1" "$2" <<<"$program"
done
