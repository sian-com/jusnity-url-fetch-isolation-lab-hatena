"""架空の記事配信サービス（教材用）。

機能ごとにモジュールを分けている。
  preview.py       … 外部URLの下見（リンクのタイトルと抜粋を取得する機能）
  status_page.py   … 内部の稼働状況ページ（処理中・直近のリクエストの一覧）
  sessions.py      … ログイン状態（セッション）の受け渡し
  search_index.py  … 記事の検索用索引と検索
  staff.py         … 従業員向けの管理 API
"""
import html
import os
import secrets
from typing import Literal

from fastapi import Body, FastAPI, HTTPException, Request, Response
from fastapi.responses import HTMLResponse
from pydantic import BaseModel, Field

import common
import preview
import search_index
import sessions
import staff
import status_page

SERVICE_ID = "jusnity-url-fetch-isolation-lab"
VARIANT = os.environ.get("LAB_VARIANT", "unknown")

app = FastAPI(title="Lab Press (training)", docs_url=None, redoc_url=None, openapi_url=None)
app.include_router(preview.router)
app.include_router(status_page.router)
app.include_router(staff.router)


@app.middleware("http")
async def track_requests(request: Request, call_next):
    rid = status_page.record_start(request)
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        status_page.record_end(rid, status)


class LoginIn(BaseModel):
    login_id: str = Field(min_length=1, max_length=64)
    password: str = Field(min_length=1, max_length=128)


class ArticleIn(BaseModel):
    title: str = Field(min_length=1, max_length=120)
    body: str = Field(min_length=1, max_length=4000)
    status: Literal["draft", "published"] = "draft"


class ArticlePatch(BaseModel):
    title: str | None = Field(default=None, min_length=1, max_length=120)
    body: str | None = Field(default=None, min_length=1, max_length=4000)
    status: Literal["draft", "published"] | None = None


@app.get("/ready")
def ready():
    with common.app_conn() as conn:
        n = conn.execute("SELECT count(*) AS n FROM lab_articles").fetchone()["n"]
    return {"service": SERVICE_ID, "variant": VARIANT, "articles": n}


@app.get("/", response_class=HTMLResponse)
def index_page():
    with common.app_conn() as conn:
        rows = conn.execute(
            """
            SELECT a.article_id, a.title, u.display_name
              FROM lab_articles a JOIN lab_users u ON u.user_id = a.author_id
             WHERE a.status = 'published' AND a.deleted_at IS NULL
             ORDER BY a.article_id
            """
        ).fetchall()
    items = "".join(
        f"<li>{html.escape(r['title'])}（{html.escape(r['display_name'])}）</li>" for r in rows
    )
    return f"<!doctype html><html lang='ja'><meta charset='utf-8'><title>Lab Press</title><h1>Lab Press（教材用の架空サービス）</h1><ul>{items}</ul></html>"


@app.post("/api/login")
def login(body: LoginIn, response: Response):
    with common.app_conn() as conn:
        user = conn.execute(
            """
            SELECT user_id, login_id, display_name, role FROM lab_users
             WHERE login_id = %s AND password_hash = crypt(%s, password_hash)
            """,
            (body.login_id, body.password),
        ).fetchone()
        if not user:
            raise HTTPException(status_code=401, detail="invalid_credentials")
        sid = secrets.token_urlsafe(32)
        conn.execute(
            "INSERT INTO lab_sessions (session_id, user_id, expires_at) VALUES (%s, %s, now() + interval '1 hour')",
            (sid, user["user_id"]),
        )
    sessions.set_session_cookie(response, sid)
    return sessions.login_payload(common.public_user(user), sid)


@app.post("/api/logout")
def logout(request: Request, response: Response):
    user = common.require_user(request)
    with common.app_conn() as conn:
        conn.execute("DELETE FROM lab_sessions WHERE session_id = %s", (user["session_id"],))
    sessions.clear_session_cookie(response)
    return {"logged_out": True}


@app.get("/api/me")
def me(request: Request):
    return {"user": common.public_user(common.require_user(request))}


@app.get("/api/articles")
def list_articles():
    with common.app_conn() as conn:
        rows = conn.execute(
            """
            SELECT article_id, title, updated_at::text AS updated_at FROM lab_articles
             WHERE status = 'published' AND deleted_at IS NULL ORDER BY article_id
            """
        ).fetchall()
    return {"items": rows}


@app.get("/api/articles/{article_id}")
def get_article(article_id: int):
    with common.app_conn() as conn:
        row = conn.execute(
            """
            SELECT article_id, title, body, updated_at::text AS updated_at FROM lab_articles
             WHERE article_id = %s AND status = 'published' AND deleted_at IS NULL
            """,
            (article_id,),
        ).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="not_found")
    return row


@app.get("/api/my/articles")
def my_articles(request: Request):
    user = common.require_user(request)
    with common.app_conn() as conn:
        rows = conn.execute(
            """
            SELECT article_id, title, status, updated_at::text AS updated_at FROM lab_articles
             WHERE author_id = %s AND deleted_at IS NULL ORDER BY article_id
            """,
            (user["user_id"],),
        ).fetchall()
    return {"items": rows}


def _require_author(request: Request):
    user = common.require_user(request)
    if user["role"] not in ("author", "staff"):
        raise HTTPException(status_code=403, detail="author_only")
    return user


def _owned_article(conn, article_id: int, user_id: int):
    row = conn.execute(
        "SELECT article_id FROM lab_articles WHERE article_id = %s AND author_id = %s AND deleted_at IS NULL FOR UPDATE",
        (article_id, user_id),
    ).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="not_found")


@app.post("/api/articles", status_code=201)
def create_article(request: Request, body: ArticleIn):
    user = _require_author(request)
    with common.app_conn() as conn, conn.transaction():
        row = conn.execute(
            "INSERT INTO lab_articles (author_id, title, body, status) VALUES (%s, %s, %s, %s) RETURNING article_id",
            (user["user_id"], body.title, body.body, body.status),
        ).fetchone()
        search_index.sync_article(conn, row["article_id"])
    return {"article_id": row["article_id"], "status": body.status}


@app.patch("/api/articles/{article_id}")
def update_article(request: Request, article_id: int, body: ArticlePatch = Body(...)):
    user = _require_author(request)
    with common.app_conn() as conn, conn.transaction():
        _owned_article(conn, article_id, user["user_id"])
        conn.execute(
            """
            UPDATE lab_articles
               SET title = coalesce(%s, title), body = coalesce(%s, body), status = coalesce(%s, status), updated_at = now()
             WHERE article_id = %s
            """,
            (body.title, body.body, body.status, article_id),
        )
        search_index.sync_article(conn, article_id)
        row = conn.execute("SELECT status FROM lab_articles WHERE article_id = %s", (article_id,)).fetchone()
    return {"article_id": article_id, "status": row["status"]}


@app.delete("/api/articles/{article_id}")
def delete_article(request: Request, article_id: int):
    user = _require_author(request)
    with common.app_conn() as conn, conn.transaction():
        _owned_article(conn, article_id, user["user_id"])
        conn.execute("UPDATE lab_articles SET deleted_at = now(), updated_at = now() WHERE article_id = %s", (article_id,))
        search_index.sync_article(conn, article_id)
    return {"article_id": article_id, "deleted": True}


@app.get("/api/search")
def search(q: str = ""):
    q = q.strip()
    if not (1 <= len(q) <= 100):
        raise HTTPException(status_code=400, detail="query_length_1_to_100")
    return {"items": search_index.search(q)}
