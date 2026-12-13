"""内部の稼働状況ページ（処理中・直近のリクエストの一覧）。

内部の接続元であっても管理トークン（ヘッダー X-Status-Token）なしでは開けない。
記録・表示する URL はパスだけにし、クエリ文字列は残さない。
"""
import hmac
import ipaddress
import itertools
import os
import threading
import time
from collections import deque

from fastapi import APIRouter, HTTPException, Request

import common

router = APIRouter()

STATUS_TOKEN = os.environ.get("LAB_STATUS_TOKEN", "")

_lock = threading.Lock()
_ids = itertools.count(1)
_in_flight: dict[int, dict] = {}
_recent: deque = deque(maxlen=100)


def _now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")


def record_start(request: Request) -> int:
    rid = next(_ids)
    entry = {
        "id": rid,
        "started_at": _now(),
        "client_ip": common.peer_ip(request),
        "method": request.method,
        "path": request.url.path,  # クエリ文字列は記録しない
    }
    with _lock:
        _in_flight[rid] = entry
    return rid


def record_end(rid: int, status: int) -> None:
    with _lock:
        entry = _in_flight.pop(rid, None)
        if entry:
            _recent.append({**entry, "status": status})


def _from_internal_network(request: Request) -> bool:
    try:
        ip = ipaddress.ip_address(common.peer_ip(request))
    except ValueError:
        return False
    return ip.is_private or ip.is_loopback


def _token_ok(request: Request) -> bool:
    if len(STATUS_TOKEN) < 16:
        return False  # トークンが設定されていなければ、だれにも開かない
    given = request.headers.get("x-status-token", "")
    return hmac.compare_digest(given.encode(), STATUS_TOKEN.encode())


@router.get("/internal/status")
def internal_status(request: Request):
    if not _from_internal_network(request):
        raise HTTPException(status_code=404, detail="not_found")
    if not _token_ok(request):
        raise HTTPException(status_code=401, detail="status_token_required")
    with _lock:
        in_flight = list(_in_flight.values())
        recent = list(_recent)[-30:]
    return {"server": "lab-press-api", "generated_at": _now(), "in_flight": in_flight, "recent": recent}
