#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["sentry-sdk>=2.60"]
# ///
"""
Check GlitchTip on the kind cluster that runs clusters/test-glitchtip.nix.

Create and deploy the cluster first:

    scripts/kind-for-test.sh glitchtip

and run the deploy command it prints. Then run this script. It sends errors
with the Sentry SDK through the Gateway, as an application outside the cluster
would, and checks that:

  - the administrator from the secret can log in, and sign-up is closed
  - equal errors become one issue, and a different error another
  - the alert sends a mail to the test mail server
  - an uploaded file reaches the bucket, or the claim
  - an uptime monitor reaches a public address, and none inside the cluster
  - /metrics is not on the route in any spelling, and Prometheus reads it
  - with --deletions, every event that GlitchTip accepted is stored, also
    while a pod of GlitchTip, Garage, the Gateway, the mail server, and
    PostgreSQL's primary is deleted, and mail still goes out. Events that a
    stopped pod left in the queue go back to it first, with the statement in
    the package's header

Usage: scripts/kind-glitchtip.py [--deletions] [--kubeconfig FILE]
"""

import argparse
import hashlib
import http.cookiejar
import json
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

import sentry_sdk

failed = False
kubeconfig = "/tmp/kc-kix-glitchtip"


def check(what, ok, detail=""):
    global failed
    failed = failed or not ok
    print(
        ("ok    " if ok else "FAIL  ")
        + what
        + (f"  ({detail})" if detail != "" else ""),
        flush=True,
    )
    return ok


def kubectl(*args, stdin=None, may_fail=False):
    r = subprocess.run(
        ["kubectl", "--kubeconfig", kubeconfig, *args],
        input=stdin,
        capture_output=True,
        text=True,
    )
    if r.returncode and not may_fail:
        sys.exit(f"kubectl {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout.strip()


def wait_for(probe, seconds, pause=3):
    """Call probe until it returns something true, and return that, or the last value."""
    end = time.time() + seconds
    while True:
        value = probe()
        if value or time.time() > end:
            return value
        time.sleep(pause)


def read_inside(namespace, pod, url):
    """Read a URL from inside a pod, since network policy admits nobody else."""
    return kubectl(
        "exec", "-n", namespace, pod, "--", "wget", "-qO-", url, may_fail=True
    )


class Site:
    """One GlitchTip behind the Gateway, and a logged-in browser session."""

    def __init__(self, host, port):
        self.host, self.port = host, port
        self.base = f"http://{host}:{port}"
        self.cookies = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self.cookies), NoRedirect()
        )

    def request(self, method, path, body=None, headers=None, raw=None):
        headers = {"Origin": f"http://{self.host}", **(headers or {})}
        data = raw
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        for c in self.cookies:
            if c.name == "csrftoken":
                headers["X-CSRFToken"] = c.value
        req = urllib.request.Request(
            self.base + path, data=data, method=method, headers=headers
        )
        try:
            with self.opener.open(req, timeout=30) as r:
                status, text = r.status, r.read()
        except urllib.error.HTTPError as e:
            status, text = e.code, e.read()
        try:
            return status, json.loads(text)
        except ValueError:
            return status, text.decode(errors="replace")

    def login(self, email, password):
        self.request("GET", "/_allauth/browser/v1/config")
        self.request("GET", "/_allauth/browser/v1/auth/session")
        return self.request(
            "POST",
            "/_allauth/browser/v1/auth/login",
            {"email": email, "password": password},
        )

    def must(self, method, path, body=None, **kw):
        status, value = self.request(method, path, body, **kw)
        if status >= 300:
            sys.exit(
                f"{method} {self.base}{path} answered {status}: {str(value)[:500]}"
            )
        return value


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def project_with_alert(site, name):
    """Create an organization, a team, a project, and an alert by mail. Return slugs and DSN."""
    org = site.must("POST", "/api/0/organizations/", {"name": name})["slug"]
    site.must("POST", f"/api/0/organizations/{org}/teams/", {"slug": "team"})
    project = site.must(
        "POST",
        f"/api/0/teams/{org}/team/projects/",
        {"name": "shop", "platform": "python"},
    )["slug"]
    site.must(
        "POST",
        f"/api/0/projects/{org}/{project}/alerts/",
        {
            "name": "each new issue",
            "timespanMinutes": 1,
            "quantity": 1,
            "uptime": False,
            "alertRecipients": [{"recipientType": "email"}],
        },
    )
    dsn = site.must("GET", f"/api/0/projects/{org}/{project}/keys/")[0]["dsn"]["public"]
    check(
        f"{site.host}: the DSN names the public address",
        f"@{site.host}/" in dsn,
        dsn.split("@")[-1],
    )
    # The Gateway is on a node port here, which GLITCHTIP_URL does not say.
    return org, project, dsn.replace(f"@{site.host}/", f"@{site.host}:{site.port}/")


def send_with_sdk(dsn):
    """Raise the same error five times and another once, as an application does."""

    def checkout(cart):
        return 1 / len(cart)

    sentry_sdk.init(
        dsn=dsn, environment="test", release="shop@1.0.0", default_integrations=False
    )
    for _ in range(5):
        try:
            checkout([])
        except ZeroDivisionError as e:
            sentry_sdk.capture_exception(e)
    try:
        {}["missing-key"]
    except KeyError as e:
        sentry_sdk.capture_exception(e)
    sentry_sdk.flush(20)


def issues(site, org):
    status, found = site.request("GET", f"/api/0/organizations/{org}/issues/?limit=100")
    return {i["title"]: int(i["count"]) for i in found} if status == 200 else {}


def envelope(message):
    event_id = uuid.uuid4().hex
    event = {
        "event_id": event_id,
        "level": "error",
        "platform": "python",
        "timestamp": time.time(),
        "exception": {"values": [{"type": "StreamError", "value": message}]},
    }
    return "\n".join(
        [
            json.dumps({"event_id": event_id}),
            json.dumps({"type": "event"}),
            json.dumps(event),
        ]
    ).encode()


class Stream:
    """Send ten events a second from a thread, and count the answers."""

    def __init__(self, dsn, message):
        url = urllib.parse.urlsplit(dsn)
        self.url = f"http://{url.hostname}:{url.port}/api{url.path}/envelope/?sentry_key={url.username}"
        self.message, self.answers, self.gap, self.stop = message, {}, 0.0, False
        self.last_ok = time.time()
        self.lock = threading.Lock()
        self.threads = [threading.Thread(target=self.run) for _ in range(4)]
        for t in self.threads:
            t.start()

    def run(self):
        while not self.stop:
            req = urllib.request.Request(
                self.url, data=envelope(self.message), method="POST"
            )
            try:
                with urllib.request.urlopen(req, timeout=20) as r:
                    answer = r.status
            except urllib.error.HTTPError as e:
                answer = e.code
            except Exception as e:
                answer = type(e).__name__
            with self.lock:
                self.answers[answer] = self.answers.get(answer, 0) + 1
                if answer == 200:
                    self.gap = max(self.gap, time.time() - self.last_ok)
                    self.last_ok = time.time()
            time.sleep(0.4)

    def finish(self):
        self.stop = True
        for t in self.threads:
            t.join()
        return self.answers


def mails(text):
    found = json.loads(
        read_inside(
            "errors", "deploy/mail", "http://127.0.0.1:8025/api/v1/messages?limit=200"
        )
        or '{"messages": []}'
    )
    return [m for m in found["messages"] if text in m["Subject"] + m["Snippet"]]


def check_uploads(site, org, store):
    data = b"a source map " + uuid.uuid4().hex.encode()
    digest = hashlib.sha1(data).hexdigest()
    boundary = uuid.uuid4().hex
    body = (
        (
            f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{digest}"\r\n'
            "Content-Type: application/octet-stream\r\n\r\n"
        ).encode()
        + data
        + f"\r\n--{boundary}--\r\n".encode()
    )
    status, answer = site.request(
        "POST",
        f"/api/0/organizations/{org}/chunk-upload/",
        raw=body,
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
    )
    check(
        f"{site.host}: a file is uploaded to the {store}",
        status == 200,
        f"{status} {str(answer)[:200]}",
    )


def check_uptime(site, org, project_id):
    def monitor(name, url):
        return site.request(
            "POST",
            f"/api/0/organizations/{org}/monitors/",
            {
                "monitorType": "GET",
                "name": name,
                "url": url,
                "expectedStatus": 200,
                "expectedBody": "",
                "interval": 5,
                "timeout": 10,
                "project": project_id,
            },
        )

    status, public = monitor("public", "https://example.com/")
    if check(
        "a monitor of a public address is accepted",
        status < 300,
        status if status < 300 else str(public)[:300],
    ):
        path = f"/api/0/organizations/{org}/monitors/{public['id']}/"
        up = wait_for(lambda: site.must("GET", path).get("isUp"), 60)
        check("the public address is reported up", bool(up), up)
        site.request("DELETE", path)
    for name, url in {
        "an address in the cluster": "http://10.96.0.1/",
        "the cloud's metadata address": "http://169.254.169.254/",
    }.items():
        status, answer = monitor(name, url)
        check(f"GlitchTip refuses a monitor of {name}", status >= 400, status)
    # Network policy refuses the same without GlitchTip's own check.
    probe = (
        "import socket,sys\n"
        "for host,port in (('example.com',443),('10.96.0.1',443),('garage-admin.storage.svc.cluster.local',3903),"
        "('169.254.169.254',80)):\n"
        "    s=socket.socket(); s.settimeout(4)\n"
        "    try: s.connect((host,port)); print(host,'open')\n"
        "    except Exception as e: print(host,'closed')\n"
    )
    out = kubectl(
        "exec",
        "-i",
        "-n",
        "errors",
        "deploy/glitchtip",
        "-c",
        "glitchtip",
        "--",
        "python3",
        "-c",
        probe,
    )
    check(
        "the pod reaches public addresses and nothing private",
        [line.split()[-1] for line in out.splitlines()]
        == ["open", "closed", "closed", "closed"],
        out.replace("\n", ", "),
    )


def check_metrics(site):
    for path in (
        "/metrics",
        "/metrics/",
        "/%6detrics",
        "/metrics?x=1",
        "//metrics",
        "/./metrics",
        "/x/../metrics",
    ):
        connection = socket.create_connection((site.host, site.port), timeout=20)
        connection.sendall(
            f"GET {path} HTTP/1.1\r\nHost: {site.host}\r\nConnection: close\r\n\r\n".encode()
        )
        answer = b""
        while part := connection.recv(65536):
            answer += part
        check(
            f"{path} on the route shows no metrics",
            b"# HELP" not in answer,
            answer.split(b"\r\n")[0].decode(),
        )

    def scraped():
        query = urllib.parse.quote('up{namespace="errors",job="glitchtip"}')
        found = json.loads(
            read_inside(
                "monitoring",
                "prometheus-prometheus-0",
                f"http://127.0.0.1:9090/api/v1/query?query={query}",
            )
            or "{}"
        )
        return [r["value"][1] for r in found.get("data", {}).get("result", [])]

    values = wait_for(lambda: (v := scraped()) == ["1", "1"] and v, 90) or scraped()
    check("Prometheus scrapes both pods", values == ["1", "1"], values)


# The statement in the package's header that hands the tasks of stopped pods to
# the running ones.
REQUEUE = """
UPDATE db_queuedtask SET status = 'QUEUED', worker_id = NULL
WHERE status = 'PROCESSING' AND worker_id NOT IN (
  SELECT value FROM db_vtaskmetadata
  WHERE key LIKE 'worker_alive:%' AND expires_at > now());
"""


def check_deletions(site, org, dsn):
    def first(namespace, app):
        return kubectl(
            "get",
            "pods",
            "-n",
            namespace,
            "-l",
            f"app.kubernetes.io/name={app}",
            "-o",
            "jsonpath={.items[0].metadata.name}",
        )

    def primary():
        return kubectl(
            "get",
            "cluster.postgresql.cnpg.io",
            "postgres",
            "-n",
            "data",
            "-o",
            "jsonpath={.status.currentPrimary}",
        )

    def stored():
        return issues(site, org).get(title, 0)

    targets = [
        ("GlitchTip", "errors", first("errors", "glitchtip")),
        ("Garage", "storage", "garage-0"),
        ("the mail server", "errors", first("errors", "mail")),
        ("the Gateway", "edge", first("edge", "envoy")),
        ("PostgreSQL's primary", "data", primary()),
    ]
    for what, namespace, pod in targets:
        message = f"while a pod of {what} is deleted"
        stream = Stream(dsn, message)
        time.sleep(5)
        kubectl("delete", "pod", pod, "-n", namespace, "--wait=false")
        time.sleep(55)
        answers = stream.finish()
        accepted, title = answers.get(200, 0), f"StreamError: {message}"
        wait_for(lambda: stored() >= accepted, 60)
        left = accepted - stored()
        if left:
            psql = ("psql", "-U", "postgres", "-d", "glitchtip-db", "-c", REQUEUE)
            kubectl("exec", "-n", "data", primary(), "-c", "postgres", "--", *psql)
            wait_for(lambda: stored() >= accepted, 60)
        check(
            f"every accepted event is stored after a pod of {what} is deleted",
            stored() >= accepted > 0,
            f"answers {answers}, stored {stored()}, {left} of them only after the"
            f" statement in the package's header, longest gap {stream.gap:.1f} s",
        )
        if what == "the mail server":
            # GlitchTip does not repeat a mail that failed, and the test server
            # forgets its mail when it restarts, so look for the next alert.
            message = "after the mail server is back"
            urllib.request.urlopen(
                urllib.request.Request(stream.url, data=envelope(message)), timeout=20
            )
        mail = wait_for(lambda: mails(message), 150, 5)
        check(
            f"an alert is sent after a pod of {what} is deleted", bool(mail), len(mail)
        )


def main():
    global kubeconfig
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument(
        "--deletions", action="store_true", help="also delete a pod of each part"
    )
    parser.add_argument("--kubeconfig", default=kubeconfig)
    args = parser.parse_args()
    kubeconfig = args.kubeconfig

    # The Gateway's Service is a node port, since kind has no load balancer. It
    # answers on the nodes that run a proxy, which are the two workers.
    workers = kubectl(
        "get",
        "nodes",
        "-l",
        "!node-role.kubernetes.io/control-plane",
        "-o",
        'jsonpath={.items[*].status.addresses[?(@.type=="InternalIP")].address}',
    ).split()
    port = int(
        kubectl(
            "get",
            "svc",
            "envoy-gateway",
            "-n",
            "edge",
            "-o",
            "jsonpath={.spec.ports[0].nodePort}",
        )
    )
    resolve = socket.getaddrinfo
    socket.getaddrinfo = lambda host, *a, **kw: [
        address
        for name in (workers if str(host).endswith(".localtest.me") else [host])
        for address in resolve(name, *a, **kw)
    ]

    site = Site("errors.localtest.me", port)
    status, answer = site.request("GET", "/_health/")
    check("the health page answers through the Gateway", status == 200, answer)
    status, answer = site.request(
        "POST",
        "/_allauth/browser/v1/auth/signup",
        {"email": "x@example.org", "password": "a-Long-pass-1"},
    )
    check("sign-up is closed", status == 403, status)
    status, answer = site.login("admin@example.org", "glitchtip-dev-password")
    if not check(
        "the administrator from the secret can log in",
        status == 200,
        f"{status} {str(answer)[:300]}",
    ):
        sys.exit(1)

    name = "Shop " + uuid.uuid4().hex[:6]
    org, project, dsn = project_with_alert(site, name)
    send_with_sdk(dsn)
    wanted = {"ZeroDivisionError: division by zero": 5, "KeyError: 'missing-key'": 1}
    found = wait_for(lambda: (f := issues(site, org)) == wanted and f, 40) or issues(
        site, org
    )
    check("equal errors are one issue, a different one another", found == wanted, found)
    mail = wait_for(lambda: mails("ZeroDivisionError"), 150, 5)
    check(
        "the alert arrives as a mail",
        bool(mail),
        [(m["From"]["Address"], m["Subject"]) for m in mail][:2],
    )
    check_uploads(site, org, "bucket")
    check_uptime(site, org, site.must("GET", f"/api/0/projects/{org}/{project}/")["id"])
    check_metrics(site)

    # The small instance has no mail server and no users.
    small = Site("errors-small.localtest.me", port)
    small_user = f"{uuid.uuid4().hex[:8]}@example.org"
    kubectl(
        "exec",
        "-n",
        "errors-small",
        "deploy/glitchtip-small",
        "-c",
        "glitchtip",
        "--",
        "env",
        "DJANGO_SUPERUSER_PASSWORD=small-dev-password",
        "python3",
        "manage.py",
        "createsuperuser",
        "--noinput",
        "--email",
        small_user,
    )
    status, answer = small.login(small_user, "small-dev-password")
    if check(
        "a user made by hand can log in to the small instance", status == 200, status
    ):
        small_org, _, small_dsn = project_with_alert(small, name)
        send_with_sdk(small_dsn)
        found = wait_for(
            lambda: (f := issues(small, small_org)) == wanted and f, 40
        ) or issues(small, small_org)
        check("the small instance groups events", found == wanted, found)
        check_uploads(small, small_org, "claim")

    if args.deletions:
        check_deletions(site, org, dsn)
    sys.exit(1 if failed else 0)


main()
