"""ログイン状態（セッション）の受け渡し。"""
from fastapi import Request, Response

COOKIE_NAME = "lab_session"


def session_id_from_request(request: Request) -> str | None:
    sid = request.cookies.get(COOKIE_NAME)
    if sid:
        return sid
    # 旧版の同期クライアント向け：Cookie を扱えないので、URL のクエリ ?sid= でも受け付ける
    return request.query_params.get("sid")


def set_session_cookie(response: Response, sid: str) -> None:
    # 旧版の画面のスクリプトが値を読むため HttpOnly を付けていない
    response.set_cookie(COOKIE_NAME, sid, path="/", samesite="lax", max_age=3600)


def clear_session_cookie(response: Response) -> None:
    response.delete_cookie(COOKIE_NAME, path="/")


def login_payload(user: dict, sid: str) -> dict:
    # 旧版の同期クライアントは本文の session_id を受け取り、以後のリクエストの URL に付ける
    return {"user": user, "session_id": sid, "sync_url_example": f"/api/my/articles?sid={sid}"}
