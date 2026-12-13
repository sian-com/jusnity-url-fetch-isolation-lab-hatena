"""ログイン状態（セッション）の受け渡し。

セッションは HttpOnly の Cookie だけで受け付ける。URL のクエリにセッション識別子らしき
パラメータがあれば、Cookie の有無にかかわらず 400 で拒否する（URL は稼働状況の表示・
ログ・リファラーに残りやすいため）。
"""
from fastapi import HTTPException, Request, Response

COOKIE_NAME = "lab_session"
URL_SESSION_KEYS = {"sid", "session", "session_id", "sessionid", COOKIE_NAME}


def session_id_from_request(request: Request) -> str | None:
    if any(k.lower() in URL_SESSION_KEYS for k in request.query_params.keys()):
        raise HTTPException(status_code=400, detail="session_in_url_not_allowed")
    return request.cookies.get(COOKIE_NAME)


def set_session_cookie(response: Response, sid: str) -> None:
    response.set_cookie(COOKIE_NAME, sid, path="/", httponly=True, samesite="lax", max_age=3600)


def clear_session_cookie(response: Response) -> None:
    response.delete_cookie(COOKIE_NAME, path="/", httponly=True, samesite="lax")


def login_payload(user: dict, sid: str) -> dict:
    # セッション識別子は本文に入れない（スクリプトや URL へ渡らないようにする）
    return {"user": user}
