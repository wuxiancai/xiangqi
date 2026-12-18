import importlib.util
import json
import os
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "app_server",
    ROOT / "scripts" / "app_server.py",
)
APP_SERVER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(APP_SERVER)


class PairingGrantTests(unittest.TestCase):
    def payload(self, *, expires_at=None, token=None):
        return {
            "version": 1,
            "port": 8765,
            "pairingToken": token or "a" * 64,
            "expiresAt": (
                expires_at
                or (datetime.now(timezone.utc) + timedelta(minutes=5))
                .isoformat()
                .replace("+00:00", "Z")
            ),
            "pid": os.getpid(),
        }

    def write_payload(self, directory, payload):
        path = Path(directory) / "pairing.json"
        path.write_text(json.dumps(payload), encoding="utf-8")
        return path

    def test_reads_live_pairing_grant(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_payload(directory, self.payload())
            grant = APP_SERVER.read_pairing_grant(path)
            self.assertEqual(grant["port"], 8765)
            self.assertEqual(grant["pairingToken"], "a" * 64)

    def test_rejects_expired_or_malformed_grants(self):
        with tempfile.TemporaryDirectory() as directory:
            expired = self.payload(
                expires_at=(datetime.now(timezone.utc) - timedelta(seconds=1))
                .isoformat()
                .replace("+00:00", "Z")
            )
            self.assertIsNone(
                APP_SERVER.read_pairing_grant(self.write_payload(directory, expired))
            )
            malformed = self.payload(token="not-a-token")
            self.assertIsNone(
                APP_SERVER.read_pairing_grant(self.write_payload(directory, malformed))
            )

    def test_rejects_symbolic_link(self):
        with tempfile.TemporaryDirectory() as directory:
            target = self.write_payload(directory, self.payload())
            link = Path(directory) / "pairing-link.json"
            link.symlink_to(target)
            self.assertIsNone(APP_SERVER.read_pairing_grant(link))

    def test_rejects_symbolic_link_runtime_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "runtime-target"
            target.mkdir()
            runtime_link = Path(directory) / "runtime-link"
            runtime_link.symlink_to(target, target_is_directory=True)
            self.write_payload(target, self.payload())
            original_runtime = APP_SERVER.RUNTIME
            original_grant = APP_SERVER.PAIRING_GRANT
            try:
                APP_SERVER.RUNTIME = runtime_link
                APP_SERVER.PAIRING_GRANT = runtime_link / "pairing.json"
                self.assertIsNone(APP_SERVER.read_pairing_grant())
            finally:
                APP_SERVER.RUNTIME = original_runtime
                APP_SERVER.PAIRING_GRANT = original_grant


class LaunchNonceTests(unittest.TestCase):
    def test_requires_the_current_launch_nonce_when_present(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "launch-nonce"
            path.write_text("b" * 32, encoding="utf-8")
            self.assertTrue(APP_SERVER.launch_nonce_is_valid(f"nonce={'b' * 32}", path))
            self.assertFalse(APP_SERVER.launch_nonce_is_valid(f"nonce={'c' * 32}", path))
            self.assertFalse(APP_SERVER.launch_nonce_is_valid("", path))

    def test_allows_legacy_serving_until_a_launch_nonce_exists(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "launch-nonce"
            self.assertTrue(APP_SERVER.launch_nonce_is_valid("", path))
            path.write_text("not-a-valid-nonce", encoding="utf-8")
            self.assertFalse(APP_SERVER.launch_nonce_is_valid("nonce=not-a-valid-nonce", path))


class JJNewGameControlTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.originals = {
            "RUNTIME": APP_SERVER.RUNTIME,
            "LAUNCH_NONCE_FILE": APP_SERVER.LAUNCH_NONCE_FILE,
            "JJ_NEW_GAME_REQUEST": APP_SERVER.JJ_NEW_GAME_REQUEST,
            "JJ_NEW_GAME_STATUS": APP_SERVER.JJ_NEW_GAME_STATUS,
            "jj_launcher_is_running": APP_SERVER.jj_launcher_is_running,
        }
        runtime = Path(self.temp_dir.name)
        APP_SERVER.RUNTIME = runtime
        APP_SERVER.LAUNCH_NONCE_FILE = runtime / "jj-launch-nonce"
        APP_SERVER.JJ_NEW_GAME_REQUEST = runtime / "jj-new-game-request.json"
        APP_SERVER.JJ_NEW_GAME_STATUS = runtime / "jj-new-game-status.json"
        APP_SERVER.LAUNCH_NONCE_FILE.write_text("b" * 32, encoding="utf-8")
        APP_SERVER.jj_launcher_is_running = lambda: True
        self.server = APP_SERVER.ThreadingHTTPServer(("127.0.0.1", 0), APP_SERVER.Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.base_url = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)
        for name, value in self.originals.items():
            setattr(APP_SERVER, name, value)
        self.temp_dir.cleanup()

    def post(self, payload, *, nonce="b" * 32, origin=None):
        headers = {"Content-Type": "application/json"}
        if origin is not None:
            headers["Origin"] = origin
        request = Request(
            f"{self.base_url}/api/jj-bridge-new-game?{urlencode({'nonce': nonce})}",
            data=json.dumps(payload).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        return urlopen(request, timeout=3)

    def assert_post_status(self, expected_status, payload, **kwargs):
        with self.assertRaises(HTTPError) as captured:
            self.post(payload, **kwargs)
        try:
            self.assertEqual(captured.exception.code, expected_status)
        finally:
            captured.exception.close()

    def test_accepts_side_and_exposes_queued_status(self):
        with self.post({"side": "red"}) as response:
            self.assertEqual(response.status, 202)
            result = json.loads(response.read())
        self.assertTrue(result["accepted"])
        self.assertEqual(result["side"], "red")
        self.assertRegex(result["requestID"], r"^[0-9a-f]{32}$")
        request = json.loads(APP_SERVER.JJ_NEW_GAME_REQUEST.read_text(encoding="utf-8"))
        self.assertEqual(request, {"requestID": result["requestID"], "side": "red"})
        with urlopen(
            f"{self.base_url}/api/jj-bridge-new-game-status?nonce={'b' * 32}&requestId={result['requestID']}",
            timeout=3,
        ) as response:
            status = json.loads(response.read())
        self.assertEqual(status["state"], "queued")

    def test_accepts_black_and_rejects_when_supervisor_is_not_running(self):
        with self.post({"side": "black"}) as response:
            result = json.loads(response.read())
        self.assertEqual(result["side"], "black")
        APP_SERVER.JJ_NEW_GAME_REQUEST.unlink()
        APP_SERVER.jj_launcher_is_running = lambda: False
        self.assert_post_status(409, {"side": "red"})

    def write_rematch_evidence(self, game_id, *, age=0, pid=None, kind="result"):
        import time
        pid = os.getpid() if pid is None else pid
        (APP_SERVER.RUNTIME / "jj-bridge.pid").write_text(str(os.getpid()))
        APP_SERVER.write_runtime_json(APP_SERVER.RUNTIME / "jj-bridge-last-snapshot.json", {"gameID": game_id})
        APP_SERVER.write_runtime_json(APP_SERVER.RUNTIME / "jj-rematch-ready.json", {
            "gameID": game_id, "pid": pid, "observedAt": time.time() - age, "kind": kind,
        })

    def test_auto_rematch_requires_fresh_current_game_evidence(self):
        game = "12345678-1234-1234-1234-123456789abc"
        self.assert_post_status(409, {"side": "auto", "gameID": game})
        self.write_rematch_evidence(game, age=30)
        self.assert_post_status(409, {"side": "auto", "gameID": game})
        self.write_rematch_evidence(game, pid=os.getpid() + 1)
        self.assert_post_status(409, {"side": "auto", "gameID": game})
        self.write_rematch_evidence(game)
        self.assert_post_status(409, {"side": "auto", "gameID": "wrong"})
        self.assert_post_status(403, {"side": "auto", "gameID": game}, nonce="c" * 32)
        with urlopen(f"{self.base_url}/api/jj-bridge-rematch?nonce={'b' * 32}", timeout=3) as response:
            self.assertEqual(json.loads(response.read()), {"gameID": game})
        with self.post({"side": "auto", "gameID": game}) as response:
            result = json.loads(response.read())
        request = json.loads(APP_SERVER.JJ_NEW_GAME_REQUEST.read_text())
        self.assertEqual(request, {"requestID": result["requestID"], "side": "auto", "gameID": game})
        self.assert_post_status(409, {"side": "auto", "gameID": game})

    def test_visual_stall_is_display_only_and_expires_after_a_verified_board(self):
        import time
        game = "12345678-1234-1234-1234-123456789abc"
        (APP_SERVER.RUNTIME / "jj-bridge.pid").write_text(str(os.getpid()))
        snap = APP_SERVER.RUNTIME / "jj-bridge-last-snapshot.json"
        event = APP_SERVER.RUNTIME / "jj-visual-stall.json"
        APP_SERVER.write_runtime_json(snap, {"gameID": game, "observedAt": 1000})
        APP_SERVER.write_runtime_json(event, {"gameID": game, "pid": os.getpid(),
                                              "observedAt": time.time(), "frameObservedAt": 1100})
        path = f"{self.base_url}/api/jj-bridge-rematch?nonce={'b' * 32}"
        with urlopen(path, timeout=3) as response:
            self.assertEqual(json.loads(response.read()), {"visualStall": {"gameID": game, "frameObservedAt": 1100}})
        self.assert_post_status(409, {"side": "auto", "gameID": game})
        APP_SERVER.write_runtime_json(snap, {"gameID": game, "observedAt": 1101})
        with urlopen(path, timeout=3) as response:
            self.assertEqual(json.loads(response.read()), {})
        APP_SERVER.write_runtime_json(snap, {"gameID": game, "observedAt": 1000})
        APP_SERVER.write_runtime_json(event, {"gameID": game, "pid": os.getpid() + 1,
                                              "observedAt": time.time(), "frameObservedAt": 1100})
        with urlopen(path, timeout=3) as response:
            self.assertEqual(json.loads(response.read()), {})

    def test_opening_reset_uses_same_auto_request_and_validates_evidence_kind(self):
        game = "12345678-1234-1234-1234-123456789abc"
        self.write_rematch_evidence(game, kind="invalid")
        self.assert_post_status(409, {"side": "auto", "gameID": game})
        self.write_rematch_evidence(game, kind="opening")
        self.assertEqual(APP_SERVER.read_rematch_evidence(), {"gameID": game, "kind": "opening"})
        with self.post({"side": "auto", "gameID": game}) as response:
            result = json.loads(response.read())
        self.assertEqual(json.loads(APP_SERVER.JJ_NEW_GAME_REQUEST.read_text()),
                         {"requestID": result["requestID"], "side": "auto", "gameID": game})

    def test_rejects_invalid_side_nonce_origin_and_duplicate_request(self):
        self.assert_post_status(400, {"side": "unknown"})
        self.assert_post_status(403, {"side": "black"}, nonce="c" * 32)
        self.assert_post_status(403, {"side": "black"}, origin="http://attacker.invalid")
        self.post({"side": "black"}).close()
        self.assert_post_status(409, {"side": "red"})


if __name__ == "__main__":
    unittest.main()
