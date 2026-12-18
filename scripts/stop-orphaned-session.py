"""Recover a recorded, dead launcher without touching unrelated sessions."""
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time


ENV = dict(os.environ, LC_ALL="en_US.UTF-8")


def snapshot():
    rows = {}
    output = subprocess.check_output(
        ["/bin/ps", "-ww", "-axo", "pid=,ppid=,pgid=,stat=,lstart=,command="],
        env=ENV, encoding="utf-8",
    )
    for line in output.splitlines():
        fields = line.split(None, 9)
        if len(fields) == 10 and all(s.isdigit() for s in fields[:3]):
            pid, parent, group = map(int, fields[:3])
            if not fields[3].startswith("Z"):
                rows[pid] = (parent, group, " ".join(fields[4:9]), fields[9])
    return rows


def project_command(command, root, runtime):
    if re.match(r"^(?:/bin/)?(?:bash|sh) " + re.escape(str(root / "start_jj.sh")) + r"(?: |$)", command):
        return True
    if re.match(r"^(?:/bin/)?(?:bash|sh) start_jj\.sh(?: |$)", command):
        return True
    if command.startswith(("tail ", "/usr/bin/tail ")) and command.endswith(" -f " + str(runtime / "jj-bridge.log")):
        return True
    if re.match(r"^\S*[Pp]ython(?:3(?:\.\d+)?)? " + re.escape(str(root / "scripts")) + r"/(?:app_server|run_server)\.py(?: |$)", command):
        return True
    if re.match(r"^(?:\S*/)?node " + re.escape(str(root / "scripts/jj-computer-use-daemon.mjs")) + r"(?: |$)", command):
        return True
    build = str(root / "macos/JJBridge/.build") + "/"
    if command.startswith(build):
        return bool(re.match(re.escape(build) + r"[^ ]*?/(?:jj-bridge|jj-visual-probe|paddi-recognizer)(?: |$)", command))
    return False


def candidates(rows, owner, root, runtime, cwd):
    if owner in rows:
        return set()
    selected = set()
    while True:
        found = {pid for pid, (parent, group, _, command) in rows.items()
                 if (group == owner or parent in selected) and pid > 1
                 and project_command(command, root, runtime) and cwd(pid) == root}
        if found <= selected:
            return selected
        selected |= found


def cwd(pid):
    result = subprocess.run(["/usr/sbin/lsof", "-a", "-p", str(pid), "-d", "cwd", "-Fn"],
                            capture_output=True, env=ENV, encoding="utf-8")
    return next((Path(line[1:]) for line in result.stdout.splitlines() if line.startswith("n")), None)


def recover(root, runtime):
    marker, lock = runtime / "jj-start.pid", runtime / "jj-start.lock/pid"
    if runtime.is_symlink() or marker.is_symlink() or lock.is_symlink() or lock.parent.is_symlink():
        raise RuntimeError("拒绝清理符号链接运行目录或 PID 文件")
    if not marker.is_file() or not lock.is_file():
        return
    raw = marker.read_text().strip()
    if not raw.isdigit() or int(raw) <= 1 or lock.read_text().strip() != raw:
        return
    owner = int(raw)
    rows = snapshot()
    if owner in rows:
        return
    owned = {pid: rows[pid][2:] for pid in candidates(rows, owner, root, runtime, cwd)}
    for sig in (signal.SIGTERM, signal.SIGKILL):
        current = snapshot()
        if owner in current:
            raise RuntimeError("旧启动器 PID 已被复用，停止清理")
        for pid, identity in owned.items():
            if pid in current and current[pid][2:] == identity:
                try:
                    os.kill(pid, sig)
                except ProcessLookupError:
                    pass
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            current = snapshot()
            if not any(pid in current and current[pid][2:] == identity for pid, identity in owned.items()):
                break
            time.sleep(0.1)
        else:
            continue
        break
    current = snapshot()
    if any(pid in current and current[pid][2:] == identity for pid, identity in owned.items()):
        raise RuntimeError("旧会话进程仍在运行")
    if owned:
        print("已清理旧会话进程：" + ", ".join(map(str, sorted(owned))))


if __name__ == "__main__":
    try:
        recover(Path(sys.argv[1]), Path(sys.argv[2]))
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"旧会话清理失败：{error}")
