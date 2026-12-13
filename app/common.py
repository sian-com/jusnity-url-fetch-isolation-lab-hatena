"""DB 接続・ログイン中の利用者の取得など、各機能が共有する小さな部品。"""
import os

import psycopg
from fastapi import HTTPException, Request
from psycopg.rows import dict_row

import sessions

APP_DSN = os.environ["DATABASE_URL"]
SEARCH_DSN = os.environ["SEARCH_DATABASE_URL"]


def app_conn():
    return psycopg.connect(APP_DSN, row_factory=dict_row, autocommit=True)


def search_conn():
    return psycopg.connect(SEARCH_DSN, row_factory=dict_row, autocommit=True)


def peer_ip(request: Request) -> str:
    return request.client.host if request.client else ""


def forwarded_ip(request: Request) -> str:
    return (request.headers.get("x-real-ip") or "")[:64]


def current_user(request: Request):
    sid = sessions.session_id_from_request(request)
    if not sid:
        return None
    with app_conn() as conn:
        return conn.execute(
            """
            SELECT u.user_id, u.login_id, u.display_name, u.role, u.otp_key, s.session_id
              FROM lab_sessions s JOIN lab_users u ON u.user_id = s.user_id
             WHERE s.session_id = %s AND s.expires_at > now()
            """,
            (sid,),
        ).fetchone()


def require_user(request: Request):
    user = current_user(request)
    if not user:
        raise HTTPException(status_code=401, detail="authentication_required")
    return user


def public_user(user) -> dict:
    return {"user_id": user["user_id"], "login_id": user["login_id"], "display_name": user["display_name"], "role": user["role"]}
