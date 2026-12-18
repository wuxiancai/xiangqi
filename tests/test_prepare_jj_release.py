import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location('prepare_jj_release', Path(__file__).resolve().parents[1] / 'scripts/prepare-jj-release.py')
prepare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prepare)


class ReleaseCacheTests(unittest.TestCase):
    def test_cache_validates_inputs_outputs_and_failed_build(self):
        with tempfile.TemporaryDirectory() as directory:
            package = Path(directory)
            (package / 'Sources').mkdir()
            source = package / 'Sources/main.swift'
            source.write_text('first')
            (package / 'Package.swift').write_text('manifest')
            resource = package / 'Sources/model.onnx'
            resource.write_bytes(b'model')
            release = package / '.build/release'
            builds = []

            def build(*args, **kwargs):
                builds.append(1)
                bundle = release / 'JJBridge_JJBridgeCore.bundle'
                bundle.mkdir(parents=True, exist_ok=True)
                (bundle / 'model.onnx').write_bytes(resource.read_bytes())
                (bundle / 'worker.py').write_text('worker')
                (bundle / 'xiangqi-nano-v3.onnx').write_bytes(resource.read_bytes())
                (bundle / 'paddi-recognizer').write_text('recognizer')
                (bundle / 'paddi-recognizer').chmod(0o755)
                for name in ('jj-bridge', 'jj-visual-probe'):
                    artifact = release / name
                    artifact.write_text(source.read_text())
                    artifact.chmod(0o755)

            with patch.object(prepare.subprocess, 'check_output', return_value='toolchain'), patch.object(prepare.subprocess, 'run', side_effect=build):
                prepare.main(package)
                prepare.main(package)
                self.assertEqual(len(builds), 1)
                source.write_text('second')
                prepare.main(package)
                resource.write_bytes(b'new model')
                prepare.main(package)
                (release / 'jj-bridge').unlink()
                prepare.main(package)
                (release / 'JJBridge_JJBridgeCore.bundle/model.onnx').write_bytes(b'corrupt')
                prepare.main(package)
                self.assertEqual(len(builds), 5)
                prepare.main(package)
                self.assertEqual(len(builds), 5)

            source.write_text('third')
            with patch.object(prepare.subprocess, 'check_output', return_value='toolchain'), patch.object(prepare.subprocess, 'run', side_effect=subprocess.CalledProcessError(1, 'swift')):
                with self.assertRaises(subprocess.CalledProcessError):
                    prepare.main(package)
                self.assertFalse((package / '.build/jj-release-verified.json').exists())


if __name__ == '__main__':
    unittest.main()
