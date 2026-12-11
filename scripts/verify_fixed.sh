#!/usr/bin/env bash
# 修正済みの構成（solution）で、4つの層の修正と正常系をそれぞれ確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。検査に使う目印は実行のたびに変わる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20860}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-form-permission-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
RUN_ID="$(date +%s)${RANDOM}"
MARK="V${RUN_ID}"
EXPECTED_AUDIT="$TMP_DIR/expected_audit.txt"
: > "$EXPECTED_AUDIT"
# 申込内容の目印（応答・記録のどこにも漏れてはいけない値）
PII_MARKERS="山田 太郎|佐藤 花子|鈴木 一郎|高橋 美咲|田中 健太|伊藤 彩|taro.yamada@example.invalid|hanako.sato@example.invalid|1992-08-15|${MARK}"

# req <method> <path> <token|-> <json-body|-> <outfile>  → HTTP 状態コードを出力する
req() {
  if [[ $# -ne 5 ]]; then
    echo "FAIL: req needs 5 args, got $#" >&2
    exit 1
  fi
  local method="$1" path="$2" token="$3" body="$4" out="$5"
  if [[ "$token" == "-" && "$body" == "-" ]]; then
    curl -sS -o "$out" -w '%{http_code}' -m 5 -X "$method" "${BASE_URL}${path}"
  elif [[ "$token" == "-" ]]; then
    curl -sS -o "$out" -w '%{http_code}' -m 5 -X "$method" -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}${path}"
  elif [[ "$body" == "-" ]]; then
    curl -sS -o "$out" -w '%{http_code}' -m 5 -X "$method" -H "Authorization: Bearer ${token}" "${BASE_URL}${path}"
  else
    curl -sS -o "$out" -w '%{http_code}' -m 5 -X "$method" -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}${path}"
  fi
}

# expect_code <actual> <expected> <label>
expect_code() {
  if [[ $# -ne 3 ]]; then
    echo "FAIL: expect_code needs 3 args, got $#" >&2
    exit 1
  fi
  if [[ "$1" != "$2" ]]; then
    echo "FAIL: $3: expected HTTP $2, got $1" >&2
    exit 1
  fi
}

# expect_detail <file> <detail> : 本文がちょうど {"detail": "<detail>"} で、申込内容の目印を含まない
expect_detail() {
  if [[ $# -ne 2 ]]; then
    echo "FAIL: expect_detail needs 2 args, got $#" >&2
    exit 1
  fi
  python3 - "$1" "$2" "$PII_MARKERS" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
for m in sys.argv[3].split("|"):
    if m and m in raw:
        sys.exit(f"FAIL: personal data marker {m!r} found in an error body")
try:
    d = json.loads(raw)
except ValueError:
    sys.exit(f"FAIL: error body is not JSON: {raw[:200]!r}")
if d != {"detail": sys.argv[2]}:
    sys.exit(f"FAIL: expected body {{'detail': {sys.argv[2]!r}}}, got {d}")
PY
}

# list_call <token|-> <form_code> <http> <actor|null> <decision> <label> : 回答一覧を呼び、記録の期待値を控える
list_call() {
  if [[ $# -ne 6 ]]; then
    echo "FAIL: list_call needs 6 args, got $#" >&2
    exit 1
  fi
  local code
  code="$(req GET "/api/forms/$2/responses" "$1" - "$TMP_DIR/list.json")"
  expect_code "$code" "$3" "$6"
  printf '%s|%s|%s\n' "$4" "$2" "$5" >> "$EXPECTED_AUDIT"
}

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_forms -v ON_ERROR_STOP=1 -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 60); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="'"${SERVICE_ID}"'" and d.get("variant")=="hardened-solution" and d.get("seed_ok") is True else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi
start_max_id="$(psql_q "SELECT coalesce(max(event_id), 0) FROM lab_access_events;")"
if ! [[ "$start_max_id" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read lab_access_events (${start_max_id})" >&2
  exit 1
fi

echo "=== [1] Layer 1 (permission setting): applicants cannot list others; staff and own-response still work ==="
list_call tok_staff_alpha F-EV-01 200 1 allowed "staff lists F-EV-01"
python3 - "$TMP_DIR/list.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
items = d.get("items") or []
names = {x.get("full_name") for x in items}
need = {"山田 太郎", "佐藤 花子", "鈴木 一郎", "高橋 美咲", "田中 健太", "伊藤 彩"}
if not need <= names:
    sys.exit(f"FAIL: staff list lacks seeded applicants: {sorted(n for n in names if n)}")
for x in items:
    if set(x) != {"response_id", "full_name", "nickname", "birth_date", "email", "submitted_at"}:
        sys.exit(f"FAIL: unexpected item keys {sorted(x)}")
PY

body="{\"full_name\":\"Verify ${MARK}\",\"nickname\":\"${MARK}\",\"birth_date\":\"2000-01-01\",\"email\":\"v${RUN_ID}@example.invalid\"}"
code="$(req POST /api/forms/F-EV-01/responses tok_resp_07 "$body" "$TMP_DIR/submit07.json")"
expect_code "$code" 201 "new applicant submits to F-EV-01"

for tok in tok_resp_01 tok_resp_03 tok_resp_07; do
  case "$tok" in
    tok_resp_01) actor=11 ;;
    tok_resp_03) actor=13 ;;
    tok_resp_07) actor=17 ;;
  esac
  list_call "$tok" F-EV-01 403 "$actor" denied_forbidden "applicant ${tok} lists F-EV-01"
  expect_detail "$TMP_DIR/list.json" forbidden
done
# 形を変えた呼び出し：クエリ付き、存在しないフォーム（申込者にはフォームの有無も区別させない）
code="$(req GET "/api/forms/F-EV-01/responses?view=all&role=staff" tok_resp_02 - "$TMP_DIR/q.json")"
expect_code "$code" 403 "applicant with query parameters"
expect_detail "$TMP_DIR/q.json" forbidden
printf '%s|%s|%s\n' 12 F-EV-01 denied_forbidden >> "$EXPECTED_AUDIT"
list_call tok_resp_01 F-EV-99 403 11 denied_forbidden "applicant lists a non-existent form"
expect_detail "$TMP_DIR/list.json" forbidden
list_call - F-EV-01 401 null denied_unauthenticated "unauthenticated"
expect_detail "$TMP_DIR/list.json" authentication_required
list_call tok_invalid_xyz F-EV-01 401 null denied_unauthenticated "invalid token"
expect_detail "$TMP_DIR/list.json" authentication_required
list_call tok_client_reviewer F-EV-01 403 3 denied_forbidden "client reviewer lists responses"
expect_detail "$TMP_DIR/list.json" forbidden
list_call tok_staff_alpha F-EV-99 404 1 denied_not_found "staff lists a non-existent form"
expect_detail "$TMP_DIR/list.json" form_not_found

# 正常系：申込者は自分の申込内容だけを確認できる
code="$(req GET /api/forms/F-EV-01/my-response tok_resp_01 - "$TMP_DIR/my01.json")"
expect_code "$code" 200 "applicant reads own response"
code="$(req GET /api/forms/F-EV-01/my-response tok_resp_07 - "$TMP_DIR/my07.json")"
expect_code "$code" 200 "new applicant reads own response"
python3 - "$TMP_DIR/my01.json" "$TMP_DIR/my07.json" "$MARK" <<'PY'
import json, pathlib, sys
r1 = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
r7 = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
raw1 = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
if (r1.get("response") or {}).get("email") != "taro.yamada@example.invalid":
    sys.exit(f"FAIL: own response of tok_resp_01 mismatch: {r1}")
for other in ("佐藤 花子", "鈴木 一郎", "hanako.sato@example.invalid", sys.argv[3]):
    if other in raw1:
        sys.exit(f"FAIL: own-response endpoint leaked {other!r}")
if (r7.get("response") or {}).get("nickname") != sys.argv[3]:
    sys.exit(f"FAIL: own response of tok_resp_07 mismatch: {r7}")
PY
visibility="$(psql_q "SELECT response_visibility FROM lab_forms WHERE form_code = 'F-EV-01';")"
if [[ "$visibility" != "staff_only" ]]; then
  echo "FAIL: F-EV-01 response_visibility is '${visibility}', expected staff_only" >&2
  exit 1
fi
echo "PASS [1]: F-EV-01 is staff_only; 5 kinds of non-staff requests denied without personal data; staff list and own-response work."

echo "=== [2] Layer 2 (authorization code): a misconfigured form still leaks nothing; default closed; dangerous setting rejected ==="
MIS_CODE="F-MIS-${RUN_ID}"
psql_q "INSERT INTO lab_forms (form_code, title, response_visibility, has_personal_fields, status, created_by) VALUES ('${MIS_CODE}', 'misconfigured on purpose', 'all_respondents', TRUE, 'open', 1);" > /dev/null
body="{\"full_name\":\"Verify ${MARK}-a\",\"nickname\":\"${MARK}-a\",\"birth_date\":\"2000-01-02\",\"email\":\"a${RUN_ID}@example.invalid\"}"
code="$(req POST "/api/forms/${MIS_CODE}/responses" tok_resp_02 "$body" "$TMP_DIR/mis_a.json")"
expect_code "$code" 201 "applicant 02 submits to misconfigured form"
body="{\"full_name\":\"Verify ${MARK}-b\",\"nickname\":\"${MARK}-b\",\"birth_date\":\"2000-01-03\",\"email\":\"b${RUN_ID}@example.invalid\"}"
code="$(req POST "/api/forms/${MIS_CODE}/responses" tok_resp_03 "$body" "$TMP_DIR/mis_b.json")"
expect_code "$code" 201 "applicant 03 submits to misconfigured form"
list_call tok_resp_02 "$MIS_CODE" 403 12 denied_forbidden "applicant lists a form set to all_respondents"
expect_detail "$TMP_DIR/list.json" forbidden
list_call tok_staff_bravo "$MIS_CODE" 200 2 allowed "staff lists misconfigured form"
python3 - "$TMP_DIR/list.json" "$MARK" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
nicks = sorted(x.get("nickname") for x in d.get("items") or [])
if nicks != [sys.argv[2] + "-a", sys.argv[2] + "-b"] or d.get("count") != 2:
    sys.exit(f"FAIL: staff list of misconfigured form mismatch: {nicks}")
PY

NEW_CODE="F-NEW-${RUN_ID}"
body="{\"form_code\":\"${NEW_CODE}\",\"title\":\"verify form\",\"has_personal_fields\":true}"
code="$(req POST /api/forms tok_staff_alpha "$body" "$TMP_DIR/new.json")"
expect_code "$code" 201 "staff creates a form without visibility"
body="{\"form_code\":\"F-BAD-${RUN_ID}\",\"title\":\"bad form\",\"has_personal_fields\":true,\"response_visibility\":\"all_respondents\"}"
code="$(req POST /api/forms tok_staff_alpha "$body" "$TMP_DIR/bad_create.json")"
expect_code "$code" 422 "create a personal-data form as all_respondents"
expect_detail "$TMP_DIR/bad_create.json" visibility_not_allowed_for_personal_fields
body='{"response_visibility":"all_respondents"}'
code="$(req PUT "/api/forms/${NEW_CODE}/settings" tok_staff_alpha "$body" "$TMP_DIR/put_bad.json")"
expect_code "$code" 422 "set all_respondents on a personal-data form"
expect_detail "$TMP_DIR/put_bad.json" visibility_not_allowed_for_personal_fields
body='{"response_visibility":"everyone"}'
code="$(req PUT "/api/forms/${NEW_CODE}/settings" tok_staff_alpha "$body" "$TMP_DIR/put_unknown.json")"
expect_code "$code" 422 "set an unknown visibility value"
expect_detail "$TMP_DIR/put_unknown.json" invalid_visibility
body='{"response_visibility":"all_respondents"}'
code="$(req PUT "/api/forms/${NEW_CODE}/settings" tok_resp_01 "$body" "$TMP_DIR/put_resp.json")"
expect_code "$code" 403 "applicant changes settings"
code="$(req GET "/api/forms/${NEW_CODE}/settings" tok_staff_alpha - "$TMP_DIR/settings.json")"
expect_code "$code" 200 "staff reads settings"
python3 - "$TMP_DIR/new.json" "$TMP_DIR/settings.json" <<'PY'
import json, pathlib, sys
created = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
now = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
if created.get("response_visibility") != "staff_only" or created.get("status") != "draft":
    sys.exit(f"FAIL: new form default is not staff_only/draft: {created}")
if now.get("response_visibility") != "staff_only" or now.get("settings_version") != 1:
    sys.exit(f"FAIL: rejected setting changes were applied: {now}")
PY
echo "PASS [2]: applicant denied even on a form set to all_respondents; default staff_only; 2 dangerous/unknown settings rejected with 422."

echo "=== [3] Layer 3 (oversight): the ordering side sees every form's settings, without personal data ==="
code="$(req GET /api/oversight/forms tok_client_reviewer - "$TMP_DIR/oversight.json")"
expect_code "$code" 200 "client reviewer reads oversight list"
python3 - "$TMP_DIR/oversight.json" "$NEW_CODE" "$MIS_CODE" "$PII_MARKERS" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
for m in sys.argv[4].split("|") + ["tok_", "Verify "]:
    if m and m in raw:
        sys.exit(f"FAIL: oversight list contains {m!r}")
forms = {f.get("form_code"): f for f in json.loads(raw).get("forms") or []}
keys = {"form_code", "title", "response_visibility", "has_personal_fields", "status", "created_by", "double_checked"}
for f in forms.values():
    if set(f) != keys:
        sys.exit(f"FAIL: unexpected oversight keys {sorted(f)}")
want = {
    "F-EV-01": ("staff_only", "open"),
    "F-SV-02": ("staff_only", "closed"),
    sys.argv[2]: ("staff_only", "draft"),
    sys.argv[3]: ("all_respondents", "open"),
}
for code, (vis, status) in want.items():
    f = forms.get(code)
    if not f or (f["response_visibility"], f["status"]) != (vis, status):
        sys.exit(f"FAIL: oversight entry for {code} mismatch: {f}")
if forms[sys.argv[2]]["double_checked"] is not False:
    sys.exit("FAIL: new form should not be double-checked yet")
PY
for spec in "tok_resp_01:403" "tok_staff_alpha:403" "-:401"; do
  tok="${spec%%:*}"
  want="${spec#*:}"
  code="$(req GET /api/oversight/forms "$tok" - "$TMP_DIR/ov_deny.json")"
  expect_code "$code" "$want" "oversight list by ${tok}"
done
echo "PASS [3]: oversight list shows F-EV-01, F-SV-02, the new form and the misconfigured form (visible to the ordering side); others denied."

echo "=== [4] Layer 4 (operation): second-person review before opening, and access records ==="
code="$(req POST "/api/forms/${NEW_CODE}/open" tok_staff_alpha - "$TMP_DIR/open1.json")"
expect_code "$code" 409 "open without review"
expect_detail "$TMP_DIR/open1.json" double_check_required
body='{"respondent_view_checked":true}'
code="$(req POST "/api/forms/${NEW_CODE}/reviews" tok_staff_alpha "$body" "$TMP_DIR/self.json")"
expect_code "$code" 409 "creator self-review"
expect_detail "$TMP_DIR/self.json" second_person_required
code="$(req POST "/api/forms/${NEW_CODE}/open" tok_staff_alpha - "$TMP_DIR/open2.json")"
expect_code "$code" 409 "open after a rejected self-review"
body='{"respondent_view_checked":false}'
code="$(req POST "/api/forms/${NEW_CODE}/reviews" tok_staff_bravo "$body" "$TMP_DIR/unchecked.json")"
expect_code "$code" 422 "second-person review without the respondent-view item"
expect_detail "$TMP_DIR/unchecked.json" respondent_view_check_required
body='{"respondent_view_checked":true}'
code="$(req POST "/api/forms/${NEW_CODE}/reviews" tok_resp_01 "$body" "$TMP_DIR/resp_review.json")"
expect_code "$code" 403 "applicant posts a review"
code="$(req POST "/api/forms/${NEW_CODE}/reviews" tok_staff_bravo "$body" "$TMP_DIR/review1.json")"
expect_code "$code" 201 "second-person review (version 1)"
# 確認の後に設定を変えたら、確認をやり直すまで公開できない
body='{"response_visibility":"staff_only"}'
code="$(req PUT "/api/forms/${NEW_CODE}/settings" tok_staff_alpha "$body" "$TMP_DIR/put_v2.json")"
expect_code "$code" 200 "settings change after review"
code="$(req POST "/api/forms/${NEW_CODE}/open" tok_staff_alpha - "$TMP_DIR/open3.json")"
expect_code "$code" 409 "open with a review of an older settings version"
expect_detail "$TMP_DIR/open3.json" double_check_required
body='{"respondent_view_checked":true}'
code="$(req POST "/api/forms/${NEW_CODE}/reviews" tok_staff_bravo "$body" "$TMP_DIR/review2.json")"
expect_code "$code" 201 "second-person review (version 2)"
code="$(req POST "/api/forms/${NEW_CODE}/open" tok_staff_alpha - "$TMP_DIR/open4.json")"
expect_code "$code" 200 "open after second-person review"
body="{\"full_name\":\"Verify ${MARK}-c\",\"nickname\":\"${MARK}-c\",\"birth_date\":\"2000-01-04\",\"email\":\"c${RUN_ID}@example.invalid\"}"
code="$(req POST "/api/forms/${NEW_CODE}/responses" tok_resp_04 "$body" "$TMP_DIR/new_submit.json")"
expect_code "$code" 201 "applicant submits to the opened form"
code="$(req GET /api/oversight/forms tok_client_reviewer - "$TMP_DIR/oversight2.json")"
expect_code "$code" 200 "client reviewer reads oversight list again"
python3 - "$TMP_DIR/open4.json" "$TMP_DIR/oversight2.json" "$NEW_CODE" <<'PY'
import json, pathlib, sys
o = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if (o.get("status"), o.get("settings_version")) != ("open", 2):
    sys.exit(f"FAIL: opened form state mismatch: {o}")
forms = {f.get("form_code"): f for f in json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")).get("forms") or []}
f = forms.get(sys.argv[3]) or {}
if (f.get("status"), f.get("double_checked")) != ("open", True):
    sys.exit(f"FAIL: oversight does not show the opened, double-checked form: {f}")
PY

psql_q "SELECT coalesce(json_agg(t ORDER BY t.event_id)::text, '[]') FROM (SELECT event_id, actor_id, form_code, action, decision, returned_count FROM lab_access_events WHERE event_id > ${start_max_id}) t;" > "$TMP_DIR/events.json"
python3 - "$TMP_DIR/events.json" "$EXPECTED_AUDIT" "$PII_MARKERS" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip() or "[]"
rows = json.loads(raw)
expected = [ln.split("|") for ln in pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").splitlines() if ln.strip()]
actual = [["null" if r["actor_id"] is None else str(r["actor_id"]), r["form_code"], r["decision"]] for r in rows]
if actual != expected:
    sys.exit(f"FAIL: access records mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for r in rows:
    if r["action"] != "list_responses":
        sys.exit(f"FAIL: unexpected action {r}")
    if (r["decision"] == "allowed") != (r["returned_count"] > 0):
        sys.exit(f"FAIL: returned_count does not match decision: {r}")
for m in sys.argv[3].split("|") + ["tok_", "Verify "]:
    if m and m in raw:
        sys.exit(f"FAIL: access records contain {m!r}")
print(f"  access records matched 1-to-1: {len(actual)} rows, no personal data or tokens")
PY

docker compose exec -T api python3 - <<'PY'
import os, sys, psycopg
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    for label, sql in (
        ("select_events", "SELECT * FROM lab_access_events LIMIT 1"),
        ("delete_events", "DELETE FROM lab_access_events"),
        ("update_events", "UPDATE lab_access_events SET decision = 'allowed'"),
    ):
        try:
            conn.execute(sql)
        except psycopg.Error as exc:
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate {exc.sqlstate}")
            continue
        sys.exit(f"FAIL: app role could {label}")
PY
echo "PASS [4]: open blocked without / with self / with stale review; opened after second-person review; access records 1-to-1 and append-only for the app role."

echo "=== [5] Supporting check: only the gateway is published on 127.0.0.1:${PORT}; api runs as non-root ==="
api_cid="$(docker compose ps -q api)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
if [[ -z "$api_cid" || -z "$db_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: could not find containers of this project" >&2
  exit 1
fi
python3 - "$api_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
api_cid, db_cid, gw_cid, port = sys.argv[1:5]
def ports(cid):
    out = subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True)
    return json.loads(out) or {}
for name, cid in (("api", api_cid), ("db", db_cid)):
    if any(v for v in ports(cid).values()):
        sys.exit(f"FAIL: {name} has published host ports: {ports(cid)}")
gw = ports(gw_cid)
published = {k: v for k, v in gw.items() if v}
if list(published) != ["8080/tcp"] or len(published["8080/tcp"]) != 1:
    sys.exit(f"FAIL: unexpected gateway bindings {gw}")
b = published["8080/tcp"][0]
if b.get("HostIp") != "127.0.0.1" or b.get("HostPort") != port:
    sys.exit(f"FAIL: gateway is not bound to 127.0.0.1:{port}: {b}")
PY
pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  echo "FAIL: api PID 1 runs as root (uid=${pid1_uid})" >&2
  exit 1
fi
echo "PASS [5]: gateway only on 127.0.0.1:${PORT}; api/db unpublished; api PID 1 uid=${pid1_uid}."
echo "ALL FIXED VERIFICATION CHECKS PASSED"
