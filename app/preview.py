"""外部URLの下見（記事に貼られたリンクのタイトルと抜粋をサーバー側で取得する機能）。"""
import html
import re
from urllib.parse import urlsplit

import httpx
from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel, Field

import common

router = APIRouter()

MAX_BYTES = 64 * 1024
TIMEOUT = httpx.Timeout(3.0)


class PreviewBlocked(Exception):
    pass


class PreviewFailed(Exception):
    pass


class PreviewIn(BaseModel):
    url: str = Field(min_length=1, max_length=2048)


def preview_destination_allowed(url: str) -> bool:
    """宛先の判定：入力された URL のホスト名の文字列だけを見る。"""
    host = (urlsplit(url).hostname or "").lower()
    return host not in {"localhost", "127.0.0.1"}


def _summarize(resp: httpx.Response, body: bytes) -> dict:
    text = body.decode(resp.encoding or "utf-8", "replace")
    m = re.search(r"<title[^>]*>(.*?)</title>", text, re.I | re.S)
    title = html.unescape(m.group(1)).strip()[:200] if m else ""
    plain = re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", text)).strip()
    return {"status_code": resp.status_code, "title": title, "excerpt": plain[:300]}


def fetch_preview(url: str, transport: httpx.BaseTransport | None = None, resolver=None) -> dict:
    """URL の内容を取りに行き、タイトルと抜粋を返す。resolver は使わない（判定は文字列だけ）。"""
    if not preview_destination_allowed(url):
        raise PreviewBlocked(url)
    try:
        with httpx.Client(transport=transport, follow_redirects=True, timeout=TIMEOUT, trust_env=False) as client:
            with client.stream("GET", url, headers={"User-Agent": "lab-press-preview/1.0"}) as resp:
                body = b""
                for chunk in resp.iter_bytes():
                    body += chunk
                    if len(body) >= MAX_BYTES:
                        break
                return {"url": url, "final_url": str(resp.url), **_summarize(resp, body[:MAX_BYTES])}
    except httpx.HTTPError as exc:
        raise PreviewFailed(str(exc)) from exc


@router.post("/api/previews")
def create_preview(request: Request, body: PreviewIn):
    common.require_user(request)
    try:
        return fetch_preview(body.url)
    except PreviewBlocked:
        raise HTTPException(status_code=403, detail="destination_not_allowed")
    except PreviewFailed:
        raise HTTPException(status_code=502, detail="fetch_failed")
