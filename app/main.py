"""
教材用のイベント参加申込フォーム（デモ・修正済み）。
実在のフォームサービス・製品の仕組みを再現したものではありません。データはすべて架空です。
"""
import os
import re
from datetime import date
from typing import Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-form-permission-lab"
VARIANT = "hardened-solution"

ALLOWED_VISIBILITY = ("staff_only", "all_respondents")
# 修正（認可コード層）：初期値は閉じる（deny by default）
DEFAULT_VISIBILITY = "staff_only"
FORM_CODE_RE = re.compile(r"^[A-Z0-9-]{3,40}$")
# 回答一覧を返してよい役割。フォームの設定値には頼らない
RESPONSE_LIST_ROLES = ("staff",)

app = FastAPI(title="Demo Event Application Form", docs_url=None, redoc_url=None, openapi_url=None)


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def authenticate(authorization: Optional[str]) -> dict:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    token = authorization.removeprefix("Bearer ").strip()
    with get_conn() as conn:
        acct = conn.execute(
            "SELECT account_id, role, display_name FROM lab_accounts WHERE login_token = %s",
            (token,),
        ).fetchone()
    if not acct:
        raise HTTPException(status_code=401, detail="authentication_required")
    return acct


def require_role(acct: dict, *roles: str) -> None:
    if acct["role"] not in roles:
        raise HTTPException(status_code=403, detail="forbidden")


def load_form(conn, form_code: str) -> dict:
    form = conn.execute("SELECT * FROM lab_forms WHERE form_code = %s", (form_code,)).fetchone()
    if not form:
        raise HTTPException(status_code=404, detail="form_not_found")
    return form


def check_visibility(visibility: str, has_personal_fields: bool) -> None:
    if visibility not in ALLOWED_VISIBILITY:
        raise HTTPException(status_code=422, detail="invalid_visibility")
    # 修正（認可コード層）：個人情報を集めるフォームは申込者全員に公開する設定にできない
    if has_personal_fields and visibility != "staff_only":
        raise HTTPException(status_code=422, detail="visibility_not_allowed_for_personal_fields")


def record_access(actor_id: Optional[int], form_code: str, decision: str, returned_count: int = 0) -> None:
    # 修正（運用層）：回答一覧の閲覧を、許可・拒否とも記録する。個人情報の本文やトークンは入れない
    with get_conn() as conn:
        conn.execute(
            "INSERT INTO lab_access_events (actor_id, form_code, action, decision, returned_count) "
            "VALUES (%s, %s, 'list_responses', %s, %s)",
            (actor_id, form_code[:64], decision, returned_count),
        )


def settings_view(form: dict) -> dict:
    return {
        "form_code": form["form_code"],
        "title": form["title"],
        "response_visibility": form["response_visibility"],
        "has_personal_fields": form["has_personal_fields"],
        "status": form["status"],
        "settings_version": form["settings_version"],
    }


class ResponseIn(BaseModel):
    full_name: str = Field(min_length=1, max_length=40)
    nickname: str = Field(min_length=1, max_length=40)
    birth_date: date
    email: str = Field(min_length=3, max_length=120, pattern=r"^[^@\s]+@[^@\s]+$")


class FormIn(BaseModel):
    form_code: str = Field(min_length=3, max_length=40)
    title: str = Field(min_length=1, max_length=80)
    has_personal_fields: bool = True
    response_visibility: Optional[str] = None


class SettingsIn(BaseModel):
    response_visibility: str


class ReviewIn(BaseModel):
    respondent_view_checked: bool


@app.get("/ready")
def ready():
    with get_conn() as conn:
        n = conn.execute("SELECT count(*) AS n FROM lab_forms WHERE form_code = 'F-EV-01'").fetchone()["n"]
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT, "seed_ok": n == 1}


@app.get("/", response_class=HTMLResponse)
def index():
    return (
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'>"
        "<title>デモイベント参加申込フォーム（教材）</title></head><body>"
        "<h1>デモイベント参加申込フォーム（教材）</h1>"
        "<p>架空データだけを使う学習用のデモです。操作は README の手順を参照してください。</p>"
        "</body></html>"
    )


# ---- 申込者の操作 ----------------------------------------------------------

@app.post("/api/forms/{form_code}/responses", status_code=201)
def submit_response(form_code: str, body: ResponseIn, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "respondent")
    with get_conn() as conn:
        form = load_form(conn, form_code)
        if form["status"] != "open":
            raise HTTPException(status_code=409, detail="form_not_open")
        row = conn.execute(
            "INSERT INTO lab_responses (form_id, respondent_id, full_name, nickname, birth_date, email) "
            "VALUES (%s, %s, %s, %s, %s, %s) RETURNING response_id",
            (form["form_id"], acct["account_id"], body.full_name, body.nickname, body.birth_date, body.email),
        ).fetchone()
    return {"response_id": row["response_id"], "form_code": form_code}


@app.get("/api/forms/{form_code}/my-response")
def my_response(form_code: str, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "respondent")
    with get_conn() as conn:
        form = load_form(conn, form_code)
        row = conn.execute(
            "SELECT response_id, full_name, nickname, birth_date, email, submitted_at FROM lab_responses "
            "WHERE form_id = %s AND respondent_id = %s ORDER BY response_id DESC LIMIT 1",
            (form["form_id"], acct["account_id"]),
        ).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="no_response")
    return {"form_code": form_code, "response": row}


@app.get("/api/forms/{form_code}/responses")
def list_responses(form_code: str, authorization: Optional[str] = Header(None)):
    try:
        acct = authenticate(authorization)
    except HTTPException:
        record_access(None, form_code, "denied_unauthenticated")
        raise
    # 修正（認可コード層）：フォームの設定値ではなく、閲覧者の役割で判定する。
    # 役割の確認をフォームの存在確認より先に行い、申込者にはフォームの有無も区別させない。
    if acct["role"] not in RESPONSE_LIST_ROLES:
        record_access(acct["account_id"], form_code, "denied_forbidden")
        raise HTTPException(status_code=403, detail="forbidden")
    with get_conn() as conn:
        form = conn.execute("SELECT * FROM lab_forms WHERE form_code = %s", (form_code,)).fetchone()
        if not form:
            rows = None
        else:
            rows = conn.execute(
                "SELECT response_id, full_name, nickname, birth_date, email, submitted_at FROM lab_responses "
                "WHERE form_id = %s ORDER BY response_id",
                (form["form_id"],),
            ).fetchall()
    if rows is None:
        record_access(acct["account_id"], form_code, "denied_not_found")
        raise HTTPException(status_code=404, detail="form_not_found")
    record_access(acct["account_id"], form_code, "allowed", len(rows))
    return {"form_code": form_code, "count": len(rows), "items": rows}


# ---- 運営担当（受託者側）の操作 ---------------------------------------------

@app.post("/api/forms", status_code=201)
def create_form(body: FormIn, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "staff")
    if not FORM_CODE_RE.match(body.form_code):
        raise HTTPException(status_code=422, detail="invalid_form_code")
    visibility = body.response_visibility or DEFAULT_VISIBILITY
    check_visibility(visibility, body.has_personal_fields)
    with get_conn() as conn:
        exists = conn.execute("SELECT 1 FROM lab_forms WHERE form_code = %s", (body.form_code,)).fetchone()
        if exists:
            raise HTTPException(status_code=409, detail="form_code_exists")
        # 修正（発注者の確認層）：受託者が作ったフォームも、作った時点で発注者の確認一覧に載せる
        form = conn.execute(
            "INSERT INTO lab_forms (form_code, title, response_visibility, has_personal_fields, status, created_by, registered_to_client) "
            "VALUES (%s, %s, %s, %s, 'draft', %s, TRUE) RETURNING *",
            (body.form_code, body.title, visibility, body.has_personal_fields, acct["account_id"]),
        ).fetchone()
    return settings_view(form)


@app.get("/api/forms/{form_code}/settings")
def get_settings(form_code: str, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "staff")
    with get_conn() as conn:
        form = load_form(conn, form_code)
    return settings_view(form)


@app.put("/api/forms/{form_code}/settings")
def put_settings(form_code: str, body: SettingsIn, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "staff")
    with get_conn() as conn:
        form = load_form(conn, form_code)
        check_visibility(body.response_visibility, form["has_personal_fields"])
        # 設定を変えると版が上がり、それまでの確認は公開の条件として数えなくなる
        form = conn.execute(
            "UPDATE lab_forms SET response_visibility = %s, settings_version = settings_version + 1 "
            "WHERE form_id = %s RETURNING *",
            (body.response_visibility, form["form_id"]),
        ).fetchone()
    return settings_view(form)


@app.post("/api/forms/{form_code}/reviews", status_code=201)
def add_review(form_code: str, body: ReviewIn, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "staff")
    with get_conn() as conn:
        form = load_form(conn, form_code)
        # 修正（運用層）：作った本人の確認はダブルチェックにならない
        if acct["account_id"] == form["created_by"]:
            raise HTTPException(status_code=409, detail="second_person_required")
        if not body.respondent_view_checked:
            raise HTTPException(status_code=422, detail="respondent_view_check_required")
        row = conn.execute(
            "INSERT INTO lab_form_reviews (form_id, reviewer_id, settings_version, respondent_view_checked) "
            "VALUES (%s, %s, %s, TRUE) RETURNING review_id",
            (form["form_id"], acct["account_id"], form["settings_version"]),
        ).fetchone()
    return {"review_id": row["review_id"], "form_code": form_code, "settings_version": form["settings_version"]}


@app.post("/api/forms/{form_code}/open")
def open_form(form_code: str, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "staff")
    with get_conn() as conn:
        form = load_form(conn, form_code)
        # 修正（運用層）：現在の設定の版に対し、作成者以外の確認が無ければ公開しない
        reviewed = conn.execute(
            "SELECT 1 FROM lab_form_reviews WHERE form_id = %s AND settings_version = %s "
            "AND respondent_view_checked AND reviewer_id <> %s LIMIT 1",
            (form["form_id"], form["settings_version"], form["created_by"]),
        ).fetchone()
        if not reviewed:
            raise HTTPException(status_code=409, detail="double_check_required")
        if form["has_personal_fields"] and form["response_visibility"] != "staff_only":
            raise HTTPException(status_code=409, detail="visibility_not_allowed_for_personal_fields")
        form = conn.execute(
            "UPDATE lab_forms SET status = 'open' WHERE form_id = %s RETURNING *", (form["form_id"],)
        ).fetchone()
    return settings_view(form)


# ---- 発注者側の確認 ---------------------------------------------------------

@app.get("/api/oversight/forms")
def oversight_forms(authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "client_reviewer")
    with get_conn() as conn:
        # 修正（発注者の確認層）：登録の有無で絞らず、受託者が開設した全フォームの設定を載せる。
        # 申込内容（個人情報）は載せない
        forms = conn.execute(
            "SELECT f.form_code, f.title, f.response_visibility, f.has_personal_fields, f.status, f.created_by, "
            "EXISTS (SELECT 1 FROM lab_form_reviews r WHERE r.form_id = f.form_id "
            "        AND r.settings_version = f.settings_version AND r.respondent_view_checked "
            "        AND r.reviewer_id <> f.created_by) AS double_checked "
            "FROM lab_forms f ORDER BY f.form_code"
        ).fetchall()
    return {"forms": forms}
