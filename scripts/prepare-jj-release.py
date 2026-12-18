#!/usr/bin/env python3
"""Reuse verified Release build artifacts; SwiftPM owns all actual builds."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys


def files_digest(root, paths):
    entries = []
    for path in paths:
        if path.is_dir():
            entries.extend(p for p in path.rglob('*') if p.is_file())
        elif path.is_file():
            entries.append(path)
    return [[str(p.relative_to(root)), hashlib.sha256(p.read_bytes()).hexdigest()]
            for p in sorted(set(entries))]


def inputs(package):
    def command(*args):
        return subprocess.check_output(args, text=True).strip()

    return {
        'schema': 1,
        'package': str(package),
        'sources': files_digest(package, [package / 'Package.swift', package / 'Package.resolved',
                                          package / 'Sources', package / '.swiftpm/configuration']),
        'swift': [shutil.which('swift'), command('swift', '--version'), command('xcrun', '--find', 'swift')],
        'sdk': [command('xcrun', '--show-sdk-path'), command('xcrun', '--show-sdk-version')],
        'environment': {key: os.environ[key] for key in sorted(os.environ)
                        if key in ('DEVELOPER_DIR', 'TOOLCHAINS', 'SDKROOT', 'SWIFT_EXEC', 'CC', 'CXX',
                                   'MACOSX_DEPLOYMENT_TARGET') or key.startswith('SWIFTPM_')},
    }


def artifacts(package):
    release = package / '.build/release'
    executables = [release / name for name in ('jj-bridge', 'jj-visual-probe')]
    bundle = release / 'JJBridge_JJBridgeCore.bundle'
    executables.append(bundle / 'paddi-recognizer')
    if not all(p.is_file() and os.access(p, os.X_OK) for p in executables) or not all(
            (bundle / name).is_file() for name in ('worker.py', 'xiangqi-nano-v3.onnx')):
        return None
    return files_digest(release, executables + [bundle])


def main(package):
    stamp = package / '.build/jj-release-verified.json'
    current = inputs(package)
    output = artifacts(package)
    try:
        previous = json.loads(stamp.read_text())
    except (OSError, ValueError):
        previous = None
    if output is not None and previous == {'inputs': current, 'artifacts': output}:
        print('Swift Release verified cache hit')
        return

    stamp.unlink(missing_ok=True)
    print('Swift Release cache miss; building with SwiftPM', flush=True)
    subprocess.run(['swift', 'build', '--package-path', str(package), '--configuration', 'release'], check=True)
    output = artifacts(package)
    if output is None or inputs(package) != current:
        raise RuntimeError('Release artifacts missing or build inputs changed during build; retry required')
    temporary = stamp.with_suffix('.tmp')
    temporary.write_text(json.dumps({'inputs': current, 'artifacts': output}, ensure_ascii=False))
    temporary.replace(stamp)


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
