"""
教材用のイベント参加申込フォーム（デモ）。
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
VARIANT = "vulnerable-main"

ALLOWED_VISIBILITY = ("staff_only", "all_respondents")
# 教材用の仮定：新しく作るフォームの初期値が「申込者全員が見られる」になっている
DEFAULT_VISIBILITY = "all_respondents"
FORM_CODE_RE = re.compile(r"^[A-Z0-9-]{3,40}$")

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


# 回答一覧。画面にはリンクが無いが、API は申込者のトークンでも呼べる（教材用の仮定の「操作」）。
@app.get("/api/forms/{form_code}/responses")
def list_responses(form_code: str, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    with get_conn() as conn:
        form = load_form(conn, form_code)
        if acct["role"] == "staff":
            allowed = True
        elif acct["role"] == "respondent" and form["response_visibility"] == "all_respondents":
            # 設定どおりに判定している：このフォームに申し込んだ人なら、全員の回答を見られる
            applied = conn.execute(
                "SELECT 1 FROM lab_responses WHERE form_id = %s AND respondent_id = %s LIMIT 1",
                (form["form_id"], acct["account_id"]),
            ).fetchone()
            allowed = applied is not None
        else:
            allowed = False
        if not allowed:
            raise HTTPException(status_code=403, detail="forbidden")
        rows = conn.execute(
            "SELECT response_id, full_name, nickname, birth_date, email, submitted_at FROM lab_responses "
            "WHERE form_id = %s ORDER BY response_id",
            (form["form_id"],),
        ).fetchall()
    # 閲覧の記録は残していない
    return {"form_code": form_code, "count": len(rows), "items": rows}


# ---- 運営担当（受託者側）の操作 ---------------------------------------------

@app.post("/api/forms", status_code=201)
def create_form(body: FormIn, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "staff")
    if not FORM_CODE_RE.match(body.form_code):
        raise HTTPException(status_code=422, detail="invalid_form_code")
    visibility = body.response_visibility or DEFAULT_VISIBILITY
    if visibility not in ALLOWED_VISIBILITY:
        raise HTTPException(status_code=422, detail="invalid_visibility")
    with get_conn() as conn:
        exists = conn.execute("SELECT 1 FROM lab_forms WHERE form_code = %s", (body.form_code,)).fetchone()
        if exists:
            raise HTTPException(status_code=409, detail="form_code_exists")
        # 受託者が自分で開設したフォームは、発注者の確認一覧に登録されない
        form = conn.execute(
            "INSERT INTO lab_forms (form_code, title, response_visibility, has_personal_fields, status, created_by, registered_to_client) "
            "VALUES (%s, %s, %s, %s, 'draft', %s, FALSE) RETURNING *",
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
    if body.response_visibility not in ALLOWED_VISIBILITY:
        raise HTTPException(status_code=422, detail="invalid_visibility")
    with get_conn() as conn:
        form = load_form(conn, form_code)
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
        # 作った本人の確認も、確認項目が未チェックでも、そのまま記録してしまう
        row = conn.execute(
            "INSERT INTO lab_form_reviews (form_id, reviewer_id, settings_version, respondent_view_checked) "
            "VALUES (%s, %s, %s, %s) RETURNING review_id",
            (form["form_id"], acct["account_id"], form["settings_version"], body.respondent_view_checked),
        ).fetchone()
    return {"review_id": row["review_id"], "form_code": form_code, "settings_version": form["settings_version"]}


@app.post("/api/forms/{form_code}/open")
def open_form(form_code: str, authorization: Optional[str] = Header(None)):
    acct = authenticate(authorization)
    require_role(acct, "staff")
    with get_conn() as conn:
        form = load_form(conn, form_code)
        # 2人目の確認があるかどうかを見ずに公開できてしまう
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
        # 登録済みのフォームだけが載る。受託者が自分で開設したフォームは発注者から見えない
        forms = conn.execute(
            "SELECT f.form_code, f.title, f.response_visibility, f.has_personal_fields, f.status, f.created_by, "
            "EXISTS (SELECT 1 FROM lab_form_reviews r WHERE r.form_id = f.form_id "
            "        AND r.settings_version = f.settings_version AND r.respondent_view_checked "
            "        AND r.reviewer_id <> f.created_by) AS double_checked "
            "FROM lab_forms f WHERE f.registered_to_client ORDER BY f.form_code"
        ).fetchall()
    return {"forms": forms}
