import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';

const read = (path) => readFile(new URL(path, import.meta.url), 'utf8');

test('play sidebar places the engine above history with settings between them', async () => {
  const [html, app] = await Promise.all([read('../index.html'), read('../src/app.js')]);
  assert.ok(html.indexOf('class="panel setup-panel"') < html.indexOf('class="panel history-panel"'));
  assert.equal((html.match(/class="panel history-panel"/g) ?? []).length, 1);
  assert.match(app, /\.game-sidebar'\)\.prepend\(panel\)/);
});

test('study library shows loading before an empty state', async () => {
  const [html, app, serviceWorker] = await Promise.all([
    read('../index.html'),
    read('../src/app.js'),
    read('../src/service-worker.js'),
  ]);
  assert.match(html, /id="library-loading"[^>]*>.*正在加载棋谱/);
  assert.match(app, /recordsLoading: true/);
  assert.match(app, /#library-loading'\)\.hidden = !loading/);
  assert.match(serviceWorker, /CACHE_NAME = 'chuhe-shell-v162'/);
});

test('play view removes the standalone advice action while keeping Pikafish status output', async () => {
  const html = await read('../index.html');
  const app = await read('../src/app.js');
  assert.doesNotMatch(html, /suggest-button|局势建议/);
  assert.match(html, /id="engine-strength"/);
  assert.match(app, /id="pikafish-status"/);
  assert.doesNotMatch(app, /requestAdvice|suggest-button/);
});

test('new games default to user versus AI unless a saved game has a mode', async () => {
  const [html, app] = await Promise.all([read('../index.html'), read('../src/app.js')]);
  assert.match(app, /<option value="ai" selected>用户 vs AI<\/option>/);
  assert.match(app, /savedGame\.mode \?\? 'ai'/);
});

test('play board header omits score and WDL while the engine retains WDL output', async () => {
  const [html, app, engine] = await Promise.all([read('../index.html'), read('../src/app.js'), read('../engine/pikafish/engine.js')]);
  assert.doesNotMatch(html, /id="red-evaluation"/);
  assert.doesNotMatch(app, /formatRedEvaluation/);
  assert.match(engine, /setoption name UCI_ShowWDL value true/);
});

test('study replay draws the current move with the shared analysis arrow renderer', async () => {
  const app = await read('../src/app.js');
  assert.match(app, /const arrows = previous \? \[\{ \.\.\.previous, side: previousSide \}\] : \[\]/);
  assert.match(app, /renderBoard\(\$\('#study-board'\).*previous, new Map\(\), arrows\)/);
});


test('red analysis arrow has strong contrast on the wooden board', async () => {
  const css = await read('../styles.css');
  const app = await read('../src/app.js');
  assert.match(css, /analysis-arrow[^}]*--arrow-color:#f02b22/);
  assert.match(css, /analysis-arrow \.arrow-visible[^}]*stroke-width:6/);
  assert.match(css, /analysis-arrow \.arrow-visible[^}]*drop-shadow\(0 0 2px #fff\)/);
  assert.equal((app.match(/markerWidth="16" markerHeight="16"/g) ?? []).length, 2);
});

test('threat and selection rings animate while last-move markers stay static', async () => {
  const css = await read('../styles.css');
  const app = await read('../src/app.js');
  assert.match(css, /\.threat-ring,\.selected-piece-ring\{[^}]*animation:chess-ring-spin 16\.8s linear infinite/);
  assert.match(css, /\.last-move-origin-ring,\.last-move-origin,\.last-move-destination\{[^}]*animation:none/);
  assert.match(css, /@keyframes chess-ring-spin\{to\{transform:rotate\(360deg\)\}\}/);
  assert.match(css, /@media\(prefers-reduced-motion:reduce\)[^{]*\{[^}]*animation:none/);
  assert.match(css, /\.threat-ring\.exposed\{animation:none\}/);
  assert.match(app, /class: 'selected-piece-ring'/);
});

test('play view exposes the local JJ bridge without bypassing board validation', async () => {
  const app = await read('../src/app.js');
  const serviceWorker = await read('../src/service-worker.js');
  assert.match(app, /import \{ JJBridgeClient \} from '\.\/jj-bridge-client\.js\?v=6'/);
  assert.match(app, /panel\.id = 'jj-bridge-panel'/);
  assert.match(app, /client\.on\('snapshot', \(\{ snapshot, mapping \}\)/);
  assert.match(app, /client\.on\('ready', \(\{ snapshot, mapping \}\)/);
  assert.match(app, /createJJSessionRecord\(\{ history: state\.history, mapping: jjMapping, result, title \}\)/);
  assert.match(app, /state\.jjGameAdapter\?\.ready \? state\.jjGameAdapter\.mapping : null/);
  assert.match(app, /正在读取 JJ 当前完整棋盘/);
  assert.match(app, /fetch\(pairingUrl, \{ cache: 'no-store' \}\)/);
  assert.match(app, /await discoverJJBridgePairing\(\)/);
  assert.match(app, /配对令牌由本机服务安全提供，无需手动输入/);
  assert.doesNotMatch(app, /jj-bridge-token/);
  assert.match(app, /localStorage\.setItem\(JJ_BRIDGE_RESUME_KEY/);
  assert.match(app, /navigator\.locks\.request\('chuhe-jj-bridge-owner-v1'/);
  assert.match(app, /new JJBridgeClient\(\{\s*resumeState: \(\(\) => \{/);
  assert.match(serviceWorker, /src\/jj-bridge-client\.js\?v=6/);
  assert.match(serviceWorker, /CACHE_NAME = 'chuhe-shell-v162'/);
  assert.match(app, /let jjBridgeConnectPromise = null/);
  assert.match(app, /if \(jjBridgeConnectPromise\) return jjBridgeConnectPromise/);
  assert.match(app, /function ensureJJBridgeControlChannel\(\)/);
  assert.match(app, /function bindEvents\(\) \{[\s\S]*ensureJJBridgeControlChannel\(\)/);
  assert.doesNotMatch(app, /function announceJJLaunchTakeover\(\) \{\s*if \(typeof BroadcastChannel !== 'function' \|\| !jjLaunchNonce\) return/);
  assert.match(serviceWorker, /\.\/src\/jj-session-record\.js/);
});

test('AI research and play is the default view and launcher startup auto-pairs JJ', async () => {
  const [html, app, launcher] = await Promise.all([
    read('../index.html'),
    read('../src/app.js'),
    read('../start_jj.sh'),
  ]);
  assert.match(html, /class="nav-button active" data-view="play"/);
  assert.match(html, /id="play-view" class="view active"/);
  assert.match(app, /view: 'play'/);
  assert.match(app, /autoConnectJJBridgeFromStartup/);
  assert.match(app, /jjAutoConnect/);
  assert.match(app, /\$\('#side-select'\)\.value = jjSide === 'red' \? 'black' : 'red'/);
  assert.match(app, /state\.playFlipped = jjSide === 'black'/);
  assert.match(app, /音效；请在 Chess 页面点击一次/);
  assert.match(app, /lockOptions\.steal = true/);
  assert.match(app, /announceJJLaunchTakeover\(\)/);
  assert.match(app, /chuhe-jj-bridge-control-v1/);
  assert.match(app, /if \(jjLaunchNonce && loadJJBridgeResumeState\(\)\?\.launchNonce !== jjLaunchNonce\) clearJJBridgeResumeState\(\)/);
  assert.match(app, /Apply the JJ-side mapping before waiting for the browser lock/);
  assert.ok(app.indexOf("state.playFlipped = jjSide === 'black'") < app.indexOf('while (jjAutoReconnectEnabled && !jjBridgeTabLockHeld)'));
  assert.match(app, /state\.board = initialBoard\(\);[\s\S]*state\.history = \[\]/);
  assert.match(app, /attempt < 45/);
  assert.match(app, /const retryDelay = Math\.min\(500 \* \(2 \*\* Math\.min\(attempt, 2\)\), 2000\)/);
  assert.match(app, /client\.state === 'ready'/);
  assert.match(launcher, /jjAutoConnect=1&jjSide=\$\{JJ_SIDE\}/);
  assert.match(launcher, /PAGE_BASE_URL="\$\{APP_URL\/127\.0\.0\.1\/localhost\}"/);
  assert.match(launcher, /nohup "\$BRIDGE_BIN"/);
  assert.match(launcher, /pairing_endpoint_is_ready\(\)/);
  assert.match(launcher, /data\.get\("available"\) is True/);
  assert.match(launcher, /lsof -nP -iTCP:"\$candidate_port" -sTCP:LISTEN -t/);
  assert.match(launcher, /bridge_listener_is_ready "\$BRIDGE_PID"/);
  assert.match(launcher, /WebSocket 已监听 ws:\/\/127\.0\.0\.1:/);
  assert.match(launcher, /不会把别的进程占用的端口误判成启动成功/);
  assert.doesNotMatch(launcher, /2>&1 \+\s+&&/);
  assert.match(launcher, /JJ_VISUAL_BOARD_READY/);
  assert.match(launcher, /JJ_BRIDGE_SYNC_READY/);
  assert.match(launcher, /JJ_ENABLE_PADDI_VISUAL/);
  assert.match(launcher, /JJ_SIDE="\$\{1:-\$\{JJ_SIDE:-auto\}\}"/);
  assert.match(launcher, /jj-visual-probe/);
  assert.match(launcher, /JJ_PROBE_PREFLIGHT_OK/);
  assert.ok(launcher.includes('STANDARD_INITIAL_BOARD="rheakaehr..........c.....c.p.p.p.p.p..................P.P.P.P.P.C.....C..........RHEAKAEHR"'));
  assert.match(launcher, /PROBE_ARGS=\(--sample-opening --initial-board "\$PROBE_SEED_BOARD" --initial-side "\$PROBE_SEED_SIDE"\)/);
  assert.match(launcher, /JJ_PROBE_CONFIRMED/);
  assert.match(launcher, /hash=\(\\S\+\)\$/);
  assert.match(launcher, /INITIAL_SIDE="\$\{confirmed_tail%%\|\*\}"/);
  assert.match(launcher, /if \[\[ "\$JJ_SIDE" != "\$inferred_side" \]\]/);
  assert.match(launcher, /JJ_SIDE_MISMATCH configured=%s detected=%s/);
  assert.match(launcher, /Paddi 无法从恢复基准唯一确认 JJ 当前盘面/);
  assert.match(launcher, /PROBE_RECOVERY_SEED_LOADED/);
  assert.match(launcher, /--fallback-opening "\$STANDARD_INITIAL_BOARD"/);
  assert.match(launcher, /自动识别结果/);
  assert.match(launcher, /执方必须是 auto、red 或 black/);
  assert.match(launcher, /MAX_CONFIRMED_MOVES="\$\{JJ_MAX_CONFIRMED_MOVES:-0\}"/);
  assert.match(launcher, /默认持续对弈，直到将死或规则判和/);
  assert.match(launcher, /LAST_BRIDGE_PORT_FILE="\$RUNTIME\/jj-last-bridge-port"/);
  assert.match(launcher, /旧 Chess 标签页误连新会话/);
  assert.match(launcher, /JJ_MAX_CONFIRMED_MOVES 必须是 0–100000 的整数；默认 0/);
  assert.match(launcher, /chuhe-shell-v153|jj-loop-18/);
  assert.match(launcher, /if \[\[ "\$READ_ONLY" == "0" && "\$INPUT_DRIVER" == "computer-use" \]\]; then[\s\S]*nohup node "\$CUA_DAEMON_SCRIPT"/);
  assert.match(launcher, /START_LOCK_DIR="\$RUNTIME\/jj-start\.lock"/);
  assert.match(launcher, /JJ 联动已经由 PID/);
  assert.match(launcher, /JJ_BRIDGE_SUPERVISOR detected_exit/);
  assert.match(launcher, /start_bridge_process\(\)/);
  assert.match(launcher, /RECOVERY_SNAPSHOT_FILE="\$RUNTIME\/jj-bridge-last-snapshot\.json"/);
  assert.match(launcher, /recovery_seed_loaded/);
  assert.match(launcher, /--initial-board "\$recovered_board" --initial-side "\$recovered_side"/);
  assert.match(launcher, /trap 'cleanup 129' HUP/);
  assert.match(launcher, /INPUT_DRIVER="\$\{JJ_INPUT_DRIVER:-applescript\}"/);
  assert.match(launcher, /JJ_INPUT_DRIVER.*applescript/);
  assert.match(app, /function positionKey\(board, side\) \{ return `\$\{board\.map\(\(piece\) => piece \?\? '\.'\)\.join\(''\)\}:\$\{side\}`; \}/);
  assert.match(launcher, /JJ_COMPUTER_USE_DAEMON_SOCKET/);
  assert.match(launcher, /只读（不启动 Computer Use daemon，不发送点击）/);
  assert.doesNotMatch(launcher, /JJ_ENABLE_LEGACY_VISUAL/);
  assert.match(launcher, /PaddiChess ONNX 视觉链路已接入/);
  assert.match(app, /联动连接中断，正在恢复已配对会话/);
  assert.match(app, /此前已配对并完成棋盘同步/);
  assert.match(app, /配对尚未完成，正在重试/);
  assert.match(app, /function scheduleJJBridgeReconnect\(\)/);
  assert.match(app, /const delay = Math\.min\(250 \* \(2 \*\* Math\.min\(jjReconnectAttempts, 4\)\), 3000\)/);
  assert.match(app, /jjAutoConnectRequested && !state\.jjGameAdapter\?\.ready/);
  assert.match(app, /jjAutoReconnectEnabled/);
  assert.match(app, /client\.pause\(`adapter-fault:\$\{error\.message\}`\)/);
  assert.doesNotMatch(app, /client\.disconnect\('adapter-fault'\)/);
  assert.match(app, /保留 WebSocket，避免反复断开和重连/);
});

test('JJ new-game control requests a validated in-place Bridge restart', async () => {
  const [app, launcher, server, html, serviceWorker, css] = await Promise.all([
    read('../src/app.js'),
    read('../start_jj.sh'),
    read('../scripts/app_server.py'),
    read('../index.html'),
    read('../src/service-worker.js'),
    read('../styles.css'),
  ]);
  assert.match(app, /data-jj-new-game-side="red">红方/);
  assert.match(app, /data-jj-new-game-side="black">黑方/);
  assert.doesNotMatch(app, /id="jj-new-game-hint"/);
  assert.doesNotMatch(app, /<select[^>]*id="jj-new-game-side"/);
  assert.doesNotMatch(app, /jj-new-game-button/);
  assert.match(app, /function applyJJNewGameSide\(side\)/);
  assert.match(app, /async function startJJNewGame\(side, rematchGameID = null\)/);
  assert.match(app, /api\/jj-bridge-new-game\?nonce=/);
  assert.match(app, /api\/jj-bridge-new-game-status\?nonce=/);
  assert.match(app, /state\.playFlipped = side === 'black'/);
  assert.match(app, /state\.jjBridge\?\.disconnect\('superseded-by-new-game'\)/);
  assert.match(app, /button\.addEventListener\('click', \(\) => \{ void startJJNewGame\(button\.dataset\.jjNewGameSide\); \}\)/);
  assert.match(css, /\.jj-new-game-actions\{display:grid;grid-template-columns:repeat\(3,minmax\(0,1fr\)\)/);
  assert.match(css, /\.jj-new-game-actions \.secondary-button\{min-height:42px/);
  assert.match(launcher, /PADDI_VISUAL_ENABLED="\$\{JJ_ENABLE_PADDI_VISUAL:-1\}"/);
  assert.match(launcher, /NEW_GAME_REQUEST_FILE="\$RUNTIME\/jj-new-game-request\.json"/);
  assert.match(launcher, /prepare_new_game_seed\(\)/);
  assert.match(launcher, /JJ_NEW_GAME_READY request=/);
  assert.match(launcher, /process_new_game_request/);
  assert.match(server, /api\/jj-bridge-new-game/);
  assert.match(server, /api\/jj-bridge-new-game-status/);
  assert.match(server, /launch_nonce_is_valid\(request\.query\)/);
  assert.match(server, /side must be red or black/);
  assert.match(html, /app\.js\?v=ui-analysis-row-2/);
  assert.match(serviceWorker, /src\/app\.js\?v=ui-analysis-row-2/);
});

test('JJ launcher stop recovers an orphaned bridge from its listening port', async () => {
  const launcher = await read('../start_jj.sh');
  assert.match(launcher, /find_bridge_listener_pids\(\)/);
  assert.match(launcher, /lsof -nP -t -iTCP:"\$candidate_port" -sTCP:LISTEN/);
  assert.match(launcher, /is_project_bridge_process/);
  assert.match(launcher, /LAUNCHER_PID_FILE="\$RUNTIME\/jj-start\.pid"/);
  assert.match(launcher, /find_project_launcher_pids\(\)/);
  assert.match(launcher, /is_project_launcher_process\(\)/);
  assert.match(launcher, /find_project_bridge_pids\(\)/);
  assert.match(launcher, /检测到本项目遗留 JJ Bridge PID/);
  assert.match(launcher, /Stop the owning supervisor first/);
  assert.match(launcher, /端口 %s 在 JJ 只读预检期间被占用/);
  assert.match(launcher, /kill -TERM/);
  assert.match(launcher, /其他应用的端口监听保持不变/);
  assert.match(launcher, /mkfifo "\$BRIDGE_FIFO"/);
  assert.match(launcher, /nohup "\$BRIDGE_BIN"[\s\S]*?> "\$BRIDGE_FIFO"/);
  assert.match(launcher, /BRIDGE_PID=\$!/);
});

test('JJ execution reuses the rules-checked playMove path and locks manual controls', async () => {
  const app = await read('../src/app.js');
  const serviceWorker = await read('../src/service-worker.js');
  assert.match(app, /import \{ JJGameAdapter \} from '\.\/jj-game-adapter\.js\?v=7'/);
  assert.match(app, /async function playMove\(move, \{ origin = 'user', deferAi = false \} = \{\}\)/);
  assert.match(app, /state\.jjGameAdapter\?\.onLocalMove\(\{ move, mover, beforeHash, afterHash, origin \}\)/);
  assert.match(app, /applyExternalMove: async \(move\) => playMove\(move, \{ origin: 'jj', deferAi: true \}\)/);
  assert.match(app, /if \(state\.jjGameAdapter\?\.ready\) return/);
  assert.match(app, /playMove\(move, \{ origin: 'ai' \}\)/);
  assert.match(serviceWorker, /src\/jj-game-adapter\.js\?v=7/);
});

test('JJ pause button remains on the same row and never disconnects the bridge', async () => {
  const [app, css, launcher] = await Promise.all([read('../src/app.js'), read('../styles.css'), read('../start_jj.sh')]);
  assert.match(app, /data-jj-new-game-side="black">黑方<\/button><button id="jj-auto-pause"/);
  assert.match(css, /\.jj-new-game-actions\{display:grid;grid-template-columns:repeat\(3,/);
  const toggle = app.slice(app.indexOf('function toggleJJAutoPause()'), app.indexOf('function installJJBridgePanel()'));
  assert.match(toggle, /adapter.pauseAutoPlay\(\)/);
  assert.match(toggle, /cancelJJAutoSearch\(\)/);
  assert.match(app, /sendBusiness\('jj.recheck', \{ gameID \}\)/);
  assert.match(app, /check.gameID === snapshot.gameID/);
  assert.doesNotMatch(toggle, /disconnect|client\.pause|stop_jj|start_jj/);
  assert.match(app, /generation !== jjAiGeneration/);
  assert.match(app, /state.jjGameAdapter.autoPaused/);
  assert.ok(launcher.indexOf('AUTO_URL=') < launcher.indexOf('scripts/prepare-jj-release.py'));
  assert.match(app, /if \(jjAutoConnectRequested\) void startPikafish/);
  assert.match(app, /jjNewGameRunning \|\| jjEngineStarting/);
});

test('Pikafish search defaults to 16 and stays editable during an in-flight move without restarting it', async () => {
  const app = await read('../src/app.js');
  assert.match(app, /<option value="16" selected>中速 · 16 层<\/option>/);
  assert.match(app, /getPikafishSearchConfig\(\$\('#pikafish-depth'\)\?\.value \?\? '16'\)/);
  const select = {disabled:true, value:'16'};
  const state = {aiBusy:true, pikafish:{ready:true}};
  let analysisCalls = 0, renderCalls = 0, listener;
  select.addEventListener = (_event,fn) => {listener=fn;};
  const context = vm.createContext({state, $:()=>select, renderPlayBoard:()=>{renderCalls++;}, requestPikafishAnalysis:()=>{analysisCalls++;}});
  const enable = app.match(/\$\('#pikafish-depth'\)\.disabled = [^;]+;/)[0];
  const bind = app.match(/\$\('#pikafish-depth'\)\.addEventListener\('change', [^\n]+/)[0];
  vm.runInContext(enable,context);
  assert.equal(select.disabled,false);
  vm.runInContext(bind,context);
  select.value='30';listener();
  assert.equal(analysisCalls,0);
  assert.equal(renderCalls,1);
  state.aiBusy=false;select.value='time:5000';listener();
  assert.equal(analysisCalls,1);
  assert.match(app,/searchConfig \?\?= getPikafishSearchConfig\(\$\('#pikafish-depth'\)\.value\)/);
});

test('Continue waits for the same game to be read before resuming automatic play', async () => {
  const app = await read('../src/app.js');
  const listeners = new Map();
  const calls = [];
  const adapter = {
    ready: true, lastSnapshot: { gameID: 'current', observedAt: 100 },
    pauseAutoPlay: () => calls.push('pause'),
    onSnapshot: async ({ snapshot }) => calls.push(snapshot.boardHash),
    resumeAutoPlay: () => { calls.push('resume'); return true; },
  };
  const ctx = vm.createContext({
    state: {
      jjGameAdapter: adapter,
      jjBridge: { state: 'ready', sendBusiness: (type, payload) => calls.push([type, payload.gameID]) },
    },
    client: { on: (type, listener) => listeners.set(type, listener) },
    setTimeout: () => 1, clearTimeout() {}, cancelJJAutoSearch() {}, renderJJAutoPause() {},
    renderJJBridgeStatus() {}, jjNewGameRunning: false, jjRecheck: null, bridgeEverReady: true,
  });
  vm.runInContext(app.slice(app.indexOf('function finishJJRecheck()'), app.indexOf('function renderJJAutoPause()')), ctx);
  vm.runInContext(app.slice(app.indexOf("  client.on('recheck-status'"), app.indexOf("  client.on('move-accepted'")), ctx);
  ctx.continueJJGame();
  ctx.continueJJGame();
  assert.deepEqual(calls, ['pause', ['jj.recheck', 'current']]);
  listeners.get('recheck-status')({ gameID: 'current', reason: 'checking' });
  listeners.get('snapshot')({ snapshot: { gameID: 'current', boardHash: 'after-capture:red', observedAt: 101 }, mapping: {} });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(calls, ['pause', ['jj.recheck', 'current'], 'after-capture:red', 'resume']);
});


test('JJ Continue is in the board controls and directly follows Start on macOS', async () => {
  const [html, app, controls] = await Promise.all([read('../index.html'), read('../src/app.js'), read('../macos/desktop/controls.cjs')]);
  assert.match(html, /class="play-actions"[^>]*>[^\n]*id="jj-continue"[^>]*>继续</);
  assert.doesNotMatch(app, /id="jj-continue"/);
  assert.match(controls, /restart\.after\(start, resume, stop\)/);
});

test('Pikafish displays analysis results without the red-side heading or empty space', async () => {
  const [app, css] = await Promise.all([read('../src/app.js'), read('../styles.css')]);
  const render = app.slice(app.indexOf('function renderEngineLines()'), app.indexOf('function getPikafishSearchConfig('));
  assert.doesNotMatch(render, /engine-side-heading|行棋时自动分析/);
  assert.match(render, /if \(!analysis\) return;/);
  assert.match(render, /engineCandidateMoves\(analysis\.lines/);
  assert.match(css, /\.engine-lines:empty\{display:none\}/);
});
