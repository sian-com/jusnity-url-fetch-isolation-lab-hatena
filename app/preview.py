"""外部URLの下見（記事に貼られたリンクのタイトルと抜粋をサーバー側で取得する機能）。

宛先の判定は「接続する直前の IP アドレス」で行う。
  1. スキーム（http / https）とポート（80 / 443）を許可リストで確かめる
  2. ホスト名を名前解決し、得られたすべてのアドレスを ipaddress で判定する（1つでも内部向けなら拒否）
  3. 判定したアドレスに直接接続する（Host ヘッダーと SNI には元のホスト名を使う）
  4. リダイレクトは自動では追わず、移動先ごとに 1〜3 をやり直す（最大 3 回）
"""
import html
import ipaddress
import re
import socket
from urllib.parse import urljoin, urlsplit, urlunsplit

import httpx
from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel, Field

import common

router = APIRouter()

MAX_BYTES = 64 * 1024
TIMEOUT = httpx.Timeout(3.0)
ALLOWED_SCHEMES = {"http": 80, "https": 443}
MAX_REDIRECTS = 3


class PreviewBlocked(Exception):
    pass


class PreviewFailed(Exception):
    pass


class PreviewIn(BaseModel):
    url: str = Field(min_length=1, max_length=2048)


def ip_allowed(addr: str) -> bool:
    """接続してよいアドレスか。プライベート・ループバック・リンクローカル・予約済み・マルチキャスト・未指定は拒否。"""
    ip = ipaddress.ip_address(addr.split("%", 1)[0])
    if ip.version == 6 and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped  # IPv4 を埋め込んだ IPv6 は、中の IPv4 で判定する
    if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved or ip.is_multicast or ip.is_unspecified:
        return False
    return ip.is_global


def system_resolver(host: str, port: int) -> list[str]:
    infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    return sorted({ai[4][0] for ai in infos})


def check_destination(url: str, resolver=system_resolver):
    """URL を判定し、(分解した URL, ホスト名, ポート, 接続先アドレス) を返す。拒否なら PreviewBlocked。"""
    parts = urlsplit(url)
    scheme = parts.scheme.lower()
    if scheme not in ALLOWED_SCHEMES:
        raise PreviewBlocked("scheme_not_allowed")
    if parts.username is not None or parts.password is not None:
        raise PreviewBlocked("userinfo_not_allowed")
    host = parts.hostname
    if not host:
        raise PreviewBlocked("host_required")
    try:
        port = parts.port or ALLOWED_SCHEMES[scheme]
    except ValueError:
        raise PreviewBlocked("port_invalid")
    if port != ALLOWED_SCHEMES[scheme]:
        raise PreviewBlocked("port_not_allowed")
    try:
        addrs = resolver(host, port)
    except (OSError, UnicodeError) as exc:
        raise PreviewFailed(f"resolve_failed: {exc}") from exc
    if not addrs:
        raise PreviewFailed("resolve_empty")
    for addr in addrs:
        try:
            ok = ip_allowed(addr)
        except ValueError:
            ok = False
        if not ok:
            raise PreviewBlocked("destination_not_allowed")
    return parts, host, port, addrs[0]


def _summarize(resp: httpx.Response, body: bytes) -> dict:
    text = body.decode(resp.encoding or "utf-8", "replace")
    m = re.search(r"<title[^>]*>(.*?)</title>", text, re.I | re.S)
    title = html.unescape(m.group(1)).strip()[:200] if m else ""
    plain = re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", text)).strip()
    return {"status_code": resp.status_code, "title": title, "excerpt": plain[:300]}


def fetch_preview(url: str, transport: httpx.BaseTransport | None = None, resolver=system_resolver) -> dict:
    current = url
    with httpx.Client(transport=transport, follow_redirects=False, timeout=TIMEOUT, trust_env=False) as client:
        for _ in range(MAX_REDIRECTS + 1):
            parts, host, port, addr = check_destination(current, resolver)
            pinned = urlunsplit((parts.scheme.lower(), f"[{addr}]:{port}" if ":" in addr else f"{addr}:{port}", parts.path or "/", parts.query, ""))
            headers = {"Host": f"[{host}]" if ":" in host else host, "User-Agent": "lab-press-preview/1.0"}
            extensions = {"sni_hostname": host} if parts.scheme.lower() == "https" else {}
            try:
                with client.stream("GET", pinned, headers=headers, extensions=extensions) as resp:
                    if resp.is_redirect:
                        current = urljoin(current, resp.headers["location"])
                        continue
                    body = b""
                    for chunk in resp.iter_bytes():
                        body += chunk
                        if len(body) >= MAX_BYTES:
                            break
                    return {"url": url, "final_url": current, **_summarize(resp, body[:MAX_BYTES])}
            except httpx.HTTPError as exc:
                raise PreviewFailed(str(exc)) from exc
    raise PreviewFailed("too_many_redirects")


@router.post("/api/previews")
def create_preview(request: Request, body: PreviewIn):
    common.require_user(request)
    try:
        return fetch_preview(body.url)
    except PreviewBlocked:
        raise HTTPException(status_code=403, detail="destination_not_allowed")
    except PreviewFailed:
        raise HTTPException(status_code=502, detail="fetch_failed")
