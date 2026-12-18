"""Serve the app and persist imported game records under data/imported."""

import hashlib
import json
import os
import errno
import re
import secrets
import subprocess
import tempfile
import threading
import time
from datetime import datetime, timezone
from hmac import compare_digest
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
DATA = Path(os.environ.get("JJ_IMPORTED_DATA_DIR", str(ROOT / "data" / "imported")))
RUNTIME = Path(os.environ.get("JJ_RUNTIME_DIR", str(ROOT / ".runtime")))
PAIRING_GRANT = RUNTIME / "jj-bridge-pairing.json"
LAUNCH_NONCE_FILE = RUNTIME / "jj-launch-nonce"
JJ_NEW_GAME_REQUEST = RUNTIME / "jj-new-game-request.json"
JJ_NEW_GAME_STATUS = RUNTIME / "jj-new-game-status.json"
JJ_NEW_GAME_LOCK = threading.Lock()
MAX_BODY = 600 * 1024 * 1024
PAIRING_TOKEN_PATTERN = re.compile(r"[0-9a-f]{64}")
LAUNCH_NONCE_PATTERN = re.compile(r"[0-9a-f]{32}")
REQUEST_ID_PATTERN = re.compile(r"[0-9a-f]{32}")


def read_launch_nonce(path=None):
    try:
        path = LAUNCH_NONCE_FILE if path is None else path
        if path == LAUNCH_NONCE_FILE and RUNTIME.is_symlink():
            return None
        if path.is_symlink() or not path.is_file():
            return None
        value = path.read_text(encoding="utf-8").strip()
        return value if LAUNCH_NONCE_PATTERN.fullmatch(value) else None
    except OSError:
        return None


def launch_nonce_is_valid(query, path=None):
    path = LAUNCH_NONCE_FILE if path is None else path
    if not path.exists() and not path.is_symlink():
        return True
    expected = read_launch_nonce(path)
    supplied = parse_qs(query, keep_blank_values=True).get("nonce", [])
    return (
        expected is not None
        and len(supplied) == 1
        and compare_digest(supplied[0], expected)
    )


def read_pairing_grant(path=PAIRING_GRANT):
    try:
        if path == PAIRING_GRANT and RUNTIME.is_symlink():
            return None
        if path.is_symlink() or not path.is_file():
            return None
        payload = json.loads(path.read_text(encoding="utf-8"))
        port = payload.get("port")
        token = payload.get("pairingToken")
        expires_at = datetime.fromisoformat(
            str(payload.get("expiresAt", "")).replace("Z", "+00:00")
        )
        pid = payload.get("pid")
        if payload.get("version") != 1:
            return None
        if not isinstance(port, int) or isinstance(port, bool) or not 1024 <= port <= 65535:
            return None
        if not isinstance(token, str) or not PAIRING_TOKEN_PATTERN.fullmatch(token):
            return None
        if expires_at.tzinfo is None or expires_at <= datetime.now(timezone.utc):
            return None
        if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1:
            return None
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return None
        except PermissionError:
            pass
        return {
            "available": True,
            "port": port,
            "pairingToken": token,
            "expiresAt": payload["expiresAt"],
        }
    except (OSError, ValueError, TypeError, json.JSONDecodeError):
        return None


def read_runtime_json(path):
    try:
        if RUNTIME.is_symlink() or path.is_symlink() or not path.is_file():
            return None
        if path.stat().st_size > 8192:
            return None
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else None
    except (OSError, ValueError, TypeError, json.JSONDecodeError):
        return None


def read_current_visual_evidence(filename):
    """Only fresh evidence belonging to this live Bridge and game."""
    evidence = read_runtime_json(RUNTIME / filename)
    snapshot = read_runtime_json(RUNTIME / "jj-bridge-last-snapshot.json")
    if not evidence or not snapshot:
        return None
    game = evidence.get("gameID")
    observed = evidence.get("observedAt")
    pid = evidence.get("pid")
    if (not isinstance(game, str) or not re.fullmatch(r"[0-9a-fA-F-]{36}", game)
            or game != snapshot.get("gameID")
            or not isinstance(observed, (int, float))
            or not 0 <= time.time() - observed <= 6
            or type(pid) is not int or pid <= 1):
        return None
    try:
        pid_file = RUNTIME / "jj-bridge.pid"
        if pid_file.is_symlink() or pid_file.read_text().strip() != str(pid):
            return None
        os.kill(pid, 0)
    except OSError:
        return None
    return evidence, snapshot


def read_rematch_evidence():
    current = read_current_visual_evidence("jj-rematch-ready.json")
    if not current:
        return None
    evidence, _ = current
    game = evidence["gameID"]
    kind = evidence.get("kind", "result")
    if kind not in ("opening", "result"):
        return None
    return {"gameID": game, "kind": kind} if kind == "opening" else {"gameID": game}


def read_visual_stall_status():
    current = read_current_visual_evidence("jj-visual-stall.json")
    if not current:
        return None
    evidence, snapshot = current
    observed, confirmed = evidence.get("frameObservedAt"), snapshot.get("observedAt")
    if type(observed) is not int or type(confirmed) is not int or not 0 <= confirmed < observed < 2**53:
        return None
    # Display-only state: never include the top-level gameID needed for rematch.
    return {"visualStall": {"gameID": evidence["gameID"], "frameObservedAt": observed}}


def write_runtime_json(path, value):
    if RUNTIME.is_symlink() or not RUNTIME.is_dir():
        raise OSError("JJ 运行目录不可用")
    descriptor, temporary = tempfile.mkstemp(prefix=".jj-control-", dir=RUNTIME)
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            json.dump(value, stream, ensure_ascii=False)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass


def jj_launcher_is_running():
    pid_file = RUNTIME / "jj-start.pid"
    lock_pid_file = RUNTIME / "jj-start.lock" / "pid"
    try:
        if (RUNTIME.is_symlink() or pid_file.is_symlink() or lock_pid_file.is_symlink()
                or not pid_file.is_file() or not lock_pid_file.is_file()):
            return False
        raw_pid = pid_file.read_text(encoding="utf-8").strip()
        if (not raw_pid.isdigit() or int(raw_pid) <= 1
                or lock_pid_file.read_text(encoding="utf-8").strip() != raw_pid):
            return False
        os.kill(int(raw_pid), 0)
        process_env = dict(os.environ, LC_ALL="en_US.UTF-8")
        command = subprocess.run(
            ["ps", "-ww", "-p", raw_pid, "-o", "command="],
            check=True,
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=process_env,
        ).stdout
        cwd_output = subprocess.run(
            ["lsof", "-a", "-p", raw_pid, "-d", "cwd", "-Fn"],
            check=True,
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=process_env,
        ).stdout
        cwd = next((line[1:] for line in cwd_output.splitlines() if line.startswith("n")), None)
        return "start_jj.sh" in command and cwd == str(ROOT)
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


class Handler(SimpleHTTPRequestHandler):
    def log_request(self, code="-", size="-"):
        if str(code) == "200" and urlsplit(self.path).path == "/api/jj-bridge-rematch":
            return
        super().log_request(code, size)

    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def end_headers(self):
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        if self.path.split("?", 1)[0].endswith((".html", ".js", ".css", ".json")) or self.path.split("?", 1)[0].endswith("/"):
            self.send_header("Cache-Control", "no-cache")
        super().end_headers()

    def _json(self, status, payload):
        body = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _safe_write(self, record):
        if not isinstance(record, dict) or not isinstance(record.get("id"), str) or not record["id"]:
            raise ValueError("棋谱记录缺少有效 id")
        DATA.mkdir(parents=True, exist_ok=True)
        name = hashlib.sha256(record["id"].encode()).hexdigest() + ".json"
        target = DATA / name
        temporary = DATA / (name + ".tmp")
        temporary.write_text(json.dumps(record, ensure_ascii=False), encoding="utf-8")
        temporary.replace(target)

    def _same_origin(self):
        origin = self.headers.get("Origin")
        return origin is None or urlsplit(origin).netloc == self.headers.get("Host")

    def do_GET(self):
        request = urlsplit(self.path)
        path = request.path
        if path.startswith("/data/imported/"):
            return self.send_error(404)
        if path == "/api/jj-bridge-pairing":
            if not self._same_origin():
                return self._json(403, {"error": "cross-origin request denied"})
            if not launch_nonce_is_valid(request.query):
                return self._json(403, {"error": "launch nonce required"})
            return self._json(200, read_pairing_grant() or {"available": False})
        if path == "/api/jj-bridge-rematch":
            if not self._same_origin() or not launch_nonce_is_valid(request.query):
                return self._json(403, {"error": "launch nonce required"})
            return self._json(200, read_rematch_evidence() or read_visual_stall_status() or {})
        if path == "/api/jj-bridge-new-game-status":
            if not self._same_origin():
                return self._json(403, {"error": "cross-origin request denied"})
            if not launch_nonce_is_valid(request.query):
                return self._json(403, {"error": "launch nonce required"})
            request_ids = parse_qs(request.query, keep_blank_values=True).get("requestId", [])
            if len(request_ids) != 1 or not REQUEST_ID_PATTERN.fullmatch(request_ids[0]):
                return self._json(400, {"error": "invalid request id"})
            status = read_runtime_json(JJ_NEW_GAME_STATUS)
            if not status or status.get("requestID") != request_ids[0]:
                return self._json(404, {"error": "new-game request not found"})
            return self._json(200, status)
        if path == "/api/imported-records":
            records = []
            if DATA.exists():
                for path in DATA.glob("*.json"):
                    try:
                        records.append(json.loads(path.read_text(encoding="utf-8")))
                    except (OSError, json.JSONDecodeError):
                        continue
            return self._json(200, records)
        return super().do_GET()

    def do_POST(self):
        request = urlsplit(self.path)
        if request.path != "/api/jj-bridge-new-game":
            return self._json(404, {"error": "not found"})
        if not self._same_origin():
            return self._json(403, {"error": "cross-origin request denied"})
        if not launch_nonce_is_valid(request.query):
            return self._json(403, {"error": "launch nonce required"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return self._json(400, {"error": "invalid content length"})
        if length <= 0 or length > 2048:
            return self._json(413, {"error": "invalid request size"})
        try:
            payload = json.loads(self.rfile.read(length))
        except (ValueError, json.JSONDecodeError):
            return self._json(400, {"error": "invalid JSON body"})
        if not isinstance(payload, dict) or payload.get("side") not in ("red", "black", "auto"):
            return self._json(400, {"error": "side must be red or black or auto"})
        if payload["side"] == "auto":
            evidence = read_rematch_evidence()
            if not evidence or evidence["gameID"] != payload.get("gameID"):
                return self._json(409, {"error": "未确认当前 JJ 结算界面"})
        if not jj_launcher_is_running():
            return self._json(409, {"error": "JJ 启动监督器未运行，请先通过 ./start_jj.sh 启动联动"})

        with JJ_NEW_GAME_LOCK:
            if RUNTIME.is_symlink() or JJ_NEW_GAME_REQUEST.is_symlink():
                return self._json(503, {"error": "JJ 本机控制目录不可用"})
            if JJ_NEW_GAME_REQUEST.exists():
                return self._json(409, {"error": "已有新局请求正在排队"})
            current = read_runtime_json(JJ_NEW_GAME_STATUS)
            if current and current.get("state") in ("queued", "checking", "restarting"):
                return self._json(409, {"error": "上一条再来一局请求尚未完成"})
            request_id = secrets.token_hex(16)
            side = payload["side"]
            try:
                write_runtime_json(JJ_NEW_GAME_STATUS, {
                    "requestID": request_id,
                    "side": side,
                    "state": "queued",
                    "message": "已收到请求，等待 JJ 启动器处理。",
                })
                write_runtime_json(JJ_NEW_GAME_REQUEST, {
                    "requestID": request_id,
                    "side": side,
                    **({"gameID": payload["gameID"]} if side == "auto" else {}),
                })
            except OSError as error:
                JJ_NEW_GAME_REQUEST.unlink(missing_ok=True)
                JJ_NEW_GAME_STATUS.unlink(missing_ok=True)
                return self._json(503, {"error": f"无法提交新局请求：{error}"})
        return self._json(202, {"accepted": True, "requestID": request_id, "side": side})

    def do_PUT(self):
        if not self._same_origin():
            return self._json(403, {"error": "cross-origin request denied"})
        if urlsplit(self.path).path != "/api/imported-records":
            return self._json(404, {"error": "not found"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length > MAX_BODY:
                return self._json(413, {"error": "payload too large"})
            records = json.loads(self.rfile.read(length))
            if not isinstance(records, list):
                records = [records]
            for record in records:
                self._safe_write(record)
            return self._json(200, {"saved": len(records)})
        except (ValueError, json.JSONDecodeError, OSError) as error:
            return self._json(400, {"error": str(error)})

    def do_DELETE(self):
        if not self._same_origin():
            return self._json(403, {"error": "cross-origin request denied"})
        path = unquote(urlsplit(self.path).path)
        prefix = "/api/imported-records/"
        if path == "/api/imported-records":
            if DATA.exists():
                for item in DATA.glob("*.json"):
                    item.unlink(missing_ok=True)
            return self._json(200, {"deleted": "all"})
        if not path.startswith(prefix):
            return self._json(404, {"error": "not found"})
        record_id = path[len(prefix):]
        if not record_id or "/" in record_id:
            return self._json(400, {"error": "invalid id"})
        name = hashlib.sha256(record_id.encode()).hexdigest() + ".json"
        (DATA / name).unlink(missing_ok=True)
        return self._json(200, {"deleted": record_id})


def main():
    first_port = int(os.environ.get("PORT", "8000"))
    host = "127.0.0.1" if os.environ.get("JJ_PACKAGED") == "1" else "0.0.0.0"
    for port in range(first_port, 65536):
        try:
            server = ThreadingHTTPServer((host, port), Handler)
        except OSError as error:
            if error.errno == errno.EADDRINUSE:
                continue
            raise
        print(f"楚河 v1.0 已启动：http://{host}:{port}", flush=True)
        server.serve_forever()
        return
    raise SystemExit(f"从端口 {first_port} 起没有可用端口")


if __name__ == "__main__":
    main()
