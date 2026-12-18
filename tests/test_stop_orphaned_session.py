import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("orphan_cleanup", Path(__file__).resolve().parents[1] / "scripts/stop-orphaned-session.py")
cleanup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cleanup)


class OrphanCleanupTests(unittest.TestCase):
    def setUp(self):
        self.root = Path("/project/象棋")
        self.runtime = self.root / ".runtime"
        self.rows = {
            101: (1, 100, "time", "bash start_jj.sh"),
            102: (1, 100, "time", f"{self.root}/macos/JJBridge/.build/release/jj-bridge --test"),
            103: (102, 103, "time", f"{self.root}/macos/JJBridge/.build/release/Bundle/paddi-recognizer --model fixture"),
            104: (103, 103, "time", f"{self.root}/macos/JJBridge/.build/release/Bundle/paddi-recognizer --model fixture"),
            105: (1, 100, "time", f"tail -n +1 -f {self.runtime}/jj-bridge.log"),
            106: (1, 100, "time", f"/usr/bin/python3 {self.root}/scripts/app_server.py"),
            107: (1, 100, "time", "bash start_jj.sh"),
            108: (1, 999, "time", f"tail -f {self.runtime}/jj-bridge.log"),
            109: (1, 100, "time", "/bin/sleep 60"),
            110: (1, 100, "time", f"/usr/bin/python3 {self.root}/scripts/run_server.py --port 8000"),
        }

    def test_recover_only_verified_session(self):
        def cwd(pid):
            return Path("/other/project") if pid == 107 else self.root
        self.assertEqual(cleanup.candidates(self.rows, 100, self.root, self.runtime, cwd), {101, 102, 103, 104, 105, 106, 110})

    def test_live_or_reused_owner_prevents_cleanup(self):
        self.rows[100] = (1, 100, "time", "/bin/sleep 60")
        self.assertEqual(cleanup.candidates(self.rows, 100, self.root, self.runtime, lambda _: self.root), set())


if __name__ == "__main__":
    unittest.main()
