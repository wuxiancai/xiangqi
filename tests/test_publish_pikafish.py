import hashlib
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("publish_pikafish", ROOT / "scripts" / "publish_pikafish.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class EnsureNetworkTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)

    def tearDown(self):
        self.temporary.cleanup()

    def test_reuses_matching_file(self):
        network = self.root / "pikafish.nnue"
        network.write_bytes(b"verified-network")
        digest = hashlib.sha256(network.read_bytes()).hexdigest()
        MODULE.ensure_network(network, "file:///does-not-exist", digest)
        self.assertEqual(network.read_bytes(), b"verified-network")

    def test_replaces_stale_file_after_download_validation(self):
        source = self.root / "source.nnue"
        network = self.root / "pikafish.nnue"
        source.write_bytes(b"new-network")
        network.write_bytes(b"old-network")
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        MODULE.ensure_network(network, source.as_uri(), digest)
        self.assertEqual(network.read_bytes(), b"new-network")
        self.assertFalse(any(self.root.glob(".pikafish-nnue-*")))

    def test_rejects_symlink_destination(self):
        target = self.root / "target.nnue"
        target.write_bytes(b"target")
        link = self.root / "pikafish.nnue"
        os.symlink(target, link)
        with self.assertRaisesRegex(RuntimeError, "符号链接"):
            MODULE.ensure_network(link, target.as_uri(), hashlib.sha256(b"target").hexdigest())

    def test_rejects_mismatched_download_without_replacing_existing_file(self):
        source = self.root / "source.nnue"
        network = self.root / "pikafish.nnue"
        source.write_bytes(b"new-network")
        network.write_bytes(b"old-network")
        with self.assertRaisesRegex(RuntimeError, "SHA-256 不匹配"):
            MODULE.ensure_network(network, source.as_uri(), hashlib.sha256(b"different").hexdigest())
        self.assertEqual(network.read_bytes(), b"old-network")


if __name__ == "__main__":
    unittest.main()
