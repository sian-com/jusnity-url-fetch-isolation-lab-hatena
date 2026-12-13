#!/usr/bin/env bash
# main（脆弱性のある構成）で、5つの層の防御が欠けていることを1層ずつ確かめる。
# 攻撃の再現ではなく「構成の差分」を見る検査で、通信はすべてこのラボの Docker ネットワークの中で完結する。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-25220}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-url-fetch-isolation-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
rand() { python3 -c 'import secrets; print(secrets.token_hex(6))'; }

# JSON ファイルを読み、Python の式（変数 d）が真かを確かめる。偽なら終了コード 1。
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

# HTTP の状態コードを返し、本文を $1 に書く
http() {
  local out="$1"; shift
  curl -sS -m 10 -o "$out" -w '%{http_code}' "$@"
}

login() {  # login <login_id> <password> <cookie-jar> <body-out> <header-out>
  local code
  code="$(http "$4" -D "$5" -c "$3" -H 'Content-Type: application/json' \
    -d "{\"login_id\":\"$1\",\"password\":\"$2\"}" "${BASE_URL}/api/login")"
  [[ "$code" == "200" ]] || fail "login as $1 returned HTTP $code"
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

echo "=== [1] Layer 1: URL fetch destination check only looks at the hostname string ==="
login author_ito demo-pass-ito "$TMP_DIR/ito.jar" "$TMP_DIR/ito_login.json" "$TMP_DIR/ito_login.hdr"
code="$(http "$TMP_DIR/pv_internal.json" -b "$TMP_DIR/ito.jar" -H 'Content-Type: application/json' \
  -d '{"url":"http://api:8000/internal/status"}' "${BASE_URL}/api/previews")"
[[ "$code" == "200" ]] || fail "preview of an internal-name destination returned HTTP $code (expected 200 on main)"
json_check "$TMP_DIR/pv_internal.json" 'd.get("status_code") == 200 and "in_flight" in d.get("excerpt", "")' "preview reached internal status page"

control_code="$(http "$TMP_DIR/pv_localhost.json" -b "$TMP_DIR/ito.jar" -H 'Content-Type: application/json' \
  -d '{"url":"http://localhost:8000/internal/status"}' "${BASE_URL}/api/previews")"
[[ "$control_code" == "403" ]] || fail "control: the literal 'localhost' should be refused even on main (got HTTP $control_code)"

# 判定の位置を確かめる：名前解決の結果と、リダイレクトの先が判定にかからないこと（通信しない模擬応答で確認）
docker compose exec -T api python3 - <<'PY'
import ipaddress, socket, sys
import httpx
import preview

resolved = {ai[4][0] for ai in socket.getaddrinfo("api", 8000, proto=socket.IPPROTO_TCP)}
if not resolved or not all(ipaddress.ip_address(a).is_private for a in resolved):
    sys.exit(f"FAIL: expected the service name to resolve to private addresses, got {resolved}")
if preview.preview_destination_allowed("http://api:8000/") is not True:
    sys.exit("FAIL: expected main's check to allow a name that resolves to a private address")

seen = []
def handler(req: httpx.Request) -> httpx.Response:
    seen.append(str(req.url))
    if req.url.host == "news.sample.test":
        return httpx.Response(302, headers={"Location": "http://10.0.0.5/internal-only"})
    return httpx.Response(200, html="<title>internal-only page</title>")

out = preview.fetch_preview("http://news.sample.test/moved", transport=httpx.MockTransport(handler))
if out.get("title") != "internal-only page" or seen != ["http://news.sample.test/moved", "http://10.0.0.5/internal-only"]:
    sys.exit(f"FAIL: expected main to follow the redirect without re-checking; seen={seen} out={out}")
print(f"  name 'api' resolves to {sorted(resolved)} and is allowed; redirect to a private address was followed")
PY
echo "REPRODUCED Layer 1: the check runs on the input string only (not on resolved or redirected addresses)."

echo "=== [2] Layer 2: internal status page is open without auth and shows full URLs with query strings ==="
trace="trace-$(rand)"
code="$(http "$TMP_DIR/trace.json" "${BASE_URL}/api/articles?lab_trace=${trace}")"
[[ "$code" == "200" ]] || fail "public article list returned HTTP $code"
docker compose exec -T gateway wget -q -T 5 -O - "http://api:8000/internal/status" > "$TMP_DIR/status_from_gateway.json" \
  || fail "internal status page was not readable from another internal container"
json_check "$TMP_DIR/status_from_gateway.json" "any('lab_trace=${trace}' in r.get('url', '') for r in d.get('recent', []))" "status page shows query string"
ext_code="$(http "$TMP_DIR/ext_status.txt" "${BASE_URL}/internal/status")"
[[ "$ext_code" == "404" ]] || fail "control: /internal/status through the gateway should be 404 (got HTTP $ext_code)"
echo "REPRODUCED Layer 2: another internal container read /internal/status without credentials, including '?lab_trace=${trace}'."

echo "=== [3] Layer 3: a session ID in the URL query is accepted on its own ==="
login reader_sato demo-pass-sato "$TMP_DIR/sato.jar" "$TMP_DIR/sato_login.json" "$TMP_DIR/sato_login.hdr"
sid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("session_id") or "")' "$TMP_DIR/sato_login.json")"
[[ -n "$sid" ]] || fail "expected the login response body to include session_id on main"
if grep -i '^set-cookie: lab_session=' "$TMP_DIR/sato_login.hdr" | grep -qi 'httponly'; then
  fail "expected the session cookie to lack HttpOnly on main"
fi
code="$(http "$TMP_DIR/me_query.json" "${BASE_URL}/api/me?sid=${sid}")"
[[ "$code" == "200" ]] || fail "/api/me?sid= without a cookie returned HTTP $code (expected 200 on main)"
json_check "$TMP_DIR/me_query.json" 'd["user"]["login_id"] == "reader_sato"' "query session accepted"
noauth_code="$(http "$TMP_DIR/me_none.json" "${BASE_URL}/api/me")"
[[ "$noauth_code" == "401" ]] || fail "control: /api/me without any session should be 401 (got HTTP $noauth_code)"
echo "REPRODUCED Layer 3: '/api/me?sid=…' authenticated as reader_sato without any cookie; cookie lacks HttpOnly."

echo "=== [4] Layer 4: search index keeps drafts/deleted articles, and the search role is open to other internal containers ==="
code="$(http "$TMP_DIR/search_seed.json" "${BASE_URL}/api/search?q=lab-marker-seed")"
[[ "$code" == "200" ]] || fail "search returned HTTP $code"
json_check "$TMP_DIR/search_seed.json" 'any("lab-marker-seed-draft-01" in x.get("snippet", "") for x in d["items"]) and any("lab-marker-seed-deleted-02" in x.get("snippet", "") for x in d["items"])' "seeded draft/deleted documents are searchable"

login author_kato demo-pass-kato "$TMP_DIR/kato.jar" "$TMP_DIR/kato_login.json" "$TMP_DIR/kato_login.hdr"
mark="lab-marker-run-$(rand)"
code="$(http "$TMP_DIR/created.json" -b "$TMP_DIR/kato.jar" -H 'Content-Type: application/json' \
  -d "{\"title\":\"一時的な記事\",\"body\":\"本文 ${mark}\",\"status\":\"published\"}" "${BASE_URL}/api/articles")"
[[ "$code" == "201" ]] || fail "create article returned HTTP $code"
aid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["article_id"])' "$TMP_DIR/created.json")"
for step in draft delete; do
  if [[ "$step" == "draft" ]]; then
    code="$(http "$TMP_DIR/step.json" -X PATCH -b "$TMP_DIR/kato.jar" -H 'Content-Type: application/json' -d '{"status":"draft"}' "${BASE_URL}/api/articles/${aid}")"
  else
    code="$(http "$TMP_DIR/step.json" -X DELETE -b "$TMP_DIR/kato.jar" "${BASE_URL}/api/articles/${aid}")"
  fi
  [[ "$code" == "200" ]] || fail "article ${step} returned HTTP $code"
  http "$TMP_DIR/search_run.json" "${BASE_URL}/api/search?q=${mark}" >/dev/null
  json_check "$TMP_DIR/search_run.json" "any('${mark}' in x.get('snippet', '') for x in d['items'])" "index kept the article after ${step}"
done

gw_cid="$(docker compose ps -q gateway)"
[[ -n "$gw_cid" ]] || fail "gateway container not found"
reached=0
for net in $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$gw_cid"); do
  if out="$(docker run --rm --network "$net" postgres:16-alpine psql -w -h db -U lab_search -d lab_press -X -t -A \
        -c "SELECT count(*) FROM lab_sessions" 2>/dev/null)" && [[ "$out" =~ ^[0-9]+$ ]]; then
    echo "  from a non-app container on ${net}: lab_search (no password) read lab_sessions count=${out}"
    reached=1
  fi
done
[[ "$reached" -eq 1 ]] || fail "expected the search role to be reachable without a password from a non-app container on main"
echo "REPRODUCED Layer 4: drafts/deleted stay searchable, and a non-app container read the DB as lab_search without a password."

echo "=== [5] Layer 5: a staff session alone opens the staff API, and nothing is audited ==="
pre_audit="$(psql_admin "SELECT count(*) FROM lab_staff_audit_logs")"
login staff_mori demo-pass-mori "$TMP_DIR/mori.jar" "$TMP_DIR/mori_login.json" "$TMP_DIR/mori_login.hdr"
code="$(http "$TMP_DIR/stats.json" -b "$TMP_DIR/mori.jar" "${BASE_URL}/api/staff/stats")"
[[ "$code" == "200" ]] || fail "staff stats without confirmation returned HTTP $code (expected 200 on main)"
json_check "$TMP_DIR/stats.json" '"total_users" in d' "staff stats without confirmation"
code="$(http "$TMP_DIR/hide.json" -b "$TMP_DIR/mori.jar" -H 'Content-Type: application/json' -d '{"status":"hidden"}' "${BASE_URL}/api/staff/articles/5/status")"
[[ "$code" == "200" ]] || fail "staff status change without confirmation returned HTTP $code (expected 200 on main)"
pub_code="$(http "$TMP_DIR/a5.json" "${BASE_URL}/api/articles/5")"
[[ "$pub_code" == "404" ]] || fail "expected article 5 to be hidden after the staff change (got HTTP $pub_code)"
code="$(http "$TMP_DIR/unhide.json" -b "$TMP_DIR/mori.jar" -H 'Content-Type: application/json' -d '{"status":"published"}' "${BASE_URL}/api/staff/articles/5/status")"
[[ "$code" == "200" ]] || fail "restoring article 5 returned HTTP $code"
post_audit="$(psql_admin "SELECT count(*) FROM lab_staff_audit_logs")"
[[ "$pre_audit" =~ ^[0-9]+$ && "$post_audit" == "$pre_audit" ]] || fail "expected no new staff audit rows on main (pre=${pre_audit}, post=${post_audit})"
echo "REPRODUCED Layer 5: stats and a status change worked with the staff session alone; new audit rows = 0."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
