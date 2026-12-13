"""従業員向けの管理 API（全体の統計・記事の公開状態の変更）。"""
import hashlib
import hmac
import secrets
import time
from typing import Literal

from fastapi import APIRouter, HTTPException, Request, Response
from pydantic import BaseModel, Field

import common
import search_index

router = APIRouter()

CONFIRM_COOKIE = "lab_staff_confirm"
CONFIRM_TTL_SECONDS = 600


class ConfirmIn(BaseModel):
    otp: str = Field(min_length=6, max_length=6, pattern=r"^[0-9]{6}$")


class StatusIn(BaseModel):
    status: Literal["published", "hidden"]


def totp(key: bytes, at: float, step: int = 30, digits: int = 6) -> str:
    counter = int(at // step)
    mac = hmac.new(key, counter.to_bytes(8, "big"), hashlib.sha1).digest()
    off = mac[-1] & 0x0F
    code = (int.from_bytes(mac[off:off + 4], "big") & 0x7FFFFFFF) % (10 ** digits)
    return f"{code:0{digits}d}"


def otp_ok(key: str | None, otp: str) -> bool:
    if not key:
        return False
    now = time.time()
    return any(hmac.compare_digest(totp(key.encode(), now + d * 30), otp) for d in (-1, 0, 1))


def _staff_user(request: Request):
    user = common.require_user(request)
    if user["role"] != "staff":
        raise HTTPException(status_code=403, detail="staff_only")
    return user


@router.post("/api/staff/confirm")
def confirm(request: Request, body: ConfirmIn, response: Response):
    """管理画面を開くときの追加の確認（ワンタイムコード）。成功すると確認済みの Cookie を発行する。"""
    user = _staff_user(request)
    if not otp_ok(user["otp_key"], body.otp):
        raise HTTPException(status_code=401, detail="invalid_otp")
    token = secrets.token_urlsafe(32)
    with common.app_conn() as conn:
        conn.execute(
            """
            INSERT INTO lab_staff_confirmations (token_hash, session_id, user_id, expires_at)
            VALUES (%s, %s, %s, now() + make_interval(secs => %s))
            """,
            (hashlib.sha256(token.encode()).hexdigest(), user["session_id"], user["user_id"], CONFIRM_TTL_SECONDS),
        )
    response.set_cookie(CONFIRM_COOKIE, token, path="/api/staff", httponly=True, samesite="strict", max_age=CONFIRM_TTL_SECONDS)
    return {"confirmed": True, "expires_in": CONFIRM_TTL_SECONDS}


@router.get("/api/staff/stats")
def stats(request: Request):
    # 従業員のセッションであれば通す（確認済みかどうかは見ていない）
    _staff_user(request)
    with common.app_conn() as conn:
        row = conn.execute(
            """
            SELECT (SELECT count(*) FROM lab_users) AS total_users,
                   (SELECT count(*) FROM lab_articles WHERE deleted_at IS NULL AND status = 'published') AS published_articles,
                   (SELECT count(*) FROM lab_articles WHERE deleted_at IS NULL AND status = 'draft') AS draft_articles,
                   (SELECT count(*) FROM lab_articles WHERE deleted_at IS NULL AND status = 'hidden') AS hidden_articles,
                   (SELECT count(*) FROM lab_articles WHERE deleted_at IS NOT NULL) AS deleted_articles,
                   (SELECT count(*) FROM lab_sessions WHERE expires_at > now()) AS active_sessions
            """
        ).fetchone()
    return row


@router.post("/api/staff/articles/{article_id}/status")
def change_status(request: Request, article_id: int, body: StatusIn):
    _staff_user(request)
    with common.app_conn() as conn, conn.transaction():
        row = conn.execute(
            "UPDATE lab_articles SET status = %s, updated_at = now() WHERE article_id = %s AND deleted_at IS NULL RETURNING article_id",
            (body.status, article_id),
        ).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="not_found")
        search_index.sync_article(conn, article_id)
    return {"article_id": article_id, "status": body.status}
