import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const launcher = readFileSync(new URL('../start_jj.sh', import.meta.url), 'utf8');
const shellFunction = (name) => {
  const match = launcher.match(new RegExp('^' + name + '\\(\\) \\{\\n[\\s\\S]*?^\\}', 'm'));
  assert.ok(match, name);
  return match[0];
};

test('process ownership checks preserve Unicode paths under the Finder C locale', {skip: process.platform !== 'darwin'}, () => {
  const result = spawnSync('bash', ['-c', [
    'set -euo pipefail; export LC_ALL=C',
    shellFunction('bridge_process_command'),
    shellFunction('bridge_pid_is_running'),
    shellFunction('is_project_bridge_process'),
    shellFunction('find_project_bridge_pids'),
    shellFunction('stop_bridge_pid'),
    'tmp=$(mktemp -d); own=""; foreign=""',
    'trap \'for p in "$own" "$foreign"; do if [[ -n "$p" ]]; then kill "$p" 2>/dev/null || true; fi; done; rm -rf "$tmp"\' EXIT',
    'mkdir -p "$tmp/楚河.app" "$tmp/其他.app"',
    'BRIDGE_BIN="$tmp/楚河.app/jj-bridge"',
    'cp /bin/sleep "$BRIDGE_BIN"; cp /bin/sleep "$tmp/其他.app/jj-bridge"',
    '"$BRIDGE_BIN" 60 & own=$!',
    '"$tmp/其他.app/jj-bridge" 60 & foreign=$!',
    'for n in $(seq 1 40); do if is_project_bridge_process "$own"; then break; fi; sleep 0.05; done',
    'is_project_bridge_process "$own"',
    'if is_project_bridge_process "$foreign"; then exit 21; fi',
    'found=$(find_project_bridge_pids); grep -Fxq "$own" <<< "$found"',
    'if grep -Fxq "$foreign" <<< "$found"; then exit 22; fi',
    'if stop_bridge_pid "$foreign"; then exit 23; fi; kill -0 "$foreign"',
    'stop_bridge_pid "$own"; if bridge_pid_is_running "$own"; then exit 24; fi',
    'wait "$own" 2>/dev/null || true; own=""; kill -0 "$foreign"',
  ].join('\n')], {encoding:'utf8',timeout:20000});
  assert.equal(result.status,0,result.stderr || String(result.error ?? ''));
});

test('launcher scan excludes descendants and zombies and accepts empty results', () => {
  const result = spawnSync('bash', ['-c', [
    'set -euo pipefail',
    shellFunction('find_project_launcher_pids'),
    'ps() { printf "910001 1 S bash start_jj.sh\\n910002 %s S bash start_jj.sh\\n910003 910002 S bash start_jj.sh\\n910004 1 Z bash start_jj.sh\\n910005 1 S bash start_jj.sh\\n" "$$"; }',
    'is_project_launcher_process() { [[ "$1" == 910001 ]]; }',
    'found=$(find_project_launcher_pids); [[ "$found" == 910001 ]]',
    'is_project_launcher_process() { return 0; }',
    'found=$(find_project_launcher_pids); [[ "$found" == $\'910001\\n910005\' ]]',
    'is_project_launcher_process() { return 1; }',
    'found=$(find_project_launcher_pids); [[ -z "$found" ]]',
    'ps() { return 7; }',
    'if find_project_launcher_pids; then exit 31; fi',
  ].join('\n')], {encoding:'utf8'});
  assert.equal(result.status,0,result.stderr);
});

test('launcher discovery ignores a terminated zombie supervisor', () => {
  const result = spawnSync('bash', ['-c', [
    'set -euo pipefail',
    shellFunction('is_project_launcher_process'),
    'kill() { return 0; }',
    'ps() { printf "Z+\\n"; }',
    'lsof() { printf "n%s\\n" "$ROOT"; }',
    'ROOT=/project; if is_project_launcher_process 4242; then exit 31; fi',
  ].join('\n')], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});

test('launcher accepts consumed grant only with current-run pairing evidence', () => {
  const result = spawnSync('bash', ['-c', [
    'set -euo pipefail',
    shellFunction('bridge_run_has_log'),
    shellFunction('bridge_pairing_is_ready'),
    'BRIDGE_LOG=$(mktemp); trap \'rm -f "$BRIDGE_LOG"\' EXIT',
    'pairing_endpoint_is_ready() { return "$grant_status"; }',
    'printf "%s\\n" "JJ_BRIDGE_PAIRED" "JJ_VISUAL_BOARD_READY" > "$BRIDGE_LOG"',
    'BRIDGE_LOG_START_LINE=3',
    'grant_status=1',
    'if bridge_pairing_is_ready; then exit 10; fi',
    'if bridge_run_has_log JJ_VISUAL_BOARD_READY; then exit 11; fi',
    'grant_status=0; bridge_pairing_is_ready',
    'grant_status=1; printf "%s\\n" "JJ_BRIDGE_PAIRED" >> "$BRIDGE_LOG"',
    'bridge_pairing_is_ready',
    'if bridge_run_has_log JJ_VISUAL_BOARD_READY; then exit 12; fi',
    'printf "%s\\n" "JJ_VISUAL_BOARD_READY" >> "$BRIDGE_LOG"',
    'bridge_run_has_log JJ_VISUAL_BOARD_READY',
  ].join('\n')], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});

test('listener health check does not open a competing WebSocket connection', () => {
  assert.doesNotMatch(shellFunction('bridge_listener_is_ready'), /\bnc\b/);
  assert.match(shellFunction('bridge_listener_is_ready'), /lsof/);
});

test('new game readiness accepts the verified opening or exactly one legal red opening move', () => {
  const result = spawnSync('bash', ['-c', [
    'set -euo pipefail',
    shellFunction('new_game_board_is_ready'), shellFunction('opening_has_legal_first_move'),
    'BRIDGE_LOG=$(mktemp); trap \'rm -f "$BRIDGE_LOG"\' EXIT',
    'STANDARD_INITIAL_BOARD="rheakaehr..........c.....c.p.p.p.p.p..................P.P.P.P.P.C.....C..........RHEAKAEHR"',
    'BRIDGE_LOG_START_LINE=2',
    'printf "JJ_VISUAL_BOARD_READY gameID=old boardHash=%s:red\\n" "$STANDARD_INITIAL_BOARD" > "$BRIDGE_LOG"',
    'if new_game_board_is_ready "$STANDARD_INITIAL_BOARD:red"; then exit 1; fi',
    'printf "JJ_VISUAL_BOARD_READY gameID=new boardHash=%s:red\\n" "$STANDARD_INITIAL_BOARD" >> "$BRIDGE_LOG"',
    'new_game_board_is_ready "$STANDARD_INITIAL_BOARD:red"',
    'first="$(node --input-type=module -e \'import {initialBoard,legalMoves,applyMove,positionKey} from "./src/rules.js";const b=initialBoard();console.log(positionKey(applyMove(b,legalMoves(b,"red")[0]),"black"))\')"',
    'BRIDGE_LOG_START_LINE=3',
    'printf "JJ_VISUAL_BOARD_READY gameID=next boardHash=%s\\n" "$first" >> "$BRIDGE_LOG"',
    'new_game_board_is_ready "$STANDARD_INITIAL_BOARD:red"',
    'if new_game_board_is_ready "$STANDARD_INITIAL_BOARD:black"; then exit 2; fi',
  ].join('\n')], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});

test('startup uses one ten-second sampler including the recovery fallback', () => {
  const block = launcher.slice(launcher.indexOf('PROBE_OK=0'), launcher.indexOf('if [[ "$PROBE_OK" != "1" ]]'));
  for (const recovery of [0, 1]) {
    const result = spawnSync('bash', ['-c', [
      'set -eu', 'PROBE_LOG=$(mktemp); trap \'rm -f "$PROBE_LOG"\' EXIT',
      'PROBE_BIN=probe; PROBE_SEED_BOARD=seed; PROBE_SEED_SIDE=red; STANDARD_INITIAL_BOARD=standard; calls=0',
      'probe() { calls=$((calls+1)); [[ "$*" == "--sample-opening --initial-board seed --initial-side red"* ]] || exit 4; if [[ "$PROBE_RECOVERY_SEED_LOADED" == 1 ]]; then [[ "$*" == *"--fallback-opening standard" ]] || exit 5; fi; return 3; }',
      block, '[[ $calls == 1 && $PROBE_OK == 0 ]]',
    ].join('\n')], { encoding: 'utf8', env: { ...process.env, PROBE_RECOVERY_SEED_LOADED: String(recovery) } });
    assert.equal(result.status, 0, result.stderr);
  }
});

test('new-game preflight requests twenty seconds of opening samples', () => {
  assert.match(shellFunction('prepare_new_game_seed'), /--sample-opening --duration-seconds 20/);
});

test('automatic opening reset skips the rematch click and uses the existing seed preflight', () => {
  for (const kind of ['opening', 'result', 'transitioning']) {
    const result = spawnSync('bash', ['-c', [
      'set -eu',
      shellFunction('process_new_game_request'),
      'RUNTIME=$(mktemp -d); trap \'rm -rf "$RUNTIME"\' EXIT',
      'BRIDGE_LOG="$RUNTIME/log"; touch "$BRIDGE_LOG"; BRIDGE_PID=123; READ_ONLY=0; MAX_CONFIRMED_MOVES=0; PROBE_BIN=fake_probe',
      'take_new_game_request() { echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa|auto|12345678-1234-1234-1234-123456789abc"; }',
      'write_new_game_status() { :; }; stop_bridge_pid() { :; }; sleep() { :; }',
      'python3() { cat >/dev/null; if [[ "$KIND" == transitioning ]]; then echo result; else echo "$KIND"; fi; }',
      'fake_probe() { echo click >> "$BRIDGE_LOG"; if [[ "$KIND" == transitioning ]]; then return 4; fi; return 0; }',
      'prepare_new_game_seed() { echo seed >> "$BRIDGE_LOG"; return 1; }',
      'process_new_game_request',
      'test "$(grep -c "^seed$" "$BRIDGE_LOG")" -eq 1',
      'if [[ "$KIND" == opening ]]; then ! grep -q "^click$" "$BRIDGE_LOG"; else grep -q "^click$" "$BRIDGE_LOG"; fi',
    ].join('\n')], { encoding: 'utf8', env: { ...process.env, KIND: kind } });
    assert.equal(result.status, 0, result.stderr);
  }
});

test('desktop launch emits the original page URL without opening a browser, while web launch stays unchanged', () => {
  const block = launcher.slice(launcher.indexOf('AUTO_URL=')).match(/^if \[\[ "\$\{JJ_DESKTOP_OPEN:-0\}" == "1" \]\]; then\n[\s\S]*?^fi$/m)?.[0];
  assert.ok(block);
  for (const desktop of ['0','1']) {
    const url = 'http://localhost:8000/?jjAutoConnect=1&jjSide=auto&jjReadOnly=0&launch=fixture';
    const result = spawnSync('bash', ['-c', [
      'open() { printf "BROWSER_OPEN=%s\\n" "$1"; }',
      block,
    ].join('\n')], {encoding:'utf8',env:{...process.env,JJ_DESKTOP_OPEN:desktop,AUTO_URL:url}});
    assert.equal(result.status,0,result.stderr);
    assert.equal(result.stdout.trim(),(desktop==='1'?'CHESS_DESKTOP_URL=':'BROWSER_OPEN=')+url);
  }
});

test('desktop server handshake retains exact origin and never starts or stops a web server', () => {
  const block=launcher.slice(launcher.indexOf('# The desktop already owns'),launcher.indexOf('log_startup_stage "chess_server_ready"'));
  assert.ok(block.includes('JJ_DESKTOP_SERVER_CHECK'));
  for(const [pair,rematch,expected] of [['403','200',0],['200','200',19],['000','000',19],['403','403',19]]) {
    const result=spawnSync('bash',['-c',[
      'set -eu; JJ_DESKTOP_OPEN=1; APP_PORT=8000; LAUNCH_NONCE=fixture',
      'curl() { case "${*: -1}" in *jj-bridge-pairing*) printf "%s" "$PAIR";; *jj-bridge-rematch*) printf "%s" "$REMATCH";; *) exit 90;; esac; }',
      'fail() { echo "$*" >&2; exit 19; }',
      'find_app_listener_pids() { exit 91; }; stop_app_server_pid() { exit 92; }; nohup() { exit 93; }',
      block,
      'printf "RESULT=%s\\n" "$APP_URL"'
    ].join('\n')],{encoding:'utf8',env:{...process.env,PAIR:pair,REMATCH:rematch}});
    assert.equal(result.status,expected,result.stderr);
    if(expected===0)assert.match(result.stdout,/RESULT=http:\/\/127\.0\.0\.1:8000\//);
    else assert.match(result.stderr,/App 网页服务校验失败/);
  }
});

test('desktop permissions check is silent, checks input permissions only for AppleScript, and stops on missing permission',()=>{
  const block=launcher.slice(launcher.indexOf('# Desktop permission preflight:'),launcher.indexOf('if [[ "$JJ_SIDE" == "auto" ]]; then',launcher.indexOf('# Desktop permission preflight:')));
  assert.ok(block.includes('--check-permissions'));
  assert.doesNotMatch(block,/--request-permissions|osascript/);
  // Stub only the platform permission calls. Do not access a real JJ window.
  const mocked=block;
  for(const [readOnly,driver,desktop,missing,expected] of [
    ['0','applescript','1','none',0],
    ['1','applescript','1','none',0],
    ['0','computer-use','1','none',0],
    ['0','applescript','0','none',0],
    ['0','applescript','1','screen',19],
    ['0','applescript','1','ax',19],
    ['0','applescript','1','automation',19],
    ['0','applescript','1','unknown',19]
  ]){
    const r=spawnSync('bash',['-c',[
      'set -eu; PROBE_BIN=fake_probe; JJ_DESKTOP_OPEN="$DESKTOP"; READ_ONLY="$READ"; INPUT_DRIVER="$DRIVER"',
      'fake_probe() { if [[ "$READ" == 0 && "$DRIVER" == applescript ]]; then [[ "$*" == "--check-permissions --require-accessibility --require-automation" ]] || return 89; else [[ "$*" == "--check-permissions" ]] || return 89; fi; case "$MISSING" in screen) echo screen_capture_permission_missing; return 2;; ax) echo accessibility_permission_missing; return 2;; automation) echo automation_permission_missing; return 2;; unknown) echo automation_status_unavailable; return 3;; esac; echo JJ_PROBE_PERMISSIONS_OK; }',
      'fail() { echo "$*" >&2; exit 19; }; log_startup_stage() { echo "$1"; }',
      // Validate the permission probe arguments and fail closed.
      mocked,
      'echo CONTINUE'
    ].join('\n')],{encoding:'utf8',env:{...process.env,READ:readOnly,DRIVER:driver,DESKTOP:desktop,MISSING:missing}});
    assert.equal(r.status,expected,r.stderr);
    if(expected===0)assert.match(r.stdout,/CONTINUE/);
    else {
      assert.doesNotMatch(r.stdout,/CONTINUE/);
      if(missing==='unknown'){assert.match(r.stderr,/不代表未授权/);assert.doesNotMatch(r.stderr,/JJ_PERMISSION_AUTOMATION/);}
      else assert.match(r.stderr,new RegExp('JJ_PERMISSION_'+({screen:'SCREEN',ax:'ACCESSIBILITY',automation:'AUTOMATION'}[missing])));
    }
  }
});

test('packaged launcher uses prebuilt resources without requiring or calling developer tools', () => {
  const commands=launcher.slice(launcher.indexOf('required_commands=('),launcher.indexOf('chmod 700 "$RUNTIME"',launcher.indexOf('required_commands=(')));
  const build=launcher.slice(launcher.indexOf('if [[ "$PACKAGED" == "1" ]]; then'),launcher.indexOf('[[ -x "$BRIDGE_BIN" ]] || fail'));
  for (const packaged of ['1','0']) {
    const result=spawnSync('bash',['-c',[
      'set -eu; ROOT=/not-a-development-project; PACKAGED="$MODE"',
      'fail() { echo "$*" >&2; exit 19; }',
      'command() { if [[ "$MODE" == 1 && ( "$2" == swift || "$2" == python3.12 ) ]]; then return 1; fi; return 0; }',
      'log_startup_stage() { echo "$1"; }; python3() { [[ "$1" == */prepare-jj-release.py ]] || return 89; echo SWIFT_BUILD; }',
      commands,
      build.replace('"$ROOT/scripts/build-paddi-recognizer.sh"','echo PADDI_BUILD'),
      'echo COMPLETE'
    ].join('\n')],{encoding:'utf8',env:{...process.env,MODE:packaged}});
    assert.equal(result.status,0,result.stderr);
    assert.match(result.stdout,/COMPLETE/);
    if(packaged==='1')assert.doesNotMatch(result.stdout,/SWIFT_BUILD|PADDI_BUILD/);
    else assert.match(result.stdout,/PADDI_BUILD[\s\S]*SWIFT_BUILD/);
  }
});
