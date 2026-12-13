"""従業員向けの管理 API（全体の統計・記事の公開状態の変更）。

従業員のセッションだけでは通さない。追加の確認（ワンタイムコード）に成功したときに発行する
別の HttpOnly Cookie（そのセッションに結び付けて DB にハッシュで保存）を必須にする。
許可・拒否の判定を、接続元・操作・対象・判定つきで lab_staff_audit_logs に記録する
（記録に失敗したら処理全体を 500 で失敗させる）。対象の記事が無いときの 404 と、URL に
セッション識別子があるときの 400 も拒否として記録する。本文やパスの形式が不正な要求（422）と、
存在しないパス・メソッドは、この判定に入る前に止まるため記録の対象外。
"""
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


def _audit(conn, request: Request, user, action: str, target: str, decision: str) -> None:
    conn.execute(
        """
        INSERT INTO lab_staff_audit_logs (actor_user_id, peer_ip, forwarded_for, action, target_ref, decision)
        VALUES (%s, %s, %s, %s, %s, %s)
        """,
        (user["user_id"] if user else None, common.peer_ip(request), common.forwarded_ip(request), action, target, decision),
    )


def _deny(request: Request, user, action: str, target: str, decision: str, status: int, detail: str):
    with common.app_conn() as conn:
        _audit(conn, request, user, action, target, decision)
    raise HTTPException(status_code=status, detail=detail)


def _staff_user(request: Request, action: str, target: str):
    try:
        user = common.current_user(request)
    except HTTPException as exc:
        # URL にセッション識別子がある（sessions.py が 400 で拒否）。だれの要求かは確かめずに記録する
        _deny(request, None, action, target, "denied_session_in_url", exc.status_code, exc.detail)
    if not user:
        _deny(request, None, action, target, "denied_unauthenticated", 401, "authentication_required")
    if user["role"] != "staff":
        _deny(request, user, action, target, "denied_not_staff", 403, "staff_only")
    return user


def _require_confirmed_staff(conn, request: Request, action: str, target: str):
    user = _staff_user(request, action, target)
    token = request.cookies.get(CONFIRM_COOKIE, "")
    valid = token and conn.execute(
        """
        SELECT 1 FROM lab_staff_confirmations
         WHERE token_hash = %s AND session_id = %s AND user_id = %s AND expires_at > now()
        """,
        (hashlib.sha256(token.encode()).hexdigest(), user["session_id"], user["user_id"]),
    ).fetchone()
    if not valid:
        _deny(request, user, action, target, "denied_confirmation_required", 403, "staff_confirmation_required")
    return user


@router.post("/api/staff/confirm")
def confirm(request: Request, body: ConfirmIn, response: Response):
    """管理画面を開くときの追加の確認（ワンタイムコード）。成功すると確認済みの Cookie を発行する。"""
    user = _staff_user(request, "staff.confirm", "-")
    if not otp_ok(user["otp_key"], body.otp):
        _deny(request, user, "staff.confirm", "-", "denied_invalid_otp", 401, "invalid_otp")
    token = secrets.token_urlsafe(32)
    with common.app_conn() as conn, conn.transaction():
        conn.execute(
            """
            INSERT INTO lab_staff_confirmations (token_hash, session_id, user_id, expires_at)
            VALUES (%s, %s, %s, now() + make_interval(secs => %s))
            """,
            (hashlib.sha256(token.encode()).hexdigest(), user["session_id"], user["user_id"], CONFIRM_TTL_SECONDS),
        )
        _audit(conn, request, user, "staff.confirm", "-", "allowed")
    response.set_cookie(CONFIRM_COOKIE, token, path="/api/staff", httponly=True, samesite="strict", max_age=CONFIRM_TTL_SECONDS)
    return {"confirmed": True, "expires_in": CONFIRM_TTL_SECONDS}


@router.get("/api/staff/stats")
def stats(request: Request):
    with common.app_conn() as conn, conn.transaction():
        user = _require_confirmed_staff(conn, request, "staff.stats", "all")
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
        _audit(conn, request, user, "staff.stats", "all", "allowed")
    return row


@router.post("/api/staff/articles/{article_id}/status")
def change_status(request: Request, article_id: int, body: StatusIn):
    target = f"article:{article_id}:{body.status}"
    with common.app_conn() as conn, conn.transaction():
        user = _require_confirmed_staff(conn, request, "staff.article_status", target)
        row = conn.execute(
            "UPDATE lab_articles SET status = %s, updated_at = now() WHERE article_id = %s AND deleted_at IS NULL RETURNING article_id",
            (body.status, article_id),
        ).fetchone()
        if not row:
            # 確認済みの従業員でも対象が無い（存在しない・削除済み）。別の接続で記録するので、取り消されずに残る
            _deny(request, user, "staff.article_status", target, "denied_not_found", 404, "not_found")
        search_index.sync_article(conn, article_id)
        _audit(conn, request, user, "staff.article_status", target, "allowed")
    return {"article_id": article_id, "status": body.status}
