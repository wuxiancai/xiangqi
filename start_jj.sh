#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
BRIDGE_PORT="${JJ_BRIDGE_PORT:-8765}"
BRIDGE_PORT_EXPLICIT=0
if [[ -n "${JJ_BRIDGE_PORT:-}" ]]; then BRIDGE_PORT_EXPLICIT=1; fi
APP_PORT="${JJ_APP_PORT:-8000}"
VISUAL_FPS="${JJ_VISUAL_FPS:-60}"
MAX_CONFIRMED_MOVES="${JJ_MAX_CONFIRMED_MOVES:-0}"
INITIAL_BOARD="${JJ_INITIAL_BOARD:-}"
INITIAL_SIDE="${JJ_INITIAL_SIDE_TO_MOVE:-red}"
STANDARD_INITIAL_BOARD="rheakaehr..........c.....c.p.p.p.p.p..................P.P.P.P.P.C.....C..........RHEAKAEHR"
READ_ONLY="${JJ_READ_ONLY:-0}"
INPUT_DRIVER="${JJ_INPUT_DRIVER:-applescript}"
PADDI_VISUAL_ENABLED="${JJ_ENABLE_PADDI_VISUAL:-1}"
RUNTIME="${JJ_RUNTIME_DIR:-$ROOT/.runtime}"
PACKAGED="${JJ_PACKAGED:-0}"
BRIDGE_BIN="$ROOT/macos/JJBridge/.build/release/jj-bridge"
PROBE_BIN="$ROOT/macos/JJBridge/.build/release/jj-visual-probe"
BRIDGE_LOG="$RUNTIME/jj-bridge.log"
BRIDGE_FIFO="$RUNTIME/jj-bridge.pipe"
APP_LOG="$RUNTIME/app-server.log"
BRIDGE_PID=""
TRANSITION_PROBE_PID=""
CONFIRMED_NEW_GAME_SEED=""
BRIDGE_HAS_STARTED=0
BRIDGE_LOG_START_LINE=1
LOGGER_PID=""
LOG_VIEWER_PID=""
APP_PID=""
BRIDGE_PID_FILE="$RUNTIME/jj-bridge.pid"
START_LOCK_DIR="$RUNTIME/jj-start.lock"
START_LOCK_PID_FILE="$START_LOCK_DIR/pid"
LAUNCHER_PID_FILE="$RUNTIME/jj-start.pid"
LAST_BRIDGE_PORT_FILE="$RUNTIME/jj-last-bridge-port"
START_LOCK_OWNED=0
CUA_DAEMON_SOCKET="$RUNTIME/jj-computer-use.sock"
CUA_DAEMON_LOG="$RUNTIME/jj-computer-use-daemon.log"
CUA_DAEMON_PID_FILE="$RUNTIME/jj-computer-use.pid"
CUA_DAEMON_SCRIPT="$ROOT/scripts/jj-computer-use-daemon.mjs"
CUA_DAEMON_PID=""
LAUNCH_NONCE_FILE="$RUNTIME/jj-launch-nonce"
RECOVERY_SNAPSHOT_FILE="$RUNTIME/jj-bridge-last-snapshot.json"
NEW_GAME_REQUEST_FILE="$RUNTIME/jj-new-game-request.json"
NEW_GAME_STATUS_FILE="$RUNTIME/jj-new-game-status.json"
STARTUP_TIMING_LOG="$RUNTIME/jj-startup-timing.log"
STARTUP_SECONDS=0

log_startup_stage() {
  printf '[%s] elapsed=%ss stage=%s\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$((SECONDS - STARTUP_SECONDS))" "$1" \
    >> "$STARTUP_TIMING_LOG"
}

bridge_process_command() {
  # Finder-launched apps can inherit the C locale. Keep Unicode paths intact.
  LC_ALL=en_US.UTF-8 ps -ww -p "$1" -o command= 2>/dev/null || true
}

bridge_pid_is_running() {
  local pid="$1" process_state
  kill -0 "$pid" 2>/dev/null || return 1
  process_state="$(ps -p "$pid" -o stat= 2>/dev/null || true)"
  [[ -n "$process_state" && "$process_state" != Z* ]]
}

is_project_bridge_process() {
  local pid="$1"
  local command
  command="$(bridge_process_command "$pid")"
  [[ "$command" == "$BRIDGE_BIN" || "$command" == "$BRIDGE_BIN "* ]]
}

stop_bridge_pid() {
  local pid="$1"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  bridge_pid_is_running "$pid" || return 0
  if ! is_project_bridge_process "$pid"; then
    printf 'PID %s 不是本项目 JJ Bridge，拒绝终止：%s\n' "$pid" "$(bridge_process_command "$pid")" >&2
    return 1
  fi
  kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 30); do
    bridge_pid_is_running "$pid" || break
    sleep 0.1
  done
  if bridge_pid_is_running "$pid"; then
    printf 'JJ Bridge（PID %s）未在 3 秒内退出，发送 SIGKILL。\n' "$pid" >&2
    kill -KILL "$pid" 2>/dev/null || true
  fi
  for _ in $(seq 1 10); do
    bridge_pid_is_running "$pid" || break
    sleep 0.1
  done
  ! bridge_pid_is_running "$pid"
}

find_bridge_listener_pids() {
  command -v lsof >/dev/null 2>&1 || return 0
  local end_port=$((BRIDGE_PORT + 20))
  (( end_port > 65535 )) && end_port=65535
  for candidate_port in $(seq "$BRIDGE_PORT" "$end_port"); do
    lsof -nP -t -iTCP:"$candidate_port" -sTCP:LISTEN 2>/dev/null || true
  done | sort -u
}

find_project_bridge_pids() {
  LC_ALL=en_US.UTF-8 ps -ww -axo pid=,command= | while read -r pid command; do
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    [[ "$command" == "$BRIDGE_BIN" || "$command" == "$BRIDGE_BIN "* ]] || continue
    printf '%s\n' "$pid"
  done | sort -u
}

is_project_launcher_process() {
  local pid="$1" command cwd process_state
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  process_state="$(LC_ALL=en_US.UTF-8 ps -p "$pid" -o stat= 2>/dev/null || true)"
  # A terminated launcher can remain briefly as a zombie. It is not an
  # active supervisor and must never block a new launch.
  [[ -n "$process_state" && "$process_state" != Z* ]] || return 1
  command="$(LC_ALL=en_US.UTF-8 ps -ww -p "$pid" -o command= 2>/dev/null || true)"
  [[ "$command" =~ ^(/bin/)?(bash|sh)[[:space:]]+([^[:space:]]*/)?start_jj\.sh([[:space:]]|$) ]] || return 1
  cwd="$(LC_ALL=en_US.UTF-8 lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1)"
  [[ "$cwd" == "$ROOT" ]]
}

find_project_launcher_pids() {
  # Command substitutions inherit argv; exclude our entire process tree.
  # Keep the zombie check and revalidate ownership before returning a PID.
  LC_ALL=en_US.UTF-8 ps -ww -axo pid=,ppid=,stat=,command= | awk -v self="$$" -v caller="$PPID" '
    $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
      parent[$1]=$2
      if ($3 !~ /^Z/ && $4 ~ /^(\/bin\/)?(bash|sh)$/ && $5 ~ /(^|\/)start_jj\.sh$/) candidate[$1]=1
    }
    END {
      for (pid in candidate) {
        if (pid == caller) continue
        p=pid
        while (p > 1 && p != self && p in parent && parent[p] != p) p=parent[p]
        if (p != self) print pid
      }
    }' | while read -r pid; do
    if is_project_launcher_process "$pid"; then
      printf '%s\n' "$pid"
    fi
  done | sort -u
}

bridge_listener_is_ready() {
  local pid="$1"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  bridge_run_has_log "WebSocket 已监听 ws://127.0.0.1:${BRIDGE_PORT}" || return 1
  lsof -nP -a -p "$pid" -iTCP:"$BRIDGE_PORT" -sTCP:LISTEN -t 2>/dev/null | grep -Fxq "$pid"
}

pairing_endpoint_is_ready() {
  local response
  response="$(curl --silent --show-error --fail --max-time 1 \
    "http://127.0.0.1:${APP_PORT}/api/jj-bridge-pairing?nonce=${LAUNCH_NONCE}" 2>/dev/null)" || return 1
  python3 -c 'import json,sys; data=json.load(sys.stdin); sys.exit(0 if data.get("available") is True and data.get("port") == int(sys.argv[1]) else 1)' \
    "$BRIDGE_PORT" <<< "$response"
}

bridge_run_has_log() {
  tail -n +"$BRIDGE_LOG_START_LINE" "$BRIDGE_LOG" | grep -F -- "$1" >/dev/null
}

bridge_pairing_is_ready() {
  # The browser may consume the one-time grant before the supervisor polls.
  # Only evidence from this Bridge process's run can replace the grant.
  bridge_run_has_log 'JJ_BRIDGE_PAIRED' || pairing_endpoint_is_ready
}

find_app_listener_pids() {
  local port="$1"
  command -v lsof >/dev/null 2>&1 || return 0
  lsof -nP -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | sort -u || true
}

app_server_process_command() {
  LC_ALL=en_US.UTF-8 ps -ww -p "$1" -o command= 2>/dev/null || true
}

is_project_app_server() {
  local pid="$1" command
  command="$(app_server_process_command "$pid")"
  [[ -n "$command" && (
    "$command" == *"$ROOT/scripts/app_server.py"*
    || "$command" == *"$ROOT/scripts/run_server.py"*
  ) ]]
}

stop_app_server_pid() {
  local pid="$1"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 0
  if ! is_project_app_server "$pid"; then
    printf 'PID %s 不是本项目 Chess 网页服务，拒绝终止：%s\n' "$pid" "$(app_server_process_command "$pid")" >&2
    return 1
  fi
  kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 30); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
  done
  kill -KILL "$pid" 2>/dev/null || true
  return 0
}

cua_daemon_process_command() {
  LC_ALL=en_US.UTF-8 ps -ww -p "$1" -o command= 2>/dev/null || true
}

is_project_cua_daemon() {
  local pid="$1" command
  command="$(cua_daemon_process_command "$pid")"
  [[ -n "$command" && "$command" == *"$CUA_DAEMON_SCRIPT"* ]]
}

stop_cua_daemon_pid() {
  local pid="$1"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 0
  if ! is_project_cua_daemon "$pid"; then
    printf 'PID %s 不是本项目后台输入 daemon，拒绝终止：%s\n' "$pid" "$(cua_daemon_process_command "$pid")" >&2
    return 1
  fi
  kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 20); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
  done
  kill -KILL "$pid" 2>/dev/null || true
  return 0
}

fail() {
  if [[ -n "$BRIDGE_PID" ]] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
    kill "$BRIDGE_PID" 2>/dev/null || true
    wait "$BRIDGE_PID" 2>/dev/null || true
  fi
  if [[ -n "$CUA_DAEMON_PID" ]] && kill -0 "$CUA_DAEMON_PID" 2>/dev/null; then
    kill "$CUA_DAEMON_PID" 2>/dev/null || true
    wait "$CUA_DAEMON_PID" 2>/dev/null || true
  fi
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  if [[ -n "$LOGGER_PID" ]] && kill -0 "$LOGGER_PID" 2>/dev/null; then
    kill "$LOGGER_PID" 2>/dev/null || true
    wait "$LOGGER_PID" 2>/dev/null || true
  fi
  if [[ -n "$LOG_VIEWER_PID" ]] && kill -0 "$LOG_VIEWER_PID" 2>/dev/null; then
    kill "$LOG_VIEWER_PID" 2>/dev/null || true
    wait "$LOG_VIEWER_PID" 2>/dev/null || true
  fi
  rm -f "$BRIDGE_PID_FILE" "$CUA_DAEMON_PID_FILE" "$RUNTIME/jj-bridge-pairing.json" "$LAUNCH_NONCE_FILE" "$BRIDGE_FIFO" "$CUA_DAEMON_SOCKET" "$NEW_GAME_REQUEST_FILE" "$NEW_GAME_STATUS_FILE" "$RUNTIME/jj-rematch-ready.json"
  if [[ "$START_LOCK_OWNED" == "1" ]]; then
    local lock_pid=""
    lock_pid="$(cat "$START_LOCK_PID_FILE" 2>/dev/null || true)"
    if [[ "$lock_pid" == "$$" ]]; then rm -rf "$START_LOCK_DIR"; fi
    if [[ "$(cat "$LAUNCHER_PID_FILE" 2>/dev/null || true)" == "$$" ]]; then rm -f "$LAUNCHER_PID_FILE"; fi
    START_LOCK_OWNED=0
  fi
  printf '错误：%s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<EOF
用法：./start_jj.sh [auto|red|black|stop]

auto  自动根据 JJ 棋盘红黑方向识别你的执方（默认）
red   手动指定你在 JJ 象棋执红
black 手动指定你在 JJ 象棋执黑
stop  停止后台运行的 JJ Bridge

PaddiChess ONNX 视觉链路已接入；默认启用视觉联动，直接运行 ./start_jj.sh 即自动识别执方并持续对弈，直到将死或规则判和。
正常模式默认持续对弈，直到将死或规则判和后自动续局（JJ_MAX_CONFIRMED_MOVES=0）。
也可使用 ./start_jj.sh red|black 手动指定 JJ 执方；Chess 页面保留手动选择新局执方，也会在正常自动模式下核验结算页并自动续局。
可用 JJ_MAX_CONFIRMED_MOVES=N 设置确认着数上限（0 表示不限）；只读模式可设置 JJ_READ_ONLY=1。
也可通过环境变量设置：JJ_BRIDGE_PORT、JJ_APP_PORT、JJ_VISUAL_FPS、JJ_INPUT_DRIVER（默认 applescript；可显式选择 computer-use）。
EOF
}

# Use a tracked child and Bash wait so Stop/quit can interrupt a pending
# transition probe without leaving a process capable of clicking the JJ window.
run_transition_probe() {
  local code=0
  "$PROBE_BIN" "$@" &
  TRANSITION_PROBE_PID=$!
  wait "$TRANSITION_PROBE_PID" || code=$?
  TRANSITION_PROBE_PID=""
  return "$code"
}

cleanup() {
  local status="${1:-0}"
  trap - EXIT INT TERM HUP
  [[ "$START_LOCK_OWNED" == "1" ]] || exit "$status"
  if [[ -n "$TRANSITION_PROBE_PID" ]]; then
    local command
    command="$(bridge_process_command "$TRANSITION_PROBE_PID")"
    if [[ "$command" == "$PROBE_BIN" || "$command" == "$PROBE_BIN "* ]]; then
      kill -TERM "$TRANSITION_PROBE_PID" 2>/dev/null || true
      wait "$TRANSITION_PROBE_PID" 2>/dev/null || true
    fi
  fi
  if [[ -n "$BRIDGE_PID" ]] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
    kill "$BRIDGE_PID" 2>/dev/null || true
    wait "$BRIDGE_PID" 2>/dev/null || true
    printf '\n已停止 JJ 视觉联动服务。\n' || true
  fi
  rm -f "$BRIDGE_PID_FILE" "$RUNTIME/jj-bridge-pairing.json" "$LAUNCH_NONCE_FILE" "$NEW_GAME_REQUEST_FILE" "$NEW_GAME_STATUS_FILE" "$RUNTIME/jj-rematch-ready.json"
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
    printf '已停止本脚本启动的 Chess 本机网页服务。\n' || true
  fi
  if [[ -n "$LOGGER_PID" ]] && kill -0 "$LOGGER_PID" 2>/dev/null; then
    kill "$LOGGER_PID" 2>/dev/null || true
    wait "$LOGGER_PID" 2>/dev/null || true
  fi
  if [[ -n "$LOG_VIEWER_PID" ]] && kill -0 "$LOG_VIEWER_PID" 2>/dev/null; then
    kill "$LOG_VIEWER_PID" 2>/dev/null || true
    wait "$LOG_VIEWER_PID" 2>/dev/null || true
  fi
  if [[ -n "$CUA_DAEMON_PID" ]] && kill -0 "$CUA_DAEMON_PID" 2>/dev/null; then
    kill "$CUA_DAEMON_PID" 2>/dev/null || true
    wait "$CUA_DAEMON_PID" 2>/dev/null || true
  fi
  rm -f "$BRIDGE_FIFO" "$CUA_DAEMON_PID_FILE" "$CUA_DAEMON_SOCKET"
  if [[ "$START_LOCK_OWNED" == "1" ]]; then
    local lock_pid=""
    lock_pid="$(cat "$START_LOCK_PID_FILE" 2>/dev/null || true)"
    if [[ "$lock_pid" == "$$" ]]; then rm -rf "$START_LOCK_DIR"; fi
    if [[ "$(cat "$LAUNCHER_PID_FILE" 2>/dev/null || true)" == "$$" ]]; then rm -f "$LAUNCHER_PID_FILE"; fi
    START_LOCK_OWNED=0
  fi
  exit "$status"
}

trap 'cleanup 130' INT
trap 'cleanup 143' TERM
trap 'cleanup 129' HUP

if [[ "$(uname -s)" != "Darwin" ]]; then
  fail "JJ 视觉鼠标联动目前只支持 macOS。"
fi

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ "${1:-}" == "stop" || "${1:-}" == "--stop" ]]; then
  python3 "$ROOT/scripts/stop-orphaned-session.py" "$ROOT" "$RUNTIME" || exit 1
  stopped=0
  # Stop the owning supervisor first; otherwise it restarts the Bridge after
  # a direct child PID is terminated. Also recover old launchers whose lock
  # folder was removed by earlier stop implementations.
  launcher_candidates="$({
    cat "$LAUNCHER_PID_FILE" "$START_LOCK_PID_FILE" 2>/dev/null || true
    find_project_launcher_pids
  } | awk '/^[0-9]+$/ && !seen[$0]++')"
  if [[ -n "$launcher_candidates" ]]; then
    while IFS= read -r launcher_pid; do
      [[ "$launcher_pid" =~ ^[0-9]+$ && "$launcher_pid" != "$$" ]] || continue
      is_project_launcher_process "$launcher_pid" || continue
      kill -TERM "$launcher_pid" 2>/dev/null || true
      for _ in $(seq 1 60); do
        is_project_launcher_process "$launcher_pid" || break
        sleep 0.1
      done
      if is_project_launcher_process "$launcher_pid"; then
        printf '启动器 PID %s 未及时退出，发送 SIGKILL。\n' "$launcher_pid" >&2
        kill -KILL "$launcher_pid" 2>/dev/null || true
      fi
      stopped=1
      printf '已停止本项目联动启动器（PID %s）。\n' "$launcher_pid"
    done <<< "$launcher_candidates"
  fi

  bridge_candidates="$({
    cat "$BRIDGE_PID_FILE" 2>/dev/null || true
    find_project_bridge_pids
    find_bridge_listener_pids
  } | awk '/^[0-9]+$/ && !seen[$0]++')"
  if [[ -n "$bridge_candidates" ]]; then
    while IFS= read -r bridge_pid; do
      [[ "$bridge_pid" =~ ^[0-9]+$ ]] || continue
      if ! is_project_bridge_process "$bridge_pid"; then
        printf '检测到非本项目监听进程 PID %s，保留不动：%s\n' \
          "$bridge_pid" "$(bridge_process_command "$bridge_pid")" >&2
        continue
      fi
      if stop_bridge_pid "$bridge_pid"; then
        printf '已停止本项目 JJ Bridge（PID %s）。\n' "$bridge_pid"
        stopped=1
      fi
    done <<< "$bridge_candidates"
  fi
  for daemon_pid in $(pgrep -f "$CUA_DAEMON_SCRIPT" 2>/dev/null || true); do
    if stop_cua_daemon_pid "$daemon_pid"; then
      printf '已停止 JJ 后台输入 daemon（PID %s）。\n' "$daemon_pid"
    fi
  done

  remaining_bridges="$(find_project_bridge_pids)"
  if [[ -n "$remaining_bridges" ]]; then
    printf '错误：以下本项目 Bridge 仍在运行：%s\n' "${remaining_bridges//$'\n'/, }" >&2
    exit 1
  fi
  if [[ "$stopped" -eq 0 ]]; then printf '没有发现仍在运行的本项目 JJ 联动服务。\n'; fi
  rm -f "$BRIDGE_PID_FILE" "$LAUNCHER_PID_FILE" "$CUA_DAEMON_PID_FILE" \
    "$RUNTIME/jj-bridge-pairing.json" "$LAUNCH_NONCE_FILE" "$BRIDGE_FIFO" "$CUA_DAEMON_SOCKET" "$RUNTIME/jj-rematch-ready.json"
  rm -rf "$START_LOCK_DIR"
  printf '本项目 JJ Bridge 和监督器已停止；其他应用的端口监听保持不变。\n'
  exit 0
fi

mkdir -p "$RUNTIME"
if [[ -L "$RUNTIME" ]]; then fail ".runtime 不能是符号链接。"; fi
python3 "$ROOT/scripts/stop-orphaned-session.py" "$ROOT" "$RUNTIME" || exit 1
STARTUP_SECONDS=$SECONDS
log_startup_stage "launcher_started"
if ! mkdir "$START_LOCK_DIR" 2>/dev/null; then
  for _ in $(seq 1 20); do
    [[ -s "$START_LOCK_PID_FILE" ]] && break
    sleep 0.05
  done
  existing_launcher="$(cat "$START_LOCK_PID_FILE" 2>/dev/null || true)"
  existing_command="$(LC_ALL=en_US.UTF-8 ps -ww -p "$existing_launcher" -o command= 2>/dev/null || true)"
  if [[ "$existing_launcher" =~ ^[0-9]+$ ]] \
    && kill -0 "$existing_launcher" 2>/dev/null \
    && [[ "$existing_command" == *"$ROOT/start_jj.sh"* || "$existing_command" == *"start_jj.sh red"* || "$existing_command" == *"start_jj.sh black"* ]]; then
    fail "JJ 联动已经由 PID $existing_launcher 启动。请复用现有 Chess 页面；不要再开第二个联动页面。停止请运行 ./start_jj.sh stop。"
  fi
  rm -rf "$START_LOCK_DIR"
  mkdir "$START_LOCK_DIR" || fail "无法取得 JJ 联动启动锁。"
fi
START_LOCK_OWNED=1
trap 'if [[ "$(cat "$START_LOCK_PID_FILE" 2>/dev/null || true)" == "$$" ]]; then rm -rf "$START_LOCK_DIR"; fi' EXIT
printf '%s\n' "$$" > "$START_LOCK_PID_FILE"
chmod 600 "$START_LOCK_PID_FILE"
# A previous launcher can outlive its lock folder if stopped by an older
# script version. Never start a second supervisor for the same project.
existing_launchers="$(find_project_launcher_pids)" || { printf '错误：无法查询联动监督器进程。\n' >&2; exit 1; }
if [[ -n "$existing_launchers" ]]; then
  printf '错误：检测到本项目已有联动监督器 PID %s。请先运行 ./start_jj.sh stop 清理旧会话。\n' "${existing_launchers//$'\n'/, }" >&2
  exit 1
fi
existing_bridges="$(find_project_bridge_pids)" || { printf '错误：无法查询 JJ Bridge 进程。\n' >&2; exit 1; }
if [[ -n "$existing_bridges" ]]; then
  printf '错误：检测到本项目遗留 JJ Bridge PID %s。请先运行 ./start_jj.sh stop 清理旧服务，避免重复 Bridge。\n' "${existing_bridges//$'\n'/, }" >&2
  exit 1
fi
printf '%s\n' "$$" > "$LAUNCHER_PID_FILE"
chmod 600 "$LAUNCHER_PID_FILE"
trap 'cleanup $?' EXIT

if [[ "$PADDI_VISUAL_ENABLED" != "1" ]]; then
  fail "JJ 自动对弈需要 PaddiChess ONNX 视觉链路；请移除 JJ_ENABLE_PADDI_VISUAL=0，或设置 JJ_ENABLE_PADDI_VISUAL=1。"
fi

JJ_SIDE="${1:-${JJ_SIDE:-auto}}"
[[ "$JJ_SIDE" == "auto" || "$JJ_SIDE" == "red" || "$JJ_SIDE" == "black" ]] \
  || fail "执方必须是 auto、red 或 black。"
[[ "$MAX_CONFIRMED_MOVES" =~ ^[0-9]+$ ]] && (( MAX_CONFIRMED_MOVES >= 0 && MAX_CONFIRMED_MOVES <= 100000 )) \
  || fail "JJ_MAX_CONFIRMED_MOVES 必须是 0–100000 的整数；默认 0 表示持续对弈，正数表示确认 N 着后暂停。"
[[ "$READ_ONLY" == "0" || "$READ_ONLY" == "1" ]] || fail "JJ_READ_ONLY 只能是 0 或 1。"
[[ "$INPUT_DRIVER" == "computer-use" || "$INPUT_DRIVER" == "applescript" ]] \
  || fail "JJ_INPUT_DRIVER 只能是 computer-use 或 applescript。"
[[ "$INITIAL_SIDE" == "red" || "$INITIAL_SIDE" == "black" ]] || fail "JJ_INITIAL_SIDE_TO_MOVE 必须是 red 或 black。"
if [[ -n "$INITIAL_BOARD" ]]; then
  [[ "$INITIAL_BOARD" =~ ^[rheakcpRHEAKCP.]{90}$ ]] || fail "JJ_INITIAL_BOARD 必须是由棋子编码及 . 组成的 90 字符棋盘。"
else
  [[ "$INITIAL_SIDE" == "red" ]] || fail "设置 JJ_INITIAL_SIDE_TO_MOVE 时必须同时设置 JJ_INITIAL_BOARD。"
fi

required_commands=(node python3 curl nc lsof)
if [[ "$PACKAGED" != "1" ]]; then required_commands+=(swift python3.12); fi
for command_name in "${required_commands[@]}"; do
  command -v "$command_name" >/dev/null 2>&1 || fail "缺少命令：${command_name}。请先安装 Xcode Command Line Tools 和 Python 3。"
done

chmod 700 "$RUNTIME"
LAUNCH_NONCE="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
[[ "$LAUNCH_NONCE" =~ ^[0-9a-f]{32}$ ]] || fail "无法生成本次 Chess 启动标识。"
printf '%s\n' "$LAUNCH_NONCE" > "$LAUNCH_NONCE_FILE"
chmod 600 "$LAUNCH_NONCE_FILE"

if [[ -f "$CUA_DAEMON_PID_FILE" ]]; then
  previous_daemon_pid="$(cat "$CUA_DAEMON_PID_FILE" 2>/dev/null || true)"
  if [[ -n "$previous_daemon_pid" ]]; then
    stop_cua_daemon_pid "$previous_daemon_pid" || true
  fi
fi
rm -f "$CUA_DAEMON_PID_FILE" "$CUA_DAEMON_SOCKET"
rm -f "$NEW_GAME_REQUEST_FILE" "$NEW_GAME_STATUS_FILE" "$RUNTIME/jj-rematch-ready.json"

[[ "$BRIDGE_PORT" =~ ^[0-9]+$ ]] && (( BRIDGE_PORT >= 1024 && BRIDGE_PORT <= 65535 )) \
  || fail "JJ_BRIDGE_PORT 必须是 1024–65535 的整数。"
if [[ "$BRIDGE_PORT_EXPLICIT" == "1" ]]; then
  occupied_pids="$(lsof -nP -iTCP:"$BRIDGE_PORT" -sTCP:LISTEN -t 2>/dev/null || true)"
  [[ -z "$occupied_pids" ]] || fail "指定的 JJ_BRIDGE_PORT=$BRIDGE_PORT 已被进程 PID $occupied_pids 占用（可能绑定在非 127.0.0.1 网卡）；请更换端口，不会终止其他应用。"
  nc -z 127.0.0.1 "$BRIDGE_PORT" >/dev/null 2>&1 \
    && fail "指定的 JJ_BRIDGE_PORT=$BRIDGE_PORT 已有服务监听；请更换端口。"
else
  requested_port="$BRIDGE_PORT"
  selected_port=""
  scan_end=$((requested_port + 20))
  (( scan_end > 65535 )) && scan_end=65535
  previous_port="$(cat "$LAST_BRIDGE_PORT_FILE" 2>/dev/null || true)"
  start_port="$requested_port"
  if [[ "$previous_port" =~ ^[0-9]+$ ]] \
    && (( previous_port >= requested_port && previous_port <= scan_end )); then
    start_port=$((previous_port + 1))
    (( start_port > scan_end )) && start_port="$requested_port"
  fi
  candidate_ports=()
  for candidate_port in $(seq "$start_port" "$scan_end"); do candidate_ports+=("$candidate_port"); done
  if (( start_port > requested_port )); then
    for candidate_port in $(seq "$requested_port" "$((start_port - 1))"); do candidate_ports+=("$candidate_port"); done
  fi
  for candidate_port in "${candidate_ports[@]}"; do
    occupied_pids="$(lsof -nP -iTCP:"$candidate_port" -sTCP:LISTEN -t 2>/dev/null || true)"
    if [[ -z "$occupied_pids" ]] && ! nc -z 127.0.0.1 "$candidate_port" >/dev/null 2>&1; then
      selected_port="$candidate_port"
      break
    fi
  done
  [[ -n "$selected_port" ]] || fail "从端口 $requested_port 起的 21 个候选端口均被占用；请通过 JJ_BRIDGE_PORT 指定空闲端口。"
  BRIDGE_PORT="$selected_port"
  if [[ "$BRIDGE_PORT" != "$requested_port" ]]; then
    printf '本次 JJ Bridge 使用独立端口 %s（默认端口 %s；上次端口 %s 不复用，避免旧 Chess 标签页误连新会话）。\n' \
      "$BRIDGE_PORT" "$requested_port" "${previous_port:-无记录}"
  fi
fi

# The desktop already owns or has identified the project server. Keep its
# exact origin and verify the new nonce directly; never replace that server or
# fall through to another port. The terminal/Web discovery path is unchanged.
if [[ "${JJ_DESKTOP_OPEN:-0}" == "1" ]]; then
  nonce_status="$(curl --noproxy '*' --silent --output /dev/null --write-out '%{http_code}' --max-time 2 \
    "http://127.0.0.1:${APP_PORT}/api/jj-bridge-pairing?nonce=00000000000000000000000000000000" 2>/dev/null || true)"
  rematch_status="$(curl --noproxy '*' --silent --output /dev/null --write-out '%{http_code}' --max-time 2 \
    "http://127.0.0.1:${APP_PORT}/api/jj-bridge-rematch?nonce=${LAUNCH_NONCE}" 2>/dev/null || true)"
  printf 'JJ_DESKTOP_SERVER_CHECK port=%s invalidNonceHTTP=%s validNonceHTTP=%s\n' "$APP_PORT" "$nonce_status" "$rematch_status"
  [[ "$nonce_status" == "403" && "$rematch_status" == "200" ]] \
    || fail "App 网页服务校验失败（端口 ${APP_PORT}，HTTP ${nonce_status}/${rematch_status}），未启动联动。"
  APP_URL="http://127.0.0.1:${APP_PORT}/"
else
  # Reuse only an app server that enforces this launch's nonce. Older project
  # servers are replaced so stale Chess tabs cannot consume the new pairing grant.
  APP_URL=""
  for candidate_port in $(seq "$APP_PORT" "$((APP_PORT + 10))"); do
    candidate_pids="$(find_app_listener_pids "$candidate_port")"
    [[ -n "$candidate_pids" ]] || continue
    while IFS= read -r candidate_pid; do
      [[ -n "$candidate_pid" ]] || continue
      is_project_app_server "$candidate_pid" || continue
      nonce_status="$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 1 \
        "http://127.0.0.1:${candidate_port}/api/jj-bridge-pairing?nonce=00000000000000000000000000000000" 2>/dev/null || true)"
      rematch_status="$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 1 \
        "http://127.0.0.1:${candidate_port}/api/jj-bridge-rematch?nonce=${LAUNCH_NONCE}" 2>/dev/null || true)"
      if [[ "$nonce_status" == "403" && "$rematch_status" == "200" ]]; then
        APP_PORT="$candidate_port"
        APP_URL="http://127.0.0.1:${APP_PORT}/"
        break 2
      fi
      stop_app_server_pid "$candidate_pid" || true
    done <<< "$candidate_pids"
  done

  if [[ -z "$APP_URL" ]]; then
    printf '正在启动 Chess 本机网页服务……\n'
    nohup python3 "$ROOT/scripts/run_server.py" --port "$APP_PORT" >"$APP_LOG" 2>&1 </dev/null &
    APP_PID=$!
    for _ in $(seq 1 40); do
      if [[ -s "$APP_LOG" ]]; then
        detected_port="$(sed -n 's/.*http:\/\/0\.0\.0\.0:\([0-9][0-9]*\).*/\1/p' "$APP_LOG" | head -n 1)"
        if [[ -n "$detected_port" ]] && curl --silent --fail --max-time 1 \
          "http://127.0.0.1:${detected_port}/api/jj-bridge-pairing?nonce=${LAUNCH_NONCE}" >/dev/null 2>&1; then
          APP_PORT="$detected_port"
          APP_URL="http://127.0.0.1:${APP_PORT}/"
          break
        fi
      fi
      kill -0 "$APP_PID" 2>/dev/null || break
      sleep 0.25
    done
    [[ -n "$APP_URL" ]] || fail "Chess 本机网页服务启动失败，请查看 $APP_LOG。"
  fi
fi
log_startup_stage "chess_server_ready"

rm -f "$RUNTIME/jj-bridge-pairing.json"
# Open immediately after the app server is ready. The browser initializes
# Pikafish while the release build and read-only board preflight run. If
# the side is auto, the authenticated Bridge mapping supplies the real side.
PAGE_BASE_URL="${APP_URL/127.0.0.1/localhost}"
AUTO_URL="${PAGE_BASE_URL}?jjAutoConnect=1&jjSide=${JJ_SIDE}&jjReadOnly=${READ_ONLY}&launch=${LAUNCH_NONCE}&v=jj-loop-18"
printf '\n正在提前打开 Chess 页面；引擎加载与编译、棋盘预检并行进行。\n'
if [[ "${JJ_DESKTOP_OPEN:-0}" == "1" ]]; then
  # The desktop host consumes this URL instead of opening a browser tab.
  printf 'CHESS_DESKTOP_URL=%s\n' "$AUTO_URL"
elif command -v open >/dev/null 2>&1; then
  open "$AUTO_URL" || printf '无法自动打开浏览器，请手动访问 %s\n' "$AUTO_URL"
else
  printf '请手动访问 %s\n' "$AUTO_URL"
fi
log_startup_stage "chess_page_opened"

if [[ "$PACKAGED" == "1" ]]; then
  printf '使用 App 内置的 Paddi 识别程序与预编译 Swift Bridge。\n'
  log_startup_stage "paddi_recognizer_ready"
  log_startup_stage "swift_release_ready"
else
  printf '正在检查 JJ 视觉联动服务（Release）构建产物……\n'
  printf '正在准备 PaddiChess 象棋识别模型运行时……\n'
  "$ROOT/scripts/build-paddi-recognizer.sh"
  log_startup_stage "paddi_recognizer_ready"
  python3 "$ROOT/scripts/prepare-jj-release.py" "$ROOT/macos/JJBridge"
  log_startup_stage "swift_release_ready"

fi
[[ -x "$BRIDGE_BIN" ]] || fail "编译完成但找不到可执行文件：$BRIDGE_BIN。"
[[ -x "$PROBE_BIN" ]] || fail "编译完成但找不到 JJ 方向识别探针：$PROBE_BIN。"
# Desktop permission preflight: status only, no native consent requests.
# Keep the ordinary terminal and read-only paths unchanged.
if [[ "${JJ_DESKTOP_OPEN:-0}" == "1" ]]; then
  PERMISSION_ARGS=(--check-permissions)
  if [[ "$READ_ONLY" == "0" && "$INPUT_DRIVER" == "applescript" ]]; then
    PERMISSION_ARGS+=(--require-accessibility --require-automation)
  fi
  if ! permission_output="$("$PROBE_BIN" "${PERMISSION_ARGS[@]}" 2>&1)"; then
    printf '%s\n' "$permission_output" >&2
    case "$permission_output" in
      *screen_capture_permission_missing*) fail "JJ_PERMISSION_SCREEN：屏幕录制权限检查未通过，请在系统设置中手动授权。";;
      *accessibility_permission_missing*) fail "JJ_PERMISSION_ACCESSIBILITY：辅助功能权限检查未通过，请在系统设置中手动授权。";;
      *automation_permission_missing*) fail "JJ_PERMISSION_AUTOMATION：System Events 自动化权限检查未通过，请在系统设置中手动检查。";;
      *automation_status_unavailable*) fail "System Events 暂时无法确认自动化权限，不代表未授权。请重新打开楚河后再检查。";;
      *) fail "JJ 权限检查未完成：$permission_output";;
    esac
  fi
  log_startup_stage "desktop_permissions_ready"
fi
if [[ "$JJ_SIDE" == "auto" ]]; then
  printf '正在从 JJ 棋盘自动识别执方、当前盘面和行棋方（只读，不会点击）……\n'
else
  printf '正在只读核对 JJ 当前盘面和行棋方（执方按参数 %s 固定）……\n' "$JJ_SIDE"
fi

PROBE_LOG="$RUNTIME/jj-side-detection.log"
PROBE_SEED_BOARD="$INITIAL_BOARD"
PROBE_SEED_SIDE="$INITIAL_SIDE"
PROBE_RECOVERY_SEED_LOADED=0
if [[ -z "$PROBE_SEED_BOARD" && -s "$RECOVERY_SNAPSHOT_FILE" ]]; then
  recovered_probe_seed="$(python3 - "$RECOVERY_SNAPSHOT_FILE" <<'PY' 2>/dev/null || true
import json
import sys

allowed = set("rheakcpRHEAKCP.")
try:
    with open(sys.argv[1], "r", encoding="utf-8") as stream:
        snapshot = json.load(stream)
    board = snapshot.get("board")
    side = snapshot.get("sideToMove")
    if (snapshot.get("phase") != "playing"
            or not isinstance(snapshot.get("gameID"), str)
            or not snapshot["gameID"]
            or not isinstance(board, list)
            or len(board) != 90
            or any(cell is not None and cell not in allowed - {"."} for cell in board)
            or side not in ("red", "black")):
        raise ValueError("snapshot shape/phase invalid")
    cells = "".join("." if cell is None else cell for cell in board)
    if snapshot.get("boardHash") != cells + ":" + side:
        raise ValueError("snapshot hash mismatch")
    print(cells + "|" + side)
except Exception:
    raise SystemExit(1)
PY
  )"
  if [[ "$recovered_probe_seed" =~ ^[rheakcpRHEAKCP.]{90}\|(red|black)$ ]]; then
    PROBE_SEED_BOARD="${recovered_probe_seed%|*}"
    PROBE_SEED_SIDE="${recovered_probe_seed##*|}"
    PROBE_RECOVERY_SEED_LOADED=1
    printf '使用最近一次已验证的中局棋盘作恢复基准。\n'
  fi
fi
if [[ -z "$PROBE_SEED_BOARD" ]]; then
  PROBE_SEED_BOARD="$STANDARD_INITIAL_BOARD"
  PROBE_SEED_SIDE=red
  printf '使用标准开局作基准，检查红方是否已经完成首着。\n'
fi

PROBE_OK=0
PROBE_ARGS=(--sample-opening --initial-board "$PROBE_SEED_BOARD" --initial-side "$PROBE_SEED_SIDE")
if [[ "$PROBE_RECOVERY_SEED_LOADED" == 1 ]]; then
  PROBE_ARGS+=(--fallback-opening "$STANDARD_INITIAL_BOARD")
fi
if "$PROBE_BIN" "${PROBE_ARGS[@]}" > "$PROBE_LOG" 2>&1 \
  && grep -q 'JJ_PROBE_PREFLIGHT_OK' "$PROBE_LOG" \
  && grep -q 'JJ_PROBE_CONFIRMED' "$PROBE_LOG"; then
  PROBE_OK=1
fi
if [[ "$PROBE_OK" != "1" ]]; then
  cat "$PROBE_LOG" >&2
  if grep -q 'screen_capture_permission_missing' "$PROBE_LOG"; then
    fail "JJ_PERMISSION_SCREEN：缺少 macOS 屏幕录制权限，请授权后重新启动。"
  fi
  if grep -q '未找到标题为“JJ象棋”的可见窗口' "$PROBE_LOG"; then
    fail "未找到 JJ 象棋窗口，请打开 JJ 对局并保持窗口可见，然后重新启动。"
  fi
  fail "Paddi 无法从恢复基准唯一确认 JJ 当前盘面。只允许标准开局后 0/1 手，或已验证中局 seed 后恰好 1 手；完整 90 格、行棋方和当前帧摘要必须全部通过，拒绝猜测。"
fi
log_startup_stage "jj_board_preflight_ready"

confirmed_seed="$(python3 - "$PROBE_LOG" <<'PY' 2>/dev/null || true
import re
import sys

try:
    content = open(sys.argv[1], "r", encoding="utf-8").read()
    matches = re.findall(
        r"^JJ_PROBE_CONFIRMED board=([rheakcpRHEAKCP.]{90}) sideToMove=(red|black) jjUserSide=(red|black) hash=(\S+)$",
        content,
        re.MULTILINE,
    )
    if not matches:
        raise ValueError("missing confirmed snapshot")
    board, side, inferred_user_side, board_hash = matches[-1]
    if board_hash != board + ":" + side:
        raise ValueError("confirmed hash mismatch")
    print("|".join((board, side, inferred_user_side)))
except Exception:
    raise SystemExit(1)
PY
)"
if [[ ! "$confirmed_seed" =~ ^[rheakcpRHEAKCP.]{90}\|(red|black)\|(red|black)$ ]]; then
  cat "$PROBE_LOG" >&2
  fail "无法解析 Paddi 已确认的盘面与行棋方，拒绝启动。"
fi
INITIAL_BOARD="${confirmed_seed%%|*}"
confirmed_tail="${confirmed_seed#*|}"
INITIAL_SIDE="${confirmed_tail%%|*}"
inferred_side="${confirmed_tail##*|}"
if [[ "$JJ_SIDE" == "auto" ]]; then
  JJ_SIDE="$inferred_side"
  printf '自动识别结果：JJ 用户执%s；当前待行方=%s。\n' \
    "$([[ "$JJ_SIDE" == "red" ]] && echo 红方 || echo 黑方)" \
    "$([[ "$INITIAL_SIDE" == "red" ]] && echo 红方 || echo 黑方)"
else
  if [[ "$JJ_SIDE" != "$inferred_side" ]]; then
    printf 'JJ_SIDE_MISMATCH configured=%s detected=%s boardOrientation=%s\n' \
      "$JJ_SIDE" "$inferred_side" \
      "$(grep -o 'mirrored=[^ ]*' "$PROBE_LOG" | tail -n 1 | cut -d= -f2)" >&2
    cat "$PROBE_LOG" >&2
    fail "手动指定的 JJ 执方与 Paddi 根据棋盘红方位置独立识别的结果不一致（指定=$JJ_SIDE，识别=$inferred_side）。请检查当前 JJ 棋盘方向，或使用 ./start_jj.sh auto；已拒绝启动错误映射的自动对弈。"
  fi
  printf '手动执方：JJ 用户执%s；当前待行方=%s。\n' \
    "$([[ "$JJ_SIDE" == "red" ]] && echo 红方 || echo 黑方)" \
    "$([[ "$INITIAL_SIDE" == "red" ]] && echo 红方 || echo 黑方)"
fi
if lsof -nP -iTCP:"$BRIDGE_PORT" -sTCP:LISTEN -t >/dev/null 2>&1 \
  || nc -z 127.0.0.1 "$BRIDGE_PORT" >/dev/null 2>&1; then
  if [[ "$BRIDGE_PORT_EXPLICIT" == "1" ]]; then
    fail "指定的 JJ Bridge 端口 $BRIDGE_PORT 在只读预检期间被占用；请更换 JJ_BRIDGE_PORT。"
  fi
  previous_port="$BRIDGE_PORT"
  selected_port=""
  scan_end=$((previous_port + 20))
  (( scan_end > 65535 )) && scan_end=65535
  for candidate_port in $(seq "$((previous_port + 1))" "$scan_end"); do
    occupied_pids="$(lsof -nP -iTCP:"$candidate_port" -sTCP:LISTEN -t 2>/dev/null || true)"
    if [[ -z "$occupied_pids" ]] && ! nc -z 127.0.0.1 "$candidate_port" >/dev/null 2>&1; then
      selected_port="$candidate_port"
      break
    fi
  done
  [[ -n "$selected_port" ]] || fail "端口 $previous_port 在预检期间被占用，且后续 20 个候选端口均不可用。"
  BRIDGE_PORT="$selected_port"
  printf '端口 %s 在 JJ 只读预检期间被占用；已重新选择空闲端口 %s。\n' "$previous_port" "$BRIDGE_PORT"
fi

printf '正在启动 JJ 视觉识别与鼠标联动……\n'
: > "$BRIDGE_LOG"
: > "$CUA_DAEMON_LOG"
rm -f "$BRIDGE_FIFO"
mkfifo "$BRIDGE_FIFO"
(
  while true; do
    while IFS= read -r line || [[ -n "$line" ]]; do
      printf '[%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$line" >> "$BRIDGE_LOG"
    done < "$BRIDGE_FIFO"
  done
) &
LOGGER_PID=$!
if [[ "$READ_ONLY" == "0" && "$INPUT_DRIVER" == "computer-use" ]]; then
  nohup node "$CUA_DAEMON_SCRIPT" --socket "$CUA_DAEMON_SOCKET" --app com.tencent.xinWeChat \
    > "$CUA_DAEMON_LOG" 2>&1 </dev/null &
  CUA_DAEMON_PID=$!
  printf '%s\n' "$CUA_DAEMON_PID" > "$CUA_DAEMON_PID_FILE"
  chmod 600 "$CUA_DAEMON_PID_FILE"
  for _ in $(seq 1 80); do
    [[ -S "$CUA_DAEMON_SOCKET" ]] && break
    kill -0 "$CUA_DAEMON_PID" 2>/dev/null || fail "JJ Computer Use daemon 启动失败，请检查 $CUA_DAEMON_LOG。"
    sleep 0.1
  done
  [[ -S "$CUA_DAEMON_SOCKET" ]] || fail "JJ Computer Use daemon socket 未就绪。"
  export JJ_COMPUTER_USE_DAEMON_SOCKET="$CUA_DAEMON_SOCKET"
fi
export JJ_INPUT_DRIVER="$INPUT_DRIVER"
configure_bridge_args() {
  BRIDGE_ARGS=(--port "$BRIDGE_PORT" --jj-side "$JJ_SIDE" --visual --visual-fps "$VISUAL_FPS" \
    --max-confirmed-moves "$MAX_CONFIRMED_MOVES")
  if [[ "$READ_ONLY" == "1" ]]; then
    BRIDGE_ARGS+=(--read-only)
  fi
}
configure_bridge_args

write_new_game_status() {
  local request_id="$1" side="$2" state="$3" message="$4"
  python3 - "$NEW_GAME_STATUS_FILE" "$request_id" "$side" "$state" "$message" <<'PY'
import json
import os
import sys
import tempfile

target, request_id, side, state, message = sys.argv[1:]
directory = os.path.dirname(target)
fd, temporary = tempfile.mkstemp(prefix=".jj-control-", dir=directory)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump({"requestID": request_id, "side": side, "state": state, "message": message}, stream, ensure_ascii=False)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, target)
finally:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
PY
}

take_new_game_request() {
  python3 - "$NEW_GAME_REQUEST_FILE" <<'PY'
import json
import os
import re
import stat
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    metadata = path.lstat()
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_size > 4096:
        raise ValueError("request is not a regular small file")
    payload = json.loads(path.read_text(encoding="utf-8"))
    request_id = payload.get("requestID")
    side = payload.get("side")
    if not isinstance(request_id, str) or not re.fullmatch(r"[0-9a-f]{32}", request_id):
        raise ValueError("invalid request id")
    if side not in ("red", "black", "auto"):
        raise ValueError("invalid JJ side")
    game_id = payload.get("gameID") if side == "auto" else "-"
    if side == "auto" and (not isinstance(game_id, str) or not re.fullmatch(r"[0-9a-fA-F-]{36}", game_id)):
        raise ValueError("invalid rematch game id")
    path.unlink()
    print(request_id + "|" + side + "|" + game_id)
except FileNotFoundError:
    raise SystemExit(1)
except Exception:
    try:
        path.unlink()
    except OSError:
        pass
    raise SystemExit(2)
PY
}

prepare_new_game_seed() {
  local requested_side="$1"
  local probe_log="$RUNTIME/jj-side-detection-new-game.log"
  local confirmed_seed board side inferred probe_status=0
  CONFIRMED_NEW_GAME_SEED=""
  run_transition_probe --sample-opening --duration-seconds 20 --initial-board "$STANDARD_INITIAL_BOARD" --initial-side red > "$probe_log" 2>&1 || probe_status=$?
  if [[ "$probe_status" != 0 ]] \
    || ! grep -q 'JJ_PROBE_PREFLIGHT_OK' "$probe_log" \
    || ! grep -q 'JJ_PROBE_CONFIRMED' "$probe_log"; then
    printf '新局全盘预检未确认；仍须取得 JJ 的新棋盘。\n' >&2
    if [[ "$probe_status" != 0 && "$probe_status" != 3 ]]; then
      cat "$probe_log" >&2
      return 2 # permission/configuration/executable failures need explicit intervention
    fi
    return 1 # visual window timed out or no stable board yet
  fi
  confirmed_seed="$(python3 - "$probe_log" <<'PY' 2>/dev/null || true
import re
import sys

try:
    content = open(sys.argv[1], "r", encoding="utf-8").read()
    matches = re.findall(
        r"^JJ_PROBE_CONFIRMED board=([rheakcpRHEAKCP.]{90}) sideToMove=(red|black) jjUserSide=(red|black) hash=(\S+)$",
        content,
        re.MULTILINE,
    )
    if not matches:
        raise ValueError("missing confirmed board")
    board, side, inferred, board_hash = matches[-1]
    if board_hash != board + ":" + side:
        raise ValueError("confirmed hash mismatch")
    print(board + "|" + side + "|" + inferred)
except Exception:
    raise SystemExit(1)
PY
  )"
  if [[ ! "$confirmed_seed" =~ ^[rheakcpRHEAKCP.]{90}\|(red|black)\|(red|black)$ ]]; then
    printf '新局 Paddi 探针未输出可验证的 90 格棋盘。\n' >&2
    cat "$probe_log" >&2
    return 1
  fi
  board="${confirmed_seed%%|*}"
  local tail="${confirmed_seed#*|}"
  side="${tail%%|*}"
  inferred="${tail##*|}"
  if [[ "$requested_side" != "auto" && "$requested_side" != "$inferred" ]]; then
    printf '新局执方不匹配：所选=%s，Paddi 识别=%s。\n' "$requested_side" "$inferred" >&2
    cat "$probe_log" >&2
    return 1
  fi
  if [[ "$board:$side" != "$STANDARD_INITIAL_BOARD:red" ]] && ! opening_has_legal_first_move "$board:$side"; then
    printf '当前棋盘尚未确认为标准开局或合法红方首着。\n' >&2
    return 1
  fi
  CONFIRMED_NEW_GAME_SEED="$board|$side|$inferred"
}
start_bridge_process() {
  local -a launch_args=("${BRIDGE_ARGS[@]}")
  BRIDGE_LOG_START_LINE="$(( $(wc -l < "$BRIDGE_LOG") + 1 ))"
  if [[ "$BRIDGE_HAS_STARTED" == "0" && -n "$INITIAL_BOARD" ]]; then
    launch_args+=(--initial-board "$INITIAL_BOARD" --initial-side "$INITIAL_SIDE")
  elif [[ -s "$RECOVERY_SNAPSHOT_FILE" ]]; then
    local recovered_seed=""
    recovered_seed="$(python3 - "$RECOVERY_SNAPSHOT_FILE" <<'PY' 2>/dev/null || true
import json
import sys

allowed = set("rheakcpRHEAKCP.")
try:
    with open(sys.argv[1], "r", encoding="utf-8") as stream:
        snapshot = json.load(stream)
    board = snapshot.get("board")
    side = snapshot.get("sideToMove")
    if (snapshot.get("phase") != "playing"
            or not isinstance(snapshot.get("gameID"), str)
            or not snapshot["gameID"]
            or not isinstance(board, list)
            or len(board) != 90
            or any(cell is not None and cell not in allowed - {"."} for cell in board)
            or side not in ("red", "black")):
        raise ValueError("snapshot shape/phase invalid")
    cells = "".join("." if cell is None else cell for cell in board)
    if snapshot.get("boardHash") != cells + ":" + side:
        raise ValueError("snapshot hash mismatch")
    print(cells + "|" + side)
except Exception:
    raise SystemExit(1)
PY
    )"
    if [[ "$recovered_seed" =~ ^[rheakcpRHEAKCP.]{90}\|(red|black)$ ]]; then
      local recovered_board="${recovered_seed%|*}"
      local recovered_side="${recovered_seed##*|}"
      launch_args+=(--initial-board "$recovered_board" --initial-side "$recovered_side")
      printf '[%s] JJ_BRIDGE_SUPERVISOR recovery_seed_loaded side=%s; Paddi will re-recognize the full board before sync.\n' \
        "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$recovered_side" >> "$BRIDGE_LOG"
    fi
  fi
  rm -f "$RUNTIME/jj-bridge-pairing.json" "$RUNTIME/jj-rematch-ready.json"
  nohup "$BRIDGE_BIN" "${launch_args[@]}" > "$BRIDGE_FIFO" 2>&1 </dev/null &
  BRIDGE_PID=$!
  BRIDGE_HAS_STARTED=1
  printf '%s\n' "$BRIDGE_PID" > "$BRIDGE_PID_FILE"
  chmod 600 "$BRIDGE_PID_FILE"
}

new_game_board_is_ready() {
  local expected="$1" actual
  actual="$(tail -n +"$BRIDGE_LOG_START_LINE" "$BRIDGE_LOG" | sed -n 's/.*JJ_VISUAL_BOARD_READY .*boardHash=\([^ ]*\).*/\1/p' | head -n 1)"
  [[ -n "$actual" ]] || return 1
  [[ "$actual" == "$expected" ]] && return 0
  [[ "$expected" == "${STANDARD_INITIAL_BOARD}:red" ]] || return 1
  # Opponent may play the first red move during Bridge startup. Accept only
  # a rules-verified single legal opening ply; never guess across later moves.
  opening_has_legal_first_move "$actual"
}

opening_has_legal_first_move() {
  node --input-type=module -e '
    import { initialBoard, legalMoves, applyMove, positionKey } from "./src/rules.js";
    const board = initialBoard();
    process.exit(legalMoves(board, "red").some(move =>
      positionKey(applyMove(board, move), "black") === process.argv[1]) ? 0 : 1);
  ' "$1"
}

process_new_game_request() {
  local request_payload request_id requested_side request_tail game_id seed board next_side inferred_side expected_hash rematch_kind ready=0
  if ! request_payload="$(take_new_game_request)"; then
    return 0
  fi
  if [[ ! "$request_payload" =~ ^[0-9a-f]{32}\|(red|black|auto)\|([0-9a-fA-F-]{36}|-)$ ]]; then
    printf '[%s] JJ_NEW_GAME_REJECTED invalid_request\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" >> "$BRIDGE_LOG"
    return 0
  fi
  request_id="${request_payload%%|*}"
  request_tail="${request_payload#*|}"
  requested_side="${request_tail%%|*}"
  game_id="${request_tail##*|}"
  write_new_game_status "$request_id" "$requested_side" checking "正在检查 JJ 新局棋盘和所选执方…"
  printf '[%s] JJ_NEW_GAME_REQUEST request=%s side=%s\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$request_id" "$requested_side" >> "$BRIDGE_LOG"

  if [[ "$requested_side" == "auto" ]]; then
    # No auto-rematch in read-only or finite-budget validation runs.
    if [[ "$READ_ONLY" != "0" || "$MAX_CONFIRMED_MOVES" != "0" ]]; then
      write_new_game_status "$request_id" auto failed "只读或限着测试模式禁止自动续局。"
      return 0
    fi
    # Revalidate just before stopping the old Bridge; stale evidence fails
    # the request explicitly instead of leaving the queue permanently busy.
    if ! rematch_kind="$(python3 - "$game_id" "$BRIDGE_PID" <<'PY_REVALIDATE'
import sys
from pathlib import Path
sys.path.insert(0, str(Path.cwd() / "scripts"))
from app_server import read_rematch_evidence, RUNTIME
evidence = read_rematch_evidence()
try:
    valid = evidence and evidence["gameID"] == sys.argv[1] and (RUNTIME / "jj-bridge.pid").read_text().strip() == sys.argv[2]
except OSError:
    valid = False
if valid:
    print(evidence.get("kind", "result"))
raise SystemExit(0 if valid else 1)
PY_REVALIDATE
    )"; then
      write_new_game_status "$request_id" auto failed "结算画面证据已过期，未点击再来一局。"
      return 0
    fi
    # Old Bridge has fenced new moves and drained input before emitting
    # evidence. Stop it before any UI click so no old command can race.
    if [[ -n "$BRIDGE_PID" ]] && ! stop_bridge_pid "$BRIDGE_PID"; then
      write_new_game_status "$request_id" auto failed "旧 Bridge 未能安全停止，未点击再来一局。"
      return 0
    fi
    if [[ -n "$BRIDGE_PID" ]]; then wait "$BRIDGE_PID" 2>/dev/null || true; fi
    BRIDGE_PID=""
    rm -f "$RUNTIME/jj-rematch-ready.json" "$RUNTIME/jj-bridge-pairing.json"
    if [[ "$rematch_kind" == "result" ]]; then
      local click_status=0
      write_new_game_status "$request_id" auto checking "正在核验 JJ 结算页、对弈入口或新局棋盘。若 JJ 不在前台，请切回 JJ 窗口；点「停止」可取消。"
      run_transition_probe --click-rematch --initial-board "$STANDARD_INITIAL_BOARD" --initial-side red >> "$BRIDGE_LOG" 2>&1 || click_status=$?
      if [[ "$click_status" != 0 && "$click_status" != 4 ]]; then
        write_new_game_status "$request_id" auto failed "无法操作 JJ 结算窗口，请检查联动日志。"
        return 0
      fi
    fi
  fi

  # Auto rematch continues only with read-only probe windows after the
  # one result transition. Manual side selection keeps its original deadline.
  local preflight=0 retry=1
  while true; do
    if [[ "$requested_side" == auto ]]; then
      write_new_game_status "$request_id" auto checking "正在核验新局棋盘和执方（第 ${retry} 轮）；点「停止」可取消。"
    else
      write_new_game_status "$request_id" "$requested_side" checking "正在识别新局和执方，每秒一次，最多 20 秒…"
    fi
    if prepare_new_game_seed "$requested_side"; then
      seed="$CONFIRMED_NEW_GAME_SEED"
      break
    else
      preflight=$?
    fi
    if [[ "$requested_side" != auto || "$preflight" != 1 ]]; then
      write_new_game_status "$request_id" "$requested_side" failed "无法核验新局棋盘或执方。请确认 JJ 窗口与录屏权限正常，再启动联动。"
      printf '[%s] JJ_NEW_GAME_FAILED request=%s stage=preflight\n' \
        "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$request_id" >> "$BRIDGE_LOG"
      return 0
    fi
    retry=$((retry + 1))
    sleep 1
  done
  board="${seed%%|*}"
  local seed_tail="${seed#*|}"
  next_side="${seed_tail%%|*}"
  inferred_side="${seed_tail##*|}"
  expected_hash="${board}:${next_side}"

  write_new_game_status "$request_id" "$requested_side" restarting "棋盘已确认，正在重启 JJ Bridge 并重建新局同步…"
  if [[ -n "$BRIDGE_PID" ]] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
    if ! stop_bridge_pid "$BRIDGE_PID"; then
      write_new_game_status "$request_id" "$requested_side" failed "旧 JJ Bridge 未能安全停止；为避免双实例，没有切换新局。"
      return 0
    fi
    wait "$BRIDGE_PID" 2>/dev/null || true
  fi
  BRIDGE_PID=""
  JJ_SIDE="$inferred_side"
  INITIAL_BOARD="$board"
  INITIAL_SIDE="$next_side"
  BRIDGE_HAS_STARTED=0
  configure_bridge_args
  rm -f "$RECOVERY_SNAPSHOT_FILE" "$RUNTIME/jj-bridge-pairing.json"
  start_bridge_process

  for _ in $(seq 1 120); do
    if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then break; fi
    if bridge_listener_is_ready "$BRIDGE_PID" && bridge_pairing_is_ready \
      && new_game_board_is_ready "$expected_hash"; then
      ready=1
      break
    fi
    sleep 0.25
  done
  if [[ "$ready" == "1" ]]; then
    write_new_game_status "$request_id" "$JJ_SIDE" ready "新局已就绪。正在让 Chess 重新配对并同步完整棋盘。"
    printf '[%s] JJ_NEW_GAME_READY request=%s side=%s boardSideToMove=%s boardHash=%s bridgePID=%s\n' \
      "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$request_id" "$JJ_SIDE" "$INITIAL_SIDE" "$expected_hash" "$BRIDGE_PID" >> "$BRIDGE_LOG"
  else
    write_new_game_status "$request_id" "$requested_side" failed "新局 Bridge 未能在 30 秒内完成视觉识别和配对发布。请查看 .runtime/jj-bridge.log。"
    printf '[%s] JJ_NEW_GAME_FAILED request=%s stage=bridge_start pid=%s\n' \
      "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$request_id" "$BRIDGE_PID" >> "$BRIDGE_LOG"
  fi
}

start_bridge_process

BRIDGE_READY=0
for _ in $(seq 1 120); do
  if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
    cat "$BRIDGE_LOG" >&2
    fail "JJ 视觉联动服务启动失败。"
  fi
  if grep -q '无法启动视觉读取' "$BRIDGE_LOG" \
    || { [[ "$READ_ONLY" == "0" ]] && grep -q '辅助功能权限尚未授予' "$BRIDGE_LOG"; }; then
    cat "$BRIDGE_LOG" >&2
    fail "JJ 视觉服务缺少必要的窗口读取或鼠标控制权限。请先授予 macOS 屏幕录制和辅助功能权限。"
  fi
  if grep -q 'WebSocket 监听失败' "$BRIDGE_LOG"; then
    cat "$BRIDGE_LOG" >&2
    fail "JJ Bridge PID $BRIDGE_PID 无法监听 127.0.0.1:$BRIDGE_PORT；不会把别的进程占用的端口误判成启动成功。"
  fi
  if bridge_listener_is_ready "$BRIDGE_PID" \
    && bridge_pairing_is_ready \
    && bridge_run_has_log 'JJ_VISUAL_BOARD_READY'; then
    BRIDGE_READY=1
    break
  fi
  sleep 0.25
done
[[ "$BRIDGE_READY" -eq 1 ]] || {
  cat "$BRIDGE_LOG" >&2
  fail "JJ Bridge 未能完成启动、配对发布和稳定棋盘识别。请确认 JJ 象棋对局窗口已打开，并检查屏幕录制/辅助功能权限及 ${BRIDGE_LOG}。"
}
log_startup_stage "jj_bridge_ready"
if [[ "$BRIDGE_PORT_EXPLICIT" == "0" ]]; then
  printf '%s\n' "$BRIDGE_PORT" > "$LAST_BRIDGE_PORT_FILE"
  chmod 600 "$LAST_BRIDGE_PORT_FILE"
fi

printf '\nJJ 视觉联动服务已启动。\n'
printf 'JJ 执方：%s\n' "$JJ_SIDE"
if [[ "$MAX_CONFIRMED_MOVES" == "0" ]]; then
  printf '真实落子上限：不限（持续循环）\n'
else
  printf '本次真实落子上限：%s 着（确认后自动暂停）\n' "$MAX_CONFIRMED_MOVES"
fi
if [[ "$READ_ONLY" == "1" ]]; then
  printf '输入模式：只读（不启动 Computer Use daemon，不发送点击）\n'
elif [[ "$INPUT_DRIVER" == "applescript" ]]; then
  printf '输入模式：JXA + CoreGraphics（会激活微信并移动系统鼠标）\n'
else
  printf '输入模式：Computer Use 应用内点击；系统光标和前台隔离状态仍需实机验收\n'
fi
if [[ -n "$INITIAL_BOARD" ]]; then
  printf '恢复盘面 seed：90 格，seed 行棋方 %s；Paddi 将独立识别当前完整棋盘。\n' "$INITIAL_SIDE"
fi
printf 'Chess 页面：%s\n' "$APP_URL"
printf 'JJ Bridge：ws://127.0.0.1:%s\n' "$BRIDGE_PORT"
if [[ "$READ_ONLY" == "0" && "$INPUT_DRIVER" == "computer-use" ]]; then
  printf 'JJ Computer Use daemon：%s\n' "$CUA_DAEMON_SOCKET"
elif [[ "$READ_ONLY" == "0" && "$INPUT_DRIVER" == "applescript" ]]; then
  printf '输入驱动：osascript -l JavaScript + System Events/CoreGraphics；不会启动 Computer Use daemon。\n'
fi
printf '运行日志：%s\n' "$BRIDGE_LOG"
printf '\nChess 页面已提前打开，正在等待自动配对并完成全量棋盘同步。\n'

SYNC_READY=0
printf '正在等待 Chess 页面自动配对并完成全量棋盘同步（最长 90 秒）……\n'
for attempt in $(seq 1 180); do
  if bridge_run_has_log 'JJ_BRIDGE_SYNC_READY'; then
    SYNC_READY=1
    break
  fi
  if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
    break
  fi
  if (( attempt % 20 == 0 )); then
    if grep -Fq 'JJ_BRIDGE_PAIRED' "$BRIDGE_LOG"; then
      printf '仍在等待：浏览器已完成身份配对，正在等待服务端确认全量同步……\n'
    else
      printf '仍在等待：浏览器尚未完成 WebSocket 身份配对……\n'
    fi
  fi
  sleep 0.5
done
if [[ "$SYNC_READY" -ne 1 ]]; then
  printf '\n错误：Chess 页面未能在 90 秒内完成自动配对和棋盘同步。\n' >&2
  printf '当前阶段：' >&2
  if grep -Fq 'JJ_BRIDGE_PAIRED' "$BRIDGE_LOG"; then
    printf '已配对，但未确认服务端成功发送 session.ready。\n' >&2
  else
    printf '未完成 WebSocket 身份配对。\n' >&2
  fi
  printf '请查看以下 JJ Bridge 日志：\n' >&2
  tail -n 80 "$BRIDGE_LOG" >&2
  printf '\n服务仍保持运行，方便检查；修复问题后可运行 ./start_jj.sh stop 再重新启动。\n' >&2
  exit 1
fi
printf '\n<成功> Chess 已自动配对，JJ 棋盘全量同步完成。\n'
log_startup_stage "chess_board_sync_ready"

printf '\n视觉服务已运行（PID %s）。关闭终端或按 Ctrl-C 将停止本次启动的服务。\n\n' "$BRIDGE_PID"
tail -n +1 -f "$BRIDGE_LOG" &
LOG_VIEWER_PID=$!

# Keep the visual bridge process supervised for the lifetime of the launcher.
# The pairing grant is regenerated on restart; the existing browser page sees
# it through the same launch nonce and resumes without opening another tab.
while true; do
  if [[ -s "$NEW_GAME_REQUEST_FILE" ]]; then
    process_new_game_request
  fi
  if [[ -z "$BRIDGE_PID" ]] || kill -0 "$BRIDGE_PID" 2>/dev/null; then
    sleep 0.2
    continue
  fi
  if [[ -n "$BRIDGE_PID" ]]; then wait "$BRIDGE_PID" 2>/dev/null || true; fi
  printf '[%s] JJ_BRIDGE_SUPERVISOR detected_exit; restarting the same session endpoint.\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" >> "$BRIDGE_LOG"
  BRIDGE_PID=""
  restarted=0
  for attempt in $(seq 1 5); do
    start_bridge_process
    for _ in $(seq 1 80); do
      if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then break; fi
      if bridge_listener_is_ready "$BRIDGE_PID" && bridge_pairing_is_ready \
        && bridge_run_has_log 'JJ_VISUAL_BOARD_READY'; then
        restarted=1
        break
      fi
      sleep 0.25
    done
    if [[ "$restarted" -eq 1 ]]; then break; fi
    if [[ -n "$BRIDGE_PID" ]] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
      kill -TERM "$BRIDGE_PID" 2>/dev/null || true
      wait "$BRIDGE_PID" 2>/dev/null || true
    fi
    sleep 2
  done
  if [[ "$restarted" -eq 1 ]]; then
    printf '[%s] JJ_BRIDGE_SUPERVISOR restarted pid=%s; browser reconnect will perform a fresh full-board sync.\n' \
      "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$BRIDGE_PID" >> "$BRIDGE_LOG"
  else
    printf '[%s] JJ_BRIDGE_SUPERVISOR restart_failed; retrying after 5 seconds.\n' \
      "$(date '+%Y-%m-%dT%H:%M:%S%z')" >> "$BRIDGE_LOG"
    sleep 5
  fi
done
