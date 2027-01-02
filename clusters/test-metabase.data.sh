#!/usr/bin/env bash
# Write or read test data in clusters/test-metabase.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-metabase.data.sh write|read <label>
# covers: experimental.metabase
#
# `write` creates the administrator and a PostgreSQL data source on the first
# call. The data source is the schema `upgrade_test` of Metabase's own
# database, so the test needs no second database. `write` then uploads a CSV
# file and saves a SQL question, a model, a question that reads the model, a
# metric, and a dashboard that carry the label.
#
# `read` logs in, compares what was saved, and runs each question. Metabase
# answers them only when it can decrypt the data source's password. `read`
# also appends a row to the uploaded table.
set -euo pipefail

case "${1:-} ${2:+label}" in
  "write label" | "read label") ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac

exec python3 - "$1" "$2" <<'PY'
import base64
import json
import subprocess
import sys

action, label = sys.argv[1:]
# Test values only; they protect nothing.
EMAIL, PASSWORD = "owner@example.com", "Upgrade-test-1"
SCHEMA = "upgrade_test"
SOURCE = "upgrade-source"
ROWS = [("north", 10), ("north", 20), ("south", 30)]
name = f"upgrade-{label}"
session = None


def kubectl(*words, stdin=None):
    done = subprocess.run(
        ["kubectl", "-n", "analytics", *words], input=stdin, capture_output=True, text=True
    )
    if done.returncode:
        sys.exit(f"kubectl {' '.join(words[:3])}: {done.stderr.strip()[-500:]}")
    return done.stdout


def curl(method, path, *options, stdin=None):
    """Call Metabase from its own container, so the test needs no route."""
    words = ["curl", "-sS", "-X", method, "-w", "\n%{http_code}", *options]
    if session:
        words += ["-H", f"X-Metabase-Session: {session}"]
    words.append(f"http://127.0.0.1:3000{path}")
    out = kubectl("exec", "-i", "deploy/metabase", "-c", "metabase", "--", *words, stdin=stdin)
    text, status = out.rsplit("\n", 1)
    if not status.startswith("2"):
        sys.exit(f"{method} {path}: {status} {text[:500]}")
    return json.loads(text) if text else None


def call(method, path, body=None):
    if body is None:
        return curl(method, path)
    json_body = ("-H", "Content-Type: application/json", "--data-binary", "@-")
    return curl(method, path, *json_body, stdin=json.dumps(body))


def upload(path, rows, *fields):
    csv = "region,amount\n" + "".join(f"{r},{a}\n" for r, a in rows)
    form = ["-F", f"file=@-;filename={name}.csv;type=text/csv"]
    for field in fields:
        form += ["-F", field]
    return curl("POST", path, *form, stdin=csv)


def check(ok, what):
    if not ok:
        sys.exit(f"wrong: {what}")
    print(f"ok: {what}")


def secret(key):
    path = f"jsonpath={{.data.{key}}}"
    return base64.b64decode(
        kubectl("get", "secret", "metabase-db-credentials", "-o", path)
    ).decode()


def variable(key):
    return kubectl("exec", "deploy/metabase", "-c", "metabase", "--", "printenv", key).strip()


def source():
    return next((d for d in call("GET", "/api/database")["data"] if d["name"] == SOURCE), None)


def cards():
    return {c["name"]: c for c in call("GET", "/api/card") if c["name"].startswith(name + "-")}


def rows(card):
    answer = call("POST", f"/api/card/{card['id']}/query", {})
    if answer.get("status") != "completed":
        sys.exit(f"{card['name']} did not run: {str(answer.get('error'))[:500]}")
    return answer["data"]["rows"]


def set_up():
    """Create the administrator and the data source, unless they exist."""
    global session
    token = call("GET", "/api/session/properties")
    if not token["has-user-setup"]:
        user = {"email": EMAIL, "password": PASSWORD, "first_name": "Up", "last_name": "Grade"}
        body = {"token": token["setup-token"], "user": user, "prefs": {"site_name": "Upgrade"}}
        call("POST", "/api/setup", body)
    log_in()
    if source():
        return
    create = f"CREATE SCHEMA IF NOT EXISTS {SCHEMA} AUTHORIZATION \"{secret('username')}\""
    kubectl(
        "exec", "metabase-pg-0", "-c", "postgres-util", "--",
        "psql", "-v", "ON_ERROR_STOP=1", "-d", variable("MB_DB_DBNAME"), "-c", create,
    )  # fmt: skip
    details = {
        "host": variable("MB_DB_HOST"),
        "port": int(variable("MB_DB_PORT")),
        "dbname": variable("MB_DB_DBNAME"),
        "user": secret("username"),
        "password": secret("password"),
        "schema-filters-type": "inclusion",
        "schema-filters-patterns": SCHEMA,
    }
    made = call("POST", "/api/database", {"engine": "postgres", "name": SOURCE, "details": details})
    settings = {"db_id": made["id"], "schema_name": SCHEMA, "table_prefix": None}
    call("PUT", "/api/setting/uploads-settings", {"value": settings})


def log_in():
    global session
    session = None
    session = call("POST", "/api/session", {"username": EMAIL, "password": PASSWORD})["id"]


def save(kind, title, query, display="table"):
    body = {
        "name": f"{name}-{title}", "type": kind, "display": display,
        "visualization_settings": {}, "dataset_query": query,
    }  # fmt: skip
    return call("POST", "/api/card", body)


def write():
    set_up()
    if f"{name}-dashboard" in [d["name"] for d in call("GET", "/api/dashboard")]:
        return
    db = source()["id"]
    uploaded = call("GET", f"/api/card/{upload('/api/upload/csv', ROWS, 'collection_id=root')}")
    table = uploaded["table_id"]
    # The name tells `read` which card the upload made.
    call("PUT", f"/api/card/{uploaded['id']}", {"name": f"{name}-upload"})
    fields = call("GET", f"/api/table/{table}/query_metadata")["fields"]
    field = {f["name"]: ["field", f["id"], None] for f in fields}

    def query(**clauses):
        return {"database": db, "type": "query", "query": clauses}

    sql = f"SELECT '{label}' AS label, sum(n) AS total FROM generate_series(1, 100) AS n"
    native = {"database": db, "type": "native", "native": {"query": sql}}
    question = save("question", "sql", native)
    only_rows = ["=", field["region"], "north", "south"]
    model = save("model", "model", query(**{"source-table": table, "filter": only_rows}))
    by_region = {
        "source-table": f"card__{model['id']}",
        "aggregation": [["sum", ["field", "amount", {"base-type": "type/Integer"}]]],
        "breakout": [["field", "region", {"base-type": "type/Text"}]],
    }
    save("question", "by-region", query(**by_region), "bar")
    total = {"source-table": table, "filter": only_rows, "aggregation": [["sum", field["amount"]]]}
    save("metric", "metric", query(**total), "scalar")
    dashboard = call("POST", "/api/dashboard", {"name": f"{name}-dashboard"})
    place = {"id": -1, "card_id": question["id"], "row": 0, "col": 0, "size_x": 8, "size_y": 4}
    call("PUT", f"/api/dashboard/{dashboard['id']}", {"dashcards": [place]})


def read():
    log_in()
    found = cards()
    titles = ["by-region", "metric", "model", "sql", "upload"]
    check(sorted(found) == [f"{name}-{t}" for t in titles], f"saved: {', '.join(found)}")
    card = {t: found[f"{name}-{t}"] for t in titles}
    kinds = {t: card[t]["type"] for t in ("by-region", "metric", "model", "sql")}
    expected = {"by-region": "question", "metric": "metric", "model": "model", "sql": "question"}
    check(kinds == expected, f"types: {kinds}")
    print(f"the upload made a {card['upload']['type']}")
    check(rows(card["sql"]) == [[label, 5050]], "the SQL question runs")
    check(rows(card["by-region"]) == [["north", 30], ["south", 30]], "the question on the model runs")
    check(rows(card["metric"]) == [[60]], "the metric runs")
    boards = [d for d in call("GET", "/api/dashboard") if d["name"] == f"{name}-dashboard"]
    check(len(boards) == 1, "the dashboard exists")
    placed = call("GET", f"/api/dashboard/{boards[0]['id']}")["dashcards"]
    check([p["card_id"] for p in placed] == [card["sql"]["id"]], "the dashboard shows the question")
    before = rows(card["upload"])
    check(len([r for r in before if r[-2:] != ["later", 1]]) == len(ROWS), "the uploaded rows are there")
    upload(f"/api/table/{card['upload']['table_id']}/append-csv", [("later", 1)])
    check(len(rows(card["upload"])) == len(before) + 1, f"a row was added to the {len(before)} rows")


write() if action == "write" else read()
PY
