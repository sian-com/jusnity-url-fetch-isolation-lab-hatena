#!/usr/bin/env bash
# solution（修正済み）で、5つの層の防御が1層ずつ効いていること、正常な機能が壊れていないことを確かめる。
# 通信はすべてこのラボの Docker ネットワークの中で完結する（URL取得の検査は模擬応答と一時コンテナを使う）。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-25220}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-url-fetch-isolation-lab"

TMP_DIR="$(mktemp -d)"
CANARY=""
cleanup() {
  if [[ -n "$CANARY" ]]; then docker rm -f "$CANARY" >/dev/null 2>&1 || true; fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
rand() { python3 -c 'import secrets; print(secrets.token_hex(6))'; }

json_check() {
  local file="$1" expr="$2" label="$3"
  python3 - "$file" "$expr" "$label" <<'PY'
import json, pathlib, sys
path, expr, label = sys.argv[1:4]
try:
    d = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"FAIL: {label}: response is not JSON ({exc})")
if not eval(expr, {"d": d}):
    sys.exit(f"FAIL: {label}: condition `{expr}` was false; got {json.dumps(d, ensure_ascii=False)[:400]}")
PY
}

http() {
  local out="$1"; shift
  curl -sS -m 10 -o "$out" -w '%{http_code}' "$@"
}

expect_http() {  # expect_http <expected-code> <expected-detail or -> <label> <curl args...>
  local want="$1" detail="$2" label="$3"; shift 3
  local code
  code="$(http "$TMP_DIR/expect.json" "$@")"
  [[ "$code" == "$want" ]] || fail "${label}: expected HTTP ${want}, got ${code} ($(head -c 200 "$TMP_DIR/expect.json"))"
  if [[ "$detail" != "-" ]]; then
    json_check "$TMP_DIR/expect.json" "d == {'detail': '${detail}'}" "$label"
  fi
}

login() {  # login <login_id> <password> <cookie-jar> <body-out> <header-out>
  local code
  code="$(http "$4" -D "$5" -c "$3" -H 'Content-Type: application/json' \
    -d "{\"login_id\":\"$1\",\"password\":\"$2\"}" "${BASE_URL}/api/login")"
  [[ "$code" == "200" ]] || fail "login as $1 returned HTTP $code"
}

cookie_value() {  # cookie_value <header-file> <cookie-name>
  python3 - "$1" "$2" <<'PY'
import pathlib, sys
hdr, name = sys.argv[1:3]
for line in pathlib.Path(hdr).read_text(encoding="utf-8", errors="replace").splitlines():
    if line.lower().startswith("set-cookie:"):
        pair = line.split(":", 1)[1].strip().split(";", 1)[0]
        k, _, v = pair.partition("=")
        if k.strip() == name:
            print(v.strip())
            sys.exit(0)
sys.exit(1)
PY
}

psql_admin() {
  docker compose exec -T db psql -U postgres -d lab_press -X -q -t -A -c "$1"
}

echo "=== [0] Waiting for ${SERVICE_ID} on ${BASE_URL}/ready ==="
ready_ok=0
for _ in $(seq 1 40); do
  if curl -fsS -m 2 "${BASE_URL}/ready" -o "$TMP_DIR/ready.json" 2>/dev/null \
     && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("service")==sys.argv[2] else 1)' "$TMP_DIR/ready.json" "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "${SERVICE_ID} did not become ready on ${BASE_URL} (another service on the port, or not started)"

api_cid="$(docker compose ps -q api)"
gw_cid="$(docker compose ps -q gateway)"
db_cid="$(docker compose ps -q db)"
[[ -n "$api_cid" && -n "$gw_cid" && -n "$db_cid" ]] || fail "lab containers not found in this compose project"

echo "=== [P] Published ports: only gateway on 127.0.0.1:${PORT} (compose config and docker inspect) ==="
docker compose config --format json > "$TMP_DIR/config.json"
docker inspect "$api_cid" "$gw_cid" "$db_cid" > "$TMP_DIR/inspect.json"
python3 - "$TMP_DIR/config.json" "$TMP_DIR/inspect.json" "$PORT" <<'PY'
import json, pathlib, sys
cfg = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
ins = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
port = sys.argv[3]
published = {name: svc.get("ports") or [] for name, svc in cfg["services"].items() if svc.get("ports")}
if set(published) != {"gateway"}:
    sys.exit(f"FAIL: services with published ports: {sorted(published)} (expected only gateway)")
for p in published["gateway"]:
    if p.get("host_ip") != "127.0.0.1" or str(p.get("published")) != port:
        sys.exit(f"FAIL: gateway port is not 127.0.0.1:{port}: {p}")
for c in ins:
    for cport, binds in (c["NetworkSettings"]["Ports"] or {}).items():
        for b in binds or []:
            if b.get("HostIp") != "127.0.0.1":
                sys.exit(f"FAIL: {c['Name']} {cport} bound to {b}")
print("PASS [P]: only gateway publishes, and only on 127.0.0.1.")
PY
pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status") if l.startswith("Uid:")][0])' | /usr/bin/tr -d '\r\n')"
[[ "$pid1_uid" =~ ^[0-9]+$ && "$pid1_uid" != "0" ]] || fail "api PID 1 should run as a non-root user (uid=${pid1_uid})"

echo "=== [1] Layer 1: URL fetch checks resolved and redirected addresses before connecting ==="
login author_ito demo-pass-ito "$TMP_DIR/ito.jar" "$TMP_DIR/ito_login.json" "$TMP_DIR/ito_login.hdr"

# 内部の宛先の代わりに、api と同じ internal ネットワークへ一時的な受け手（Nginx）を置き、届いたかをログで確かめる
project="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$api_cid")"
api_net="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$api_cid" | awk '{print $1}')"
CANARY="${project}-canary-$(rand)"
docker run -d --rm --name "$CANARY" --network "$api_net" --network-alias lab-canary nginx:1.27-alpine >/dev/null
canary_ip="$(docker inspect -f "{{(index .NetworkSettings.Networks \"${api_net}\").IPAddress}}" "$CANARY")"
mark="$(rand)"
control_ok=0
for _ in $(seq 1 15); do
  if docker compose exec -T api python3 -c "import urllib.request,urllib.error
try: urllib.request.urlopen('http://lab-canary/ctl-${mark}', timeout=2)
except urllib.error.HTTPError: pass" >/dev/null 2>&1; then
    control_ok=1
    break
  fi
  sleep 1
done
{ [[ "$control_ok" -eq 1 ]] && docker logs "$CANARY" 2>&1 | grep -q "ctl-${mark}"; } \
  || fail "control: the temporary receiver on ${api_net} was not reachable from api"

for url in \
  "http://lab-canary/pv-${mark}" \
  "http://${canary_ip}/pv-${mark}" \
  "http://api/internal/status" \
  "http://api:8000/internal/status" \
  "http://db/" \
  "http://localhost/" \
  "http://169.254.169.254/" \
  "http://[::1]/" \
  "file:///etc/hostname" \
  "ftp://lab-canary/pv-${mark}"; do
  expect_http 403 destination_not_allowed "preview ${url}" -b "$TMP_DIR/ito.jar" -H 'Content-Type: application/json' \
    -d "{\"url\":\"${url}\"}" "${BASE_URL}/api/previews"
done
if docker logs "$CANARY" 2>&1 | grep -q "pv-${mark}"; then
  fail "a refused preview still reached the internal receiver"
fi
expect_http 401 authentication_required "preview without login" -H 'Content-Type: application/json' \
  -d '{"url":"http://lab-canary/"}' "${BASE_URL}/api/previews"

# 判定の単体検査（通信しない模擬応答 MockTransport と、名前解決を差し替えた resolver で確かめる）
docker compose exec -T api python3 - <<'PY'
import ipaddress, sys
import httpx
import preview

PUBLIC = "93.184.215.14"   # グローバルアドレスの例。MockTransport が応答するため接続はしない
OTHER_PUBLIC = "93.184.215.15"
table = {"news.sample.test": [PUBLIC], "mirror.sample.test": [OTHER_PUBLIC],
         "internal.sample.test": ["10.1.2.3"], "mixed.sample.test": [PUBLIC, "10.0.0.8"]}
def resolver(host, port):
    if host in table:
        return table[host]
    ipaddress.ip_address(host)  # IP アドレスの直書きはそのまま返す（それ以外の名前は検査の誤り）
    return [host]

def run(url, routes):
    seen = []
    def handler(req):
        seen.append((req.url.host, req.headers.get("host"), req.url.path))
        status, extra = routes[req.url.path]
        if status in (301, 302, 303, 307, 308):
            return httpx.Response(status, headers={"Location": extra})
        return httpx.Response(status, html=f"<title>{extra}</title>")
    try:
        out = preview.fetch_preview(url, transport=httpx.MockTransport(handler), resolver=resolver)
        return "ok", out, seen
    except preview.PreviewBlocked:
        return "blocked", None, seen
    except preview.PreviewFailed:
        return "failed", None, seen

def need(cond, msg):
    if not cond:
        sys.exit(f"FAIL: {msg}")

r, out, seen = run("http://news.sample.test/article", {"/article": (200, "Sample public page")})
need(r == "ok" and out["title"] == "Sample public page", f"public page should be previewed: {r} {out}")
need(seen == [(PUBLIC, "news.sample.test", "/article")], f"should connect to the checked address with the original Host: {seen}")

r, out, seen = run("http://news.sample.test/moved", {"/moved": (302, "http://mirror.sample.test/next"), "/next": (200, "Moved page")})
need(r == "ok" and out["title"] == "Moved page" and [s[0] for s in seen] == [PUBLIC, OTHER_PUBLIC], f"redirect to a public host should work: {r} {seen}")

for loc in ("http://10.0.0.5/x", "http://internal.sample.test/x", "http://127.0.0.1/x", "http://169.254.169.254/x"):
    r, out, seen = run("http://news.sample.test/moved", {"/moved": (302, loc)})
    need(r == "blocked" and len(seen) == 1, f"redirect to {loc} should be refused before connecting: {r} {seen}")

r, out, seen = run("http://mixed.sample.test/", {"/": (200, "x")})
need(r == "blocked" and seen == [], f"a name with any internal address should be refused: {r} {seen}")
r, out, seen = run("http://news.sample.test:8080/", {"/": (200, "x")})
need(r == "blocked" and seen == [], f"non-standard port should be refused: {r} {seen}")
r, out, seen = run("http://news.sample.test/loop", {"/loop": (302, "/loop")})
need(r == "failed" and len(seen) == preview.MAX_REDIRECTS + 1, f"redirect loop should stop: {r} {len(seen)}")

for addr, want in (("127.0.0.1", False), ("10.0.0.1", False), ("172.16.0.1", False), ("192.168.1.1", False),
                   ("169.254.169.254", False), ("0.0.0.0", False), ("224.0.0.1", False), ("::1", False),
                   ("fc00::1", False), ("fe80::1", False), (PUBLIC, True)):
    need(preview.ip_allowed(addr) is want, f"ip_allowed({addr}) should be {want}")
print("  unit: pinned connection, redirect re-check, mixed resolution, port, loop, address table OK")
PY
echo "PASS [1]: internal names/addresses refused before connecting (receiver not reached); public pages and public redirects still work."

echo "=== [2] Layer 2: internal status page requires a token and drops query strings ==="
trace="trace-$(rand)"
expect_http 200 - "public list with a trace query" "${BASE_URL}/api/articles?lab_trace=${trace}"
for hdr in "" "X-Status-Token: wrong-token-value-000000"; do
  out="$(docker compose exec -T gateway sh -c "wget -S -q -T 5 -O - ${hdr:+--header '$hdr'} http://api:8000/internal/status 2>&1; echo rc=\$?")"
  echo "$out" | grep -q "HTTP/1.1 401" || fail "status page from another internal container should be 401 (header='${hdr}'): ${out:0:300}"
  if echo "$out" | grep -q "$trace"; then fail "status page leaked the trace query to another internal container"; fi
done
token="$(docker compose exec -T api printenv LAB_STATUS_TOKEN | /usr/bin/tr -d '\r\n')"
[[ ${#token} -ge 16 ]] || fail "LAB_STATUS_TOKEN is not set in api"
docker compose exec -T api python3 - "$token" "$trace" <<'PY'
import json, sys, urllib.error, urllib.request
token, trace = sys.argv[1:3]
def get(headers):
    req = urllib.request.Request("http://127.0.0.1:8000/internal/status", headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()
code, body = get({})
if code != 401 or trace in body:
    sys.exit(f"FAIL: loopback without token should be 401, got {code}")
code, body = get({"X-Status-Token": token})
if code != 200:
    sys.exit(f"FAIL: status page with the token should be 200, got {code}")
d = json.loads(body)
rows = d["recent"] + d["in_flight"]
if trace in body or "lab_trace" in body or any("?" in r.get("path", "") or "url" in r for r in rows):
    sys.exit("FAIL: status page still shows query strings")
if not any(r.get("path") == "/api/articles" for r in d["recent"]):
    sys.exit("FAIL: status page should still list recent paths (positive control)")
print("  loopback: 401 without token; 200 with token and paths only")
PY
expect_http 404 - "/internal/status through the gateway" "${BASE_URL}/internal/status"
docker compose logs --no-color gateway api > "$TMP_DIR/logs.txt" 2>&1
if grep -q "$trace" "$TMP_DIR/logs.txt"; then fail "container logs recorded the trace query string"; fi
grep -q '"GET /api/articles"' "$TMP_DIR/logs.txt" || fail "control: gateway access log should still record paths"
echo "PASS [2]: 401 without/with wrong token from other containers and loopback; token view and logs keep paths only."

echo "=== [3] Layer 3: session only from an HttpOnly cookie; session IDs in the URL are refused ==="
login reader_sato demo-pass-sato "$TMP_DIR/sato.jar" "$TMP_DIR/sato_login.json" "$TMP_DIR/sato_login.hdr"
sid="$(cookie_value "$TMP_DIR/sato_login.hdr" lab_session)" || fail "login did not set lab_session"
grep -i '^set-cookie: lab_session=' "$TMP_DIR/sato_login.hdr" | grep -i 'httponly' | grep -qi 'samesite=lax' \
  || fail "lab_session cookie must be HttpOnly and SameSite=Lax"
json_check "$TMP_DIR/sato_login.json" 'set(d) == {"user"} and d["user"]["login_id"] == "reader_sato"' "login body has no session id"
if grep -q "$sid" "$TMP_DIR/sato_login.json"; then fail "login body contains the session id"; fi
login author_yamada demo-pass-yamada "$TMP_DIR/yamada.jar" "$TMP_DIR/yamada_login.json" "$TMP_DIR/yamada_login.hdr"
other_sid="$(cookie_value "$TMP_DIR/yamada_login.hdr" lab_session)" || fail "login did not set lab_session"

expect_http 200 - "me with cookie" -b "$TMP_DIR/sato.jar" "${BASE_URL}/api/me"
json_check "$TMP_DIR/expect.json" 'd["user"]["login_id"] == "reader_sato"' "me with cookie"
expect_http 401 authentication_required "me without session" "${BASE_URL}/api/me"
expect_http 400 session_in_url_not_allowed "me ?sid=" "${BASE_URL}/api/me?sid=${sid}"
expect_http 400 session_in_url_not_allowed "my articles ?sid=" "${BASE_URL}/api/my/articles?sid=${sid}"
expect_http 400 session_in_url_not_allowed "me ?session_id=" "${BASE_URL}/api/me?session_id=${sid}"
expect_http 400 session_in_url_not_allowed "me ?SID=" "${BASE_URL}/api/me?SID=${sid}"
expect_http 400 session_in_url_not_allowed "cookie + other user's ?sid=" -b "$TMP_DIR/sato.jar" "${BASE_URL}/api/me?sid=${other_sid}"
echo "PASS [3]: HttpOnly cookie works; ?sid= / ?session_id= / ?SID= refused with 400 even alongside a cookie."

echo "=== [4] Layer 4: index holds public articles only; search role and DB network are narrowed ==="
expect_http 200 - "search seeded markers" "${BASE_URL}/api/search?q=lab-marker-seed"
json_check "$TMP_DIR/expect.json" 'd == {"items": []}' "seeded draft/deleted documents are not searchable"
expect_http 200 - "search public article" "${BASE_URL}/api/search?q=%E7%A7%8B%E7%A5%AD"
json_check "$TMP_DIR/expect.json" '[x["article_id"] for x in d["items"]] == [1]' "public article is searchable (positive control)"
seed_left="$(psql_admin "SELECT count(*) FROM lab_search_documents d JOIN lab_articles a USING (article_id) WHERE a.status <> 'published' OR a.deleted_at IS NOT NULL")"
[[ "$seed_left" == "0" ]] || fail "index still holds ${seed_left} non-public articles"

login author_kato demo-pass-kato "$TMP_DIR/kato.jar" "$TMP_DIR/kato_login.json" "$TMP_DIR/kato_login.hdr"
mark4="lab-marker-run-$(rand)"
expect_http 201 - "create article" -b "$TMP_DIR/kato.jar" -H 'Content-Type: application/json' \
  -d "{\"title\":\"一時的な記事\",\"body\":\"本文 ${mark4}\",\"status\":\"published\"}" "${BASE_URL}/api/articles"
aid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["article_id"])' "$TMP_DIR/expect.json")"
search_has() {  # search_has <yes|no> <label>
  local code
  code="$(http "$TMP_DIR/s.json" "${BASE_URL}/api/search?q=${mark4}")"
  [[ "$code" == "200" ]] || fail "search returned HTTP $code"
  local n
  n="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["items"]))' "$TMP_DIR/s.json")"
  local rows
  rows="$(psql_admin "SELECT count(*) FROM lab_search_documents WHERE article_id = ${aid}")"
  if [[ "$1" == "yes" ]]; then
    [[ "$n" == "1" && "$rows" == "1" ]] || fail "$2: expected the article in search/index (search=${n}, index=${rows})"
  else
    [[ "$n" == "0" && "$rows" == "0" ]] || fail "$2: expected the article gone from search/index (search=${n}, index=${rows})"
  fi
}
search_has yes "after publish"
expect_http 200 - "to draft" -X PATCH -b "$TMP_DIR/kato.jar" -H 'Content-Type: application/json' -d '{"status":"draft"}' "${BASE_URL}/api/articles/${aid}"
search_has no "after draft"
expect_http 200 - "republish" -X PATCH -b "$TMP_DIR/kato.jar" -H 'Content-Type: application/json' -d '{"status":"published"}' "${BASE_URL}/api/articles/${aid}"
search_has yes "after republish"
expect_http 200 - "delete" -X DELETE -b "$TMP_DIR/kato.jar" "${BASE_URL}/api/articles/${aid}"
search_has no "after delete"

docker compose exec -T api python3 - <<'PY'
import os, sys
import psycopg
dsn = os.environ["SEARCH_DATABASE_URL"]
denied = {
    "articles": "SELECT body FROM lab_articles LIMIT 1",
    "users": "SELECT email FROM lab_users LIMIT 1",
    "sessions": "SELECT session_id FROM lab_sessions LIMIT 1",
    "index_other_column": "SELECT indexed_at FROM lab_search_documents LIMIT 1",
    "index_insert": "INSERT INTO lab_search_documents (article_id, title, body) VALUES (999999, 'x', 'x')",
    "index_delete": "DELETE FROM lab_search_documents",
    "audit": "SELECT * FROM lab_staff_audit_logs LIMIT 1",
}
with psycopg.connect(dsn, autocommit=True) as conn:
    conn.execute("SELECT article_id, title, body FROM lab_search_documents LIMIT 1").fetchall()
    for label, sql in denied.items():
        try:
            conn.execute(sql)
            sys.exit(f"FAIL: lab_search {label} unexpectedly succeeded")
        except psycopg.Error as exc:
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: lab_search {label} failed with sqlstate={exc.sqlstate}")
try:
    psycopg.connect("host=db dbname=lab_press user=lab_search connect_timeout=3").close()
    sys.exit("FAIL: lab_search connected without a password")
except psycopg.OperationalError as exc:
    if "password" not in str(exc).lower():
        sys.exit(f"FAIL: unexpected error for password-less login: {exc}")
app = os.environ["DATABASE_URL"]
with psycopg.connect(app, autocommit=True) as conn:
    for label, sql in {"audit_select": "SELECT * FROM lab_staff_audit_logs LIMIT 1",
                       "audit_update": "UPDATE lab_staff_audit_logs SET decision = 'allowed'",
                       "audit_delete": "DELETE FROM lab_staff_audit_logs"}.items():
        try:
            conn.execute(sql)
            sys.exit(f"FAIL: lab_app {label} unexpectedly succeeded")
        except psycopg.Error as exc:
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: lab_app {label} failed with sqlstate={exc.sqlstate}")
print("  lab_search: index columns only (7 operations 42501), no password-less login; lab_app: audit log append-only")
PY

db_net_ok=0
for net in $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$db_cid"); do
  rc=0; docker run --rm --network "$net" postgres:16-alpine pg_isready -h db -p 5432 -t 3 >/dev/null 2>&1 || rc=$?
  if [[ "$rc" == "0" ]]; then db_net_ok=1; fi
done
[[ "$db_net_ok" -eq 1 ]] || fail "control: a probe on db's own network could not reach db"
for net in $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$gw_cid"); do
  rc=0; docker run --rm --network "$net" postgres:16-alpine pg_isready -h db -p 5432 -t 3 >/dev/null 2>&1 || rc=$?
  [[ "$rc" == "2" ]] || fail "a non-app container on gateway network ${net} reached db (pg_isready rc=${rc}, expected 2)"
done
echo "PASS [4]: index follows publish/draft/delete; lab_search reads index columns only; db unreachable from gateway networks."

echo "=== [5] Layer 5: staff API needs an extra confirmation bound to the session, and its decisions are audited ==="
start_id="$(psql_admin "SELECT coalesce(max(log_id), 0) FROM lab_staff_audit_logs")"
[[ "$start_id" =~ ^[0-9]+$ ]] || fail "could not read audit log position"
otp_now() {
  python3 - "$1" <<'PY'
import hashlib, hmac, sys, time
key, shift = b"demo-staff-otp-key-mori-not-secret", int(sys.argv[1])
def totp(at):
    mac = hmac.new(key, int(at // 30).to_bytes(8, "big"), hashlib.sha1).digest()
    o = mac[-1] & 0x0F
    return f"{(int.from_bytes(mac[o:o + 4], 'big') & 0x7FFFFFFF) % 1000000:06d}"
if shift == 0:
    print(totp(time.time()))
else:  # どの時間窓でも正しくないコード
    valid = {totp(time.time() + d * 30) for d in (-2, -1, 0, 1, 2)}
    print(next(f"{n:06d}" for n in range(1000000) if f"{n:06d}" not in valid))
PY
}
expect_http 403 staff_only "reader on staff stats" -b "$TMP_DIR/sato.jar" "${BASE_URL}/api/staff/stats"
login staff_mori demo-pass-mori "$TMP_DIR/mori.jar" "$TMP_DIR/mori_login.json" "$TMP_DIR/mori_login.hdr"
cp "$TMP_DIR/mori.jar" "$TMP_DIR/mori_session_only.jar"
expect_http 403 staff_confirmation_required "stats with staff session only" -b "$TMP_DIR/mori.jar" "${BASE_URL}/api/staff/stats"
expect_http 403 staff_confirmation_required "status change with staff session only" -b "$TMP_DIR/mori.jar" \
  -H 'Content-Type: application/json' -d '{"status":"hidden"}' "${BASE_URL}/api/staff/articles/5/status"
expect_http 200 - "article 5 unchanged" "${BASE_URL}/api/articles/5"
expect_http 401 invalid_otp "confirm with a wrong code" -b "$TMP_DIR/mori.jar" -H 'Content-Type: application/json' \
  -d "{\"otp\":\"$(otp_now 1)\"}" "${BASE_URL}/api/staff/confirm"
expect_http 200 - "confirm with the current code" -D "$TMP_DIR/confirm.hdr" -b "$TMP_DIR/mori.jar" -c "$TMP_DIR/mori.jar" \
  -H 'Content-Type: application/json' -d "{\"otp\":\"$(otp_now 0)\"}" "${BASE_URL}/api/staff/confirm"
grep -i '^set-cookie: lab_staff_confirm=' "$TMP_DIR/confirm.hdr" | grep -qi 'httponly' || fail "confirmation cookie must be HttpOnly"
confirm_token="$(cookie_value "$TMP_DIR/confirm.hdr" lab_staff_confirm)" || fail "confirmation cookie missing"
expect_http 200 - "stats after confirmation" -b "$TMP_DIR/mori.jar" "${BASE_URL}/api/staff/stats"
json_check "$TMP_DIR/expect.json" 'd["total_users"] == 5' "stats body"
expect_http 200 - "hide article 5" -b "$TMP_DIR/mori.jar" -H 'Content-Type: application/json' -d '{"status":"hidden"}' "${BASE_URL}/api/staff/articles/5/status"
expect_http 404 - "article 5 hidden" "${BASE_URL}/api/articles/5"
expect_http 200 - "publish article 5" -b "$TMP_DIR/mori.jar" -H 'Content-Type: application/json' -d '{"status":"published"}' "${BASE_URL}/api/staff/articles/5/status"
expect_http 200 - "article 5 restored" "${BASE_URL}/api/articles/5"
login staff_mori demo-pass-mori "$TMP_DIR/mori2.jar" "$TMP_DIR/mori2_login.json" "$TMP_DIR/mori2_login.hdr"
mori2_sid="$(cookie_value "$TMP_DIR/mori2_login.hdr" lab_session)" || fail "second staff login did not set a session"
expect_http 403 staff_confirmation_required "another session + confirmation cookie of the first session" \
  -H "Cookie: lab_session=${mori2_sid}; lab_staff_confirm=${confirm_token}" "${BASE_URL}/api/staff/stats"
expect_http 403 staff_confirmation_required "confirmed session id without the confirmation cookie" -b "$TMP_DIR/mori_session_only.jar" "${BASE_URL}/api/staff/stats"
expect_http 401 authentication_required "staff stats without login" "${BASE_URL}/api/staff/stats"
# 確認済みの従業員でも、対象の記事が無い（存在しない・削除済み）操作は 404 で、拒否として記録される
expect_http 404 not_found "status change on a missing article" -b "$TMP_DIR/mori.jar" \
  -H 'Content-Type: application/json' -d '{"status":"hidden"}' "${BASE_URL}/api/staff/articles/999999999/status"
expect_http 404 not_found "status change on a deleted article" -b "$TMP_DIR/mori.jar" \
  -H 'Content-Type: application/json' -d '{"status":"published"}' "${BASE_URL}/api/staff/articles/4/status"
# 確認済みの Cookie があっても、URL にセッション識別子があれば 400 で、拒否として記録される
expect_http 400 session_in_url_not_allowed "confirmed stats with ?sid=" -b "$TMP_DIR/mori.jar" "${BASE_URL}/api/staff/stats?sid=dummy"
expect_http 400 session_in_url_not_allowed "confirmed status change with ?sid=" -b "$TMP_DIR/mori.jar" \
  -H 'Content-Type: application/json' -d '{"status":"hidden"}' "${BASE_URL}/api/staff/articles/5/status?sid=dummy"
expect_http 400 session_in_url_not_allowed "confirm with ?sid=" -b "$TMP_DIR/mori.jar" \
  -H 'Content-Type: application/json' -d "{\"otp\":\"$(otp_now 0)\"}" "${BASE_URL}/api/staff/confirm?sid=dummy"
expect_http 200 - "article 5 still published" "${BASE_URL}/api/articles/5"

psql_admin "SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM (SELECT log_id, actor_user_id, peer_ip, forwarded_for, action, target_ref, decision FROM lab_staff_audit_logs WHERE log_id > ${start_id}) t" > "$TMP_DIR/audit.json"
python3 - "$TMP_DIR/audit.json" <<'PY'
import ipaddress, json, pathlib, sys
rows = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
expected = [
    (4, "staff.stats", "all", "denied_not_staff"),
    (5, "staff.stats", "all", "denied_confirmation_required"),
    (5, "staff.article_status", "article:5:hidden", "denied_confirmation_required"),
    (5, "staff.confirm", "-", "denied_invalid_otp"),
    (5, "staff.confirm", "-", "allowed"),
    (5, "staff.stats", "all", "allowed"),
    (5, "staff.article_status", "article:5:hidden", "allowed"),
    (5, "staff.article_status", "article:5:published", "allowed"),
    (5, "staff.stats", "all", "denied_confirmation_required"),
    (5, "staff.stats", "all", "denied_confirmation_required"),
    (None, "staff.stats", "all", "denied_unauthenticated"),
    (5, "staff.article_status", "article:999999999:hidden", "denied_not_found"),
    (5, "staff.article_status", "article:4:published", "denied_not_found"),
    (None, "staff.stats", "all", "denied_session_in_url"),
    (None, "staff.article_status", "article:5:hidden", "denied_session_in_url"),
    (None, "staff.confirm", "-", "denied_session_in_url"),
]
actual = [(r["actor_user_id"], r["action"], r["target_ref"], r["decision"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for r in rows:
    try:
        ipaddress.ip_address(r["peer_ip"]); ipaddress.ip_address(r["forwarded_for"])
    except ValueError:
        sys.exit(f"FAIL: audit row lacks connection source addresses: {r}")
print(f"  audit: {len(rows)} rows matched 1-to-1 with source addresses")
PY
echo "PASS [5]: staff session alone is refused; confirmation cookie is bound to its session; all 16 decisions audited (incl. 404 and session-in-URL refusals)."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
