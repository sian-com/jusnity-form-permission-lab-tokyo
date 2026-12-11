#!/usr/bin/env bash
# 脆弱性のある構成（main）で、4つの層の問題が起きることを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20860}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-form-permission-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
RUN_ID="$(date +%s)${RANDOM}"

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

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_forms -v ON_ERROR_STOP=1 -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 60); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="'"${SERVICE_ID}"'" and d.get("seed_ok") is True else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL}" >&2
  exit 1
fi
pre_events="$(psql_q "SELECT count(*) FROM lab_access_events;")"

echo "=== [1] Permission setting: an applicant can list every other applicant's 4 personal items ==="
for tok in tok_resp_01 tok_resp_03; do
  code="$(req GET /api/forms/F-EV-01/responses "$tok" - "$TMP_DIR/list_${tok}.json")"
  expect_code "$code" 200 "applicant ${tok} lists F-EV-01 responses"
  python3 - "$TMP_DIR/list_${tok}.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
items = d.get("items") or []
names = {x.get("full_name") for x in items}
need = {"山田 太郎", "佐藤 花子", "鈴木 一郎", "高橋 美咲", "田中 健太", "伊藤 彩"}
if not need <= names:
    sys.exit(f"FAIL: expected all 6 seeded applicants, got {sorted(n for n in names if n)}")
hanako = [x for x in items if x.get("full_name") == "佐藤 花子"][0]
if (hanako.get("nickname"), hanako.get("birth_date"), hanako.get("email")) != ("はなこ", "1992-08-15", "hanako.sato@example.invalid"):
    sys.exit(f"FAIL: another applicant's 4 items were not returned: {hanako}")
PY
done
# 申込者に限られる：未申込のアカウントと未ログインでは見られない（正の対照）
code="$(req GET /api/forms/F-EV-01/responses tok_resp_07 - "$TMP_DIR/list_07.json")"
expect_code "$code" 403 "account without an application"
code="$(req GET /api/forms/F-EV-01/responses - - "$TMP_DIR/list_anon.json")"
expect_code "$code" 401 "unauthenticated"
echo "REPRODUCED [1]: applicants (not anonymous users) read all 6 applicants' name/nickname/birth date/email."

echo "=== [2] Code: a new form defaults to all_respondents and the setting accepts it for personal data ==="
NEW_CODE="F-RP-${RUN_ID}"
body="{\"form_code\":\"${NEW_CODE}\",\"title\":\"reproduce form\",\"has_personal_fields\":true}"
code="$(req POST /api/forms tok_staff_alpha "$body" "$TMP_DIR/new.json")"
expect_code "$code" 201 "staff creates a form"
python3 - "$TMP_DIR/new.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d.get("response_visibility") != "all_respondents":
    sys.exit(f"FAIL: expected default all_respondents, got {d}")
PY
body='{"response_visibility":"all_respondents"}'
code="$(req PUT "/api/forms/${NEW_CODE}/settings" tok_staff_alpha "$body" "$TMP_DIR/put.json")"
expect_code "$code" 200 "setting all_respondents on a personal-data form"
echo "REPRODUCED [2]: default visibility is all_respondents and the API accepts it for a personal-data form."

echo "=== [3] Oversight: the ordering side cannot see the contractor-opened form's settings ==="
code="$(req GET /api/oversight/forms tok_client_reviewer - "$TMP_DIR/oversight.json")"
expect_code "$code" 200 "client reviewer reads oversight list"
python3 - "$TMP_DIR/oversight.json" "$NEW_CODE" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
codes = [f.get("form_code") for f in d.get("forms") or []]
if "F-SV-02" not in codes:
    sys.exit(f"FAIL: positive control F-SV-02 missing from oversight list: {codes}")
if "F-EV-01" in codes or sys.argv[2] in codes:
    sys.exit(f"FAIL: expected contractor-opened forms to be missing on vulnerable main: {codes}")
PY
echo "REPRODUCED [3]: oversight list shows only F-SV-02; F-EV-01 and the new form are invisible to the ordering side."

echo "=== [4] Operation: self-review and opening without a second person, no access records ==="
body='{"respondent_view_checked":false}'
code="$(req POST "/api/forms/${NEW_CODE}/reviews" tok_staff_alpha "$body" "$TMP_DIR/review.json")"
expect_code "$code" 201 "creator self-review with unchecked item"
code="$(req POST "/api/forms/${NEW_CODE}/open" tok_staff_alpha - "$TMP_DIR/open.json")"
expect_code "$code" 200 "open without a second-person review"
python3 - "$TMP_DIR/open.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d.get("status") != "open":
    sys.exit(f"FAIL: expected status open, got {d}")
PY
post_events="$(psql_q "SELECT count(*) FROM lab_access_events;")"
if [[ "$post_events" != "$pre_events" ]]; then
  echo "FAIL: expected no access records on vulnerable main (pre=${pre_events}, post=${post_events})" >&2
  exit 1
fi
echo "REPRODUCED [4]: the form opened with only a self-review (item unchecked), and response-list access left 0 records."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
