"""usage-logger.ps1 與 token-refresh.ps1：對本機的假 API 實際執行。只在 Windows 上跑。"""
import json
import os
import shutil
import subprocess
import threading
import time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

pytestmark = pytest.mark.skipif(os.name != "nt", reason="needs Windows PowerShell")
SCRIPTS = os.path.join(os.path.dirname(__file__), os.pardir, "scripts")
USAGE = {"seven_day": {"utilization": 41.0, "resets_at": "2030-01-05T00:00:00+00:00"}}


@pytest.fixture
def api():
    """記下每個請求；refresh token 和真的一樣只能用一次，重複使用回 400。"""
    calls, spent = [], set()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, code, body):
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            calls.append((self.path, self.headers["authorization"]))
            self.reply(200, USAGE if self.path.endswith("usage") else {
                "account": {"uuid": "acct-1", "email": "me@example.com", "display_name": "小明"}})

        def do_POST(self):
            token = json.loads(self.rfile.read(int(self.headers["content-length"])))["refresh_token"]
            ok = token not in spent
            spent.add(token)
            calls.append((self.path, 200 if ok else 400))
            time.sleep(1)      # 讓兩個同時續期的程式有機會撞在一起
            self.reply(200 if ok else 400, {
                "access_token": "new", "refresh_token": token + "+", "expires_in": 28800} if ok else {})

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    server.calls = calls
    yield server
    server.shutdown()


@pytest.fixture
def home(tmp_path):
    (tmp_path / "bin").mkdir()
    for name in ("usage-logger.ps1", "token-refresh.ps1"):
        shutil.copy(os.path.join(SCRIPTS, name), tmp_path / "bin")
    (tmp_path / ".claude").mkdir()
    login(tmp_path, expires_in=3600)
    return tmp_path


def login(home, expires_in, account="acct-1"):
    cred(home).write_text(json.dumps({"claudeAiOauth": {
        "accessToken": "old", "refreshToken": "r1", "accountUuid": account,
        "expiresAt": int((time.time() + expires_in) * 1000)}}), encoding="utf-8")


def cred(home):
    return home / ".claude" / ".credentials.json"


def start(home, api):
    return subprocess.Popen(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
         "-File", str(home / "bin" / "usage-logger.ps1"),
         "-ApiBase", f"http://127.0.0.1:{api.server_port}"],
        env={**os.environ, "USERPROFILE": str(home)}, cwd=str(home))


def rows(home):
    text = (home / ".claude-usage" / "usage-log.jsonl").read_text(encoding="utf-8")
    return [json.loads(line) for line in text.splitlines()]


def test_identity_is_asked_once_a_day_and_when_the_account_changes(home, api):
    assert start(home, api).wait(90) == 0
    assert start(home, api).wait(90) == 0
    assert [path for path, _ in api.calls] == [
        "/api/oauth/usage", "/api/oauth/profile", "/api/oauth/usage"]
    first, second = rows(home)
    assert first["display_name"] == "小明" and first["raw"] == USAGE
    assert {**second, "ts": None} == {**first, "ts": None}

    log = home / ".claude-usage" / "usage-log.jsonl"
    yesterday = (datetime.now(timezone.utc) - timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
    log.write_text(json.dumps({**second, "ts": yesterday}) + "\n", encoding="utf-8")
    assert start(home, api).wait(90) == 0
    login(home, expires_in=3600, account="acct-2")
    assert start(home, api).wait(90) == 0
    assert [path for path, _ in api.calls[3:]] == ["/api/oauth/usage", "/api/oauth/profile"] * 2


def test_two_programs_never_spend_the_same_refresh_token(home, api):
    login(home, expires_in=-60)
    both = [start(home, api) for _ in range(2)]
    assert [p.wait(90) for p in both] == [0, 0]
    assert [c for c in api.calls if c[0] == "/v1/oauth/token"] == [("/v1/oauth/token", 200)]
    saved = json.loads(cred(home).read_text(encoding="utf-8"))["claudeAiOauth"]
    assert (saved["accessToken"], saved["refreshToken"], saved["accountUuid"]) == ("new", "r1+", "acct-1")
    assert {auth for path, auth in api.calls if path.startswith("/api/")} == {"Bearer new"}
    assert not [p.name for p in list(home.iterdir()) + list((home / ".claude").iterdir())
                if "lock" in p.name or "tmp" in p.name]


def test_waits_for_claude_code_and_uses_the_token_it_renewed(home, api):
    login(home, expires_in=-60)
    lock = home / ".claude" / ".oauth_refresh.lock"
    lock.mkdir()
    logger = start(home, api)
    time.sleep(6)
    assert api.calls == []
    login(home, expires_in=3600)
    lock.rmdir()
    assert logger.wait(90) == 0
    assert "/v1/oauth/token" not in [path for path, _ in api.calls]
    assert len(rows(home)) == 1
