import { BLACK, RED, applyMove, fileOf, fromICCS, gameStatus, initialBoard, isInCheck, kindOf, legalMoves, otherSide, pieceThreatStatus, rankOf, sameMove, sideOf, toICCS, validateAndReplay } from './rules.js';
import { chooseLocalMoveAsync, requestSuggestion } from './ai.js';
import { loadSettings, recordRepository, saveSettings } from './storage.js';
import { chineseNotation } from './notation.js';
import { adjudicateRepetition } from './repetition.js';
import { playCaptureSpeech, playCheckSound, playMoveSound, playTacticSpeech } from './audio.js?v=wood-hammer-2';
import { convertTextToRecord, extractText, findExistingImportedRecord, importXqfFolderFiles, MAX_IMPORT_SIZE, normalizeLegacyImportedRecord } from './importer.js';
import { parseXqf, xqfMovesAsText } from './xqf.js';
import { cblMovesAsText, parseCbl } from './cbl.js';
import { engineMoveToICCS, getPikafishResourceConfig, PikafishEngine } from '../engine/pikafish/engine.js?v=verified-upgrade-1';
import { checkMobileAppUpdate } from './mobile-updater.js?v=1';
import { setupPwaInstall } from './pwa.js?v=1';
import { JJBridgeClient } from './jj-bridge-client.js?v=6';
import { JJGameAdapter } from './jj-game-adapter.js?v=7';
import { createJJSessionRecord } from './jj-session-record.js';

const categories = ['古谱', '现代对局', '开局', '中局', '残局'];
const sourceCategoryRoots = {
  古谱: ['古谱'],
  现代对局: ['对局', '全局'],
  开局: ['布局'],
  中局: ['中局'],
  残局: ['残局排局'],
};
const labels = { K: '帥', A: '仕', E: '相', R: '車', H: '馬', C: '炮', P: '兵', k: '將', a: '士', e: '象', r: '車', h: '馬', c: '炮', p: '卒' };
const names = { red: '红方', black: '黑方' };
const JJ_BRIDGE_RESUME_KEY = 'chuhe.jj-bridge.resume.v1';
const $ = (selector) => document.querySelector(selector);
let jjBridgePairingToken = '';
let jjBridgeConnectPromise = null;
let jjNewGameRunning = false;
let jjRecheck = null;
let jjRematchCheckRunning = false;
let jjAiGeneration = 0;
let jjAiController = null;
let jjAutoConnectRunning = false;
let jjAutoReconnectEnabled = false;
let jjReconnectTimer = null;
let jjReconnectAttempts = 0;
let jjLastAdapterFault = '';
let jjBridgeTabLockHeld = false;
let jjBridgeTabLockPromise = null;
let jjBridgeTabLockRelease = null;
let jjBridgeLockWaitTimer = null;
let jjBridgeControlChannel = null;
const startupParamsForBridge = new URLSearchParams(location.search);
const jjLaunchNonce = startupParamsForBridge.get('launch') ?? '';
const jjReadOnlyMode = startupParamsForBridge.get('jjReadOnly') === '1';
const jjAutoConnectRequested = startupParamsForBridge.get('jjAutoConnect') === '1';
let jjEngineStarting = jjAutoConnectRequested;
const state = {
  view: 'play', records: [], builtinRecords: [], recordsLoading: true, currentRecord: null, studyPly: 0, studyFlipped: false, selectedCategory: '', selectedSourcePath: [], query: '', timer: null,
  expandedRecordGroups: new Set(), board: initialBoard(), side: RED, history: [], playFlipped: false, gameOver: false, adjudication: null, settings: {}, aiBusy: false,
  pikafish: null, engineAnalyses: { red: null, black: null }, engineAnalysisTask: null, engineAnalysisTarget: null,
  aiVsAiRunning: false, aiMoveTimer: null, repetitionPending: null,
  jjBridge: null, jjBridgeSnapshot: null, jjBridgeMapping: null, jjGameAdapter: null,
};
let moveAudio;
let audioUnlockHintShown = false;
let checkmateAnimationTimer;
let engineDownloadBannerTimer;
let engineDownloadHideTimer;
let engineDownloadDismissed = false;
let engineDownloadNoticeShown = false;
let engineProgressLastPaint = 0;
const engineDownloadProgress = new Map();

function beginEngineDownloadNotice() {
  clearTimeout(engineDownloadBannerTimer);
  clearTimeout(engineDownloadHideTimer);
  engineDownloadDismissed = false;
  engineDownloadNoticeShown = false;
  engineProgressLastPaint = 0;
  engineDownloadProgress.clear();
  const banner = $('#engine-download-banner');
  const title = $('#engine-download-title');
  const message = $('#engine-download-message');
  const stage = $('#engine-download-stage');
  const track = $('#engine-download-track');
  const fill = $('#engine-download-fill');
  if (!banner || !title || !message || !stage || !track || !fill) return;
  banner.dataset.state = 'loading';
  title.textContent = '正在准备 Pikafish 引擎';
  message.textContent = '首次运行需要下载引擎程序和棋力网络，请保持页面打开。棋谱学习仍可继续使用。';
  stage.textContent = '正在连接更新源…';
  track.removeAttribute('aria-valuenow');
  track.setAttribute('aria-valuetext', '正在准备');
  fill.style.width = '';
  fill.classList.add('indeterminate');
  banner.hidden = true;
  engineDownloadBannerTimer = setTimeout(() => {
    engineDownloadBannerTimer = null;
    if (!engineDownloadDismissed) banner.hidden = false;
  }, 350);
}

function showEngineDownloadNotice() {
  if (engineDownloadDismissed) return;
  clearTimeout(engineDownloadBannerTimer);
  const banner = $('#engine-download-banner');
  if (banner) {
    engineDownloadNoticeShown = true;
    banner.hidden = false;
  }
}

function updateEngineDownloadNotice(update) {
  const stage = $('#engine-download-stage');
  const track = $('#engine-download-track');
  const fill = $('#engine-download-fill');
  if (!stage || !track || !fill) return;
  if (update.type === 'status') {
    stage.textContent = update.text;
    if (!engineDownloadBannerTimer) showEngineDownloadNotice();
    return;
  }
  if (update.type !== 'progress') return;
  engineDownloadProgress.set(update.asset, { loaded: update.loaded, total: update.total });
  const now = performance.now();
  if (now - engineProgressLastPaint < 300 && (!update.total || update.loaded < update.total)) return;
  engineProgressLastPaint = now;
  const names = { js: '引擎程序', wasm: 'WebAssembly 文件', nnue: '棋力网络' };
  const name = names[update.asset] ?? '引擎资源';
  const loaded = (update.loaded / 1048576).toFixed(1);
  const total = update.total ? (update.total / 1048576).toFixed(1) : null;
  const percent = update.total ? Math.min(100, Math.round(update.loaded / update.total * 100)) : null;
  const entries = [...engineDownloadProgress.entries()].map(([asset, progress]) => {
    const assetName = names[asset] ?? '引擎资源';
    const received = (progress.loaded / 1048576).toFixed(1);
    return progress.total
      ? `${assetName} ${received}/${(progress.total / 1048576).toFixed(1)} MiB（${Math.min(100, Math.round(progress.loaded / progress.total * 100))}%）`
      : `${assetName} 已接收 ${received} MiB`;
  });
  stage.textContent = entries.join(' · ');
  if (percent === null) {
    track.removeAttribute('aria-valuenow');
    track.setAttribute('aria-valuetext', `正在下载${name}，已接收 ${loaded} MiB`);
    fill.classList.add('indeterminate');
    fill.style.width = '';
  } else {
    track.setAttribute('aria-valuenow', String(percent));
    track.setAttribute('aria-valuetext', `${name} ${percent}%`);
    fill.classList.remove('indeterminate');
    fill.style.width = `${percent}%`;
  }
  showEngineDownloadNotice();
}

function finishEngineDownloadNotice(error = null) {
  clearTimeout(engineDownloadBannerTimer);
  clearTimeout(engineDownloadHideTimer);
  const banner = $('#engine-download-banner');
  if (!banner) return;
  if (error) {
    banner.dataset.state = 'error';
    $('#engine-download-title').textContent = 'Pikafish 暂时无法完成启动';
    $('#engine-download-message').textContent = `${error.message}。你可以继续浏览棋谱，稍后在 Pikafish 面板中重试。`;
    $('#engine-download-stage').textContent = '下载或初始化失败';
    const fill = $('#engine-download-fill');
    fill.classList.remove('indeterminate');
    fill.style.width = '0';
    $('#engine-download-track').removeAttribute('aria-valuenow');
    $('#engine-download-track').setAttribute('aria-valuetext', '下载失败');
    showEngineDownloadNotice();
    return;
  }
  if (engineDownloadDismissed || !engineDownloadNoticeShown) {
    banner.hidden = true;
    return;
  }
  banner.dataset.state = 'ready';
  $('#engine-download-title').textContent = 'Pikafish 引擎已准备完成';
  $('#engine-download-message').textContent = '资源已下载并通过校验，可以开始使用。';
  $('#engine-download-stage').textContent = '准备完成';
  $('#engine-download-track').setAttribute('aria-valuenow', '100');
  $('#engine-download-track').setAttribute('aria-valuetext', '准备完成');
  const fill = $('#engine-download-fill');
  fill.classList.remove('indeterminate');
  fill.style.width = '100%';
  showEngineDownloadNotice();
  engineDownloadHideTimer = setTimeout(() => { banner.hidden = true; }, 1800);
}

function hideCheckmateAnimation() {
  clearTimeout(checkmateAnimationTimer);
  checkmateAnimationTimer = null;
  const overlay = $('#checkmate-overlay');
  if (overlay) overlay.hidden = true;
}

function showCheckmateAnimation(winner) {
  if (winner !== RED && winner !== BLACK) return;
  const overlay = $('#checkmate-overlay');
  $('#checkmate-winner').textContent = `${names[winner]}获胜`;
  overlay.dataset.winner = winner;
  overlay.hidden = false;
  overlay.classList.remove('is-showing');
  void overlay.offsetWidth;
  overlay.classList.add('is-showing');
  clearTimeout(checkmateAnimationTimer);
  checkmateAnimationTimer = setTimeout(hideCheckmateAnimation, 3000);
}

function toast(message) {
  const node = $('#toast');
  node.textContent = message;
  node.classList.add('show');
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => node.classList.remove('show'), 3200);
}

function unlockMoveAudio() {
  const AudioContextClass = window.AudioContext ?? window.webkitAudioContext;
  if (!AudioContextClass) return;
  try { moveAudio ??= new AudioContextClass(); } catch { return; }
  if (moveAudio.state === 'suspended') moveAudio.resume().catch(() => {});
}

function mapSquare(square, flipped) {
  return flipped ? { file: 8 - fileOf(square), rank: 9 - rankOf(square) } : { file: fileOf(square), rank: rankOf(square) };
}
function point(file, rank) { return { x: 35 + file * 53.75, y: 40 + rank * (470 / 9) }; }
function svgElement(name, attributes = {}) {
  const node = document.createElementNS('http://www.w3.org/2000/svg', name);
  for (const [key, value] of Object.entries(attributes)) node.setAttribute(key, value);
  return node;
}

function renderBoard(svg, board, flipped, onSquare, selected = null, hints = [], lastMove = null, threatened = new Map(), analysisMoves = []) {
  svg.replaceChildren();
  const prefix = svg.id;
  const defs = svgElement('defs');
  defs.innerHTML = `<linearGradient id="${prefix}-wood" x2="0" y2="1"><stop stop-color="#dbb77c"/><stop offset=".48" stop-color="#cba36a"/><stop offset="1" stop-color="#d9b77f"/></linearGradient><radialGradient id="${prefix}-red-face" cx="30%" cy="17%" r="86%"><stop stop-color="#fffdf4"/><stop offset=".48" stop-color="#f8e8ca"/><stop offset=".78" stop-color="#d9ae70"/><stop offset="1" stop-color="#a66d37"/></radialGradient><radialGradient id="${prefix}-black-face" cx="30%" cy="17%" r="86%"><stop stop-color="#fffdf4"/><stop offset=".48" stop-color="#f8e8ca"/><stop offset=".78" stop-color="#d9ae70"/><stop offset="1" stop-color="#a66d37"/></radialGradient><linearGradient id="${prefix}-gold-rim" x1="0" y1="0" x2="1" y2="1"><stop stop-color="#fff9dc"/><stop offset=".22" stop-color="#f4d995"/><stop offset=".48" stop-color="#c18b49"/><stop offset=".68" stop-color="#fff0c0"/><stop offset=".88" stop-color="#9a632f"/><stop offset="1" stop-color="#f1d08a"/></linearGradient><linearGradient id="${prefix}-piece-side" x1="0" y1="0" x2="0" y2="1"><stop stop-color="#e7c580"/><stop offset=".34" stop-color="#b47a3d"/><stop offset="1" stop-color="#714522"/></linearGradient><filter id="${prefix}-piece-shadow" x="-50%" y="-50%" width="210%" height="230%"><feGaussianBlur in="SourceAlpha" stdDeviation="3.5"/><feOffset dy="4"/><feComponentTransfer><feFuncA type="linear" slope=".48"/></feComponentTransfer><feMerge><feMergeNode/><feMergeNode in="SourceGraphic"/></feMerge></filter><filter id="${prefix}-threat-glow" x="-70%" y="-70%" width="240%" height="240%"><feGaussianBlur stdDeviation="2.6" result="blur"/><feFlood flood-color="#50ff70" flood-opacity=".9"/><feComposite in2="blur" operator="in"/><feMerge><feMergeNode/><feMergeNode in="SourceGraphic"/></feMerge></filter><marker id="${prefix}-analysis-arrow-red" markerWidth="16" markerHeight="16" refX="16" refY="8" orient="auto" markerUnits="userSpaceOnUse"><path d="M 0 0 L 16 8 L 0 16 z" fill="#f02b22"/></marker><marker id="${prefix}-analysis-arrow-black" markerWidth="16" markerHeight="16" refX="16" refY="8" orient="auto" markerUnits="userSpaceOnUse"><path d="M 0 0 L 16 8 L 0 16 z" fill="#3983b5"/></marker>`;
  svg.append(defs);
  svg.append(svgElement('rect', { x: 0, y: 0, width: 500, height: 550, rx: 8, class: 'board-background', fill: `url(#${prefix}-wood)` }));
  const lines = svgElement('g', { class: 'board-lines' });
  for (let rank = 0; rank < 10; rank += 1) {
    const start = point(0, rank); const end = point(8, rank);
    lines.append(svgElement('line', { x1: start.x, y1: start.y, x2: end.x, y2: end.y, class: 'board-line' }));
  }
  for (let file = 0; file < 9; file += 1) {
    const top = point(file, 0); const bottom = point(file, 9);
    if (file === 0 || file === 8) lines.append(svgElement('line', { x1: top.x, y1: top.y, x2: bottom.x, y2: bottom.y, class: 'board-line' }));
    else {
      const riverTop = point(file, 4); const riverBottom = point(file, 5);
      lines.append(svgElement('line', { x1: top.x, y1: top.y, x2: riverTop.x, y2: riverTop.y, class: 'board-line' }));
      lines.append(svgElement('line', { x1: riverBottom.x, y1: riverBottom.y, x2: bottom.x, y2: bottom.y, class: 'board-line' }));
    }
  }
  for (const [file, fromRank, toRank] of [[3, 0, 2], [5, 0, 2], [3, 7, 9], [5, 7, 9]]) {
    const a = point(file, fromRank); const b = point(8 - file, toRank);
    lines.append(svgElement('line', { x1: a.x, y1: a.y, x2: b.x, y2: b.y, class: 'board-line' }));
  }
  svg.append(lines);
  svg.append(svgElement('rect', { x: 36, y: 263, width: 428, height: 28, class: 'board-river-band' }));
  const leftRiver = svgElement('text', { x: 104, y: 284, class: 'board-river', 'text-anchor': 'middle' }); leftRiver.textContent = '楚 河'; svg.append(leftRiver);
  const rightRiver = svgElement('text', { x: 396, y: 284, class: 'board-river', 'text-anchor': 'middle' }); rightRiver.textContent = '漢 界'; svg.append(rightRiver);
  svg.append(svgElement('rect', { x: 190, y: 267, width: 120, height: 20, rx: 10, class: 'board-brand-pill' }));
  const brandText = svgElement('text', { x: 250, y: 282, class: 'board-brand', 'text-anchor': 'middle' }); brandText.textContent = '楚河漢界'; svg.append(brandText);
  const redDigits = '一二三四五六七八九';
  const topSide = flipped ? RED : BLACK;
  const bottomSide = otherSide(topSide);
  for (let file = 0; file < 9; file += 1) {
    const boardFile = flipped ? 8 - file : file;
    const topLabel = svgElement('text', { x: point(file, 0).x, y: 29, class: `board-coordinate ${topSide}`, 'text-anchor': 'middle', 'aria-hidden': 'true' });
    topLabel.textContent = topSide === BLACK ? String(boardFile + 1) : redDigits[boardFile];
    svg.append(topLabel);
    const bottomLabel = svgElement('text', { x: point(file, 0).x, y: 536, class: `board-coordinate ${bottomSide}`, 'text-anchor': 'middle', 'aria-hidden': 'true' });
    bottomLabel.textContent = bottomSide === BLACK ? String(9 - boardFile) : redDigits[8 - boardFile];
    svg.append(bottomLabel);
  }
  for (let square = 0; square < 90; square += 1) {
    const { file, rank } = mapSquare(square, flipped); const { x, y } = point(file, rank);
    const hint = hints.find((move) => move.to === square);
    const piece = board[square];
    const threatStatus = threatened.get(square);
    if (piece) {
      const side = sideOf(piece);
      if (threatStatus === 'exposed') svg.append(svgElement('circle', { cx: x, cy: y, r: 27, class: 'threat-ring exposed' }));
      svg.append(svgElement('circle', { cx: x, cy: y + 5, r: 25, class: 'piece-shadow', filter: `url(#${prefix}-piece-shadow)` }));
      svg.append(svgElement('circle', { cx: x, cy: y + 3.2, r: 23, class: 'piece-side', fill: `url(#${prefix}-piece-side)` }));
      svg.append(svgElement('circle', { cx: x, cy: y, r: 23, class: `piece-rim ${side}`, fill: `url(#${prefix}-gold-rim)` }));
      svg.append(svgElement('circle', { cx: x, cy: y - 0.7, r: 20.6, class: `piece-disc ${side}`, fill: `url(#${prefix}-${side}-face)` }));
      svg.append(svgElement('circle', { cx: x, cy: y - 0.7, r: 17.9, class: `piece-inset ${side}` }));
      const text = svgElement('text', { x, y: y + 0.2, class: `piece-label ${side}` }); text.textContent = labels[piece]; svg.append(text);
      svg.append(svgElement('path', { d: `M ${x - 12} ${y - 15} Q ${x - 5} ${y - 21} ${x + 5} ${y - 18}`, class: `piece-glint ${side}` }));
    }
    if (hint) svg.append(svgElement('circle', { cx: x, cy: y, r: (piece ? 25 : 18) / 4, class: `legal-dot ${hint.unsafe ? 'unsafe' : 'safe'}` }));
    if (square === selected) svg.append(svgElement('circle', { cx: x, cy: y, r: 25, class: 'selected-piece-ring' }));
    if (lastMove?.from === square) {
      svg.append(svgElement('circle', { cx: x, cy: y, r: 8, class: 'last-move-origin-ring' }));
      svg.append(svgElement('circle', { cx: x, cy: y, r: 3.5, class: 'last-move-origin' }));
    }
    if (lastMove?.to === square) svg.append(svgElement('circle', { cx: x, cy: y, r: 25, class: 'last-move-destination' }));
    const threatDescription = threatStatus === 'exposed' ? '，无保护且可能被吃' : '';
    const hit = svgElement('rect', { x: x - 26, y: y - 26, width: 52, height: 52, class: 'board-hit', tabindex: '0', role: 'gridcell', 'aria-label': `${toICCS(square)}${piece ? ` ${labels[piece]}${threatDescription}` : ''}` });
    hit.dataset.square = String(square); svg.append(hit);
  }
  for (const [index, move] of analysisMoves.entries()) {
    if (!Number.isInteger(move.from) || !Number.isInteger(move.to)) continue;
    const from = mapSquare(move.from, flipped); const to = mapSquare(move.to, flipped);
    const start = point(from.file, from.rank); const end = point(to.file, to.rank);
    const group = svgElement('g', { class: `analysis-arrow ${move.side} rank-${index + 1}${move.lastMove ? ' last-move-arrow' : ''}`, 'aria-hidden': 'true', 'pointer-events': 'none' });
    group.append(svgElement('path', { d: `M ${start.x} ${start.y} L ${end.x} ${end.y}`, class: 'arrow-visible', 'marker-end': `url(#${prefix}-analysis-arrow-${move.side})` }));
    svg.append(group);
  }
  svg.onclick = (event) => { const target = event.target.closest('[data-square]'); if (target) onSquare(Number(target.dataset.square)); };
  svg.onkeydown = (event) => { const target = event.target.closest('[data-square]'); if (target && (event.key === 'Enter' || event.key === ' ')) { event.preventDefault(); onSquare(Number(target.dataset.square)); } };
}

function renderStudyBoard() {
  const board = state.currentRecord?.positions[state.studyPly] ?? initialBoard();
  const previous = state.studyPly ? state.currentRecord.moves[state.studyPly - 1] : null;
  const record = state.currentRecord;
  const initialSide = record?.initialSide ?? RED;
  const previousSide = previous ? (state.studyPly % 2 === 1 ? initialSide : otherSide(initialSide)) : null;
  const arrows = previous ? [{ ...previous, side: previousSide }] : [];
  renderBoard($('#study-board'), board, state.studyFlipped, () => {}, null, [], previous, new Map(), arrows);
  const nextSide = state.studyPly % 2 ? otherSide(initialSide) : initialSide;
  $('#study-status').textContent = record ? `${record.title} · ${state.studyPly ? names[nextSide] + '行棋' : '开局'}` : '选择一盘棋谱开始';
  renderMoveList();
}

function renderMoveList() {
  const container = $('#move-list'); container.replaceChildren();
  if (!state.currentRecord) { const empty = document.createElement('div'); empty.className = 'move-empty'; empty.textContent = '着法将显示在这里'; container.append(empty); return; }
  const { moves } = state.currentRecord;
  for (let index = 0; index < moves.length; index += 2) {
    const row = document.createElement('div'); row.className = 'move-row';
    const number = document.createElement('span'); number.className = 'move-number'; number.textContent = `${Math.floor(index / 2) + 1}.`;
    row.append(number);
    for (const ply of [index + 1, index + 2]) {
      if (ply > moves.length) continue;
      const move = moves[ply - 1]; const side = ply % 2 ? state.currentRecord.initialSide ?? RED : otherSide(state.currentRecord.initialSide ?? RED);
      const button = document.createElement('button'); button.className = `move-item ${side}${state.studyPly === ply ? ' active' : ''}`;
      button.textContent = chineseNotation(state.currentRecord.positions[ply - 1], move, side);
      button.setAttribute('aria-label', `第 ${ply} 着，${button.textContent}`);
      button.onclick = () => { stopPlayback(); state.studyPly = ply; renderStudyBoard(); };
      row.append(button);
    }
    container.append(row);
  }
}

function sourceDirectoryParts(record) {
  const parts = (record.source?.name ?? '').replaceAll('\\', '/').split('/').filter(Boolean);
  if (parts.length < 2) return [];
  parts.pop();
  if (parts[0] === '中国象棋棋谱大全') parts.shift();
  return parts;
}

function categoryLabels(record) {
  const topDirectory = sourceDirectoryParts(record)[0];
  const sourceCategory = Object.entries(sourceCategoryRoots)
    .find(([, roots]) => roots.includes(topDirectory))?.[0];
  return sourceCategory ? [sourceCategory] : (record.category ?? []);
}

function recordMatchesCategory(record, category) {
  if (!category) return true;
  const directories = sourceDirectoryParts(record);
  const top = directories[0];
  if (top && Object.values(sourceCategoryRoots).flat().includes(top)) {
    return (sourceCategoryRoots[category] ?? []).includes(top);
  }
  return (record.category ?? []).includes(category);
}

function filteredRecords() {
  return state.records.filter((record) => {
    if (!recordMatchesCategory(record, state.selectedCategory)) return false;
    if (!state.selectedSourcePath.length) return true;
    const directories = sourceDirectoryParts(record);
    return state.selectedSourcePath.every((part, index) => directories[index] === part);
  });
}

function sourceFilterOptions() {
  const roots = sourceCategoryRoots[state.selectedCategory];
  const currentPath = state.selectedSourcePath;
  const depth = currentPath.length || (roots ? 1 : 0);
  const counts = new Map();
  for (const record of state.records) {
    if (!recordMatchesCategory(record, state.selectedCategory)) continue;
    const directories = sourceDirectoryParts(record);
    if (roots && !currentPath.length && !roots.includes(directories[0])) continue;
    if (currentPath.some((part, index) => directories[index] !== part)) continue;
    const name = directories[depth];
    if (!name) continue;
    const path = currentPath.length ? [...currentPath, name] : roots ? [directories[0], name] : [name];
    const key = `${path.join('/')}`;
    const entry = counts.get(key) ?? { name, path, count: 0 };
    entry.count += 1;
    counts.set(key, entry);
  }
  return [...counts.values()].sort((left, right) => right.count - left.count || left.name.localeCompare(right.name, 'zh-CN'));
}

function recordGroup(record) {
  if (!record.userImported || !record.source?.name) return null;
  if (record.folder) return { key: `collection:${record.folder.toLocaleLowerCase()}`, name: record.folder, collection: true };
  const sourceName = record.source.name.replaceAll('\\', '/');
  const basename = sourceName.split('/').at(-1);
  const extension = basename.match(/\.([^.]+)$/)?.[1]?.toLocaleLowerCase();
  if (extension === 'cbl') return { key: `cbl:${sourceName.toLocaleLowerCase()}`, name: basename.replace(/\.[^.]+$/, '') };
  if (extension === 'xqf' && sourceName.includes('/')) {
    const folderName = sourceName.split('/').at(-2);
    return { key: `xqf:${sourceName.slice(0, sourceName.lastIndexOf('/')).toLocaleLowerCase()}`, name: folderName };
  }
  return null;
}

function libraryEntries() {
  const query = state.query.trim().toLocaleLowerCase();
  const filtered = filteredRecords();
  const groups = new Map();
  for (const record of filtered) {
    const group = recordGroup(record);
    if (!group) continue;
    const entry = groups.get(group.key) ?? { ...group, records: [] };
    entry.records.push(record);
    groups.set(group.key, entry);
  }
  const recordMatches = (record) => !query || `${record.title} ${record.players?.red ?? ''} ${record.players?.black ?? ''} ${(record.tags ?? []).join(' ')} ${record.source?.name ?? ''}`.toLocaleLowerCase().includes(query);
  const groupedIds = new Set();
  const entries = [];
  for (const group of groups.values()) {
    const groupMatches = !query || group.name.toLocaleLowerCase().includes(query);
    if ((!group.collection && group.records.length < 2) || (!groupMatches && !group.records.some(recordMatches))) continue;
    const records = groupMatches ? group.records : group.records.filter(recordMatches);
    if (records.length < 2 && !groupMatches) continue;
    records.forEach((record) => groupedIds.add(record.id));
    entries.push({ type: 'folder', ...group, records, total: group.records.length });
  }
  for (const record of filtered) {
    if (groupedIds.has(record.id) || !recordMatches(record)) continue;
    entries.push({ type: 'record', record });
  }
  return entries;
}

function renderLibrary() {
  const scopeRecords = filteredRecords();
  const loading = state.recordsLoading && state.records.length === 0;
  $('#library-count').textContent = loading
    ? '加载中…'
    : scopeRecords.length === state.records.length ? `${state.records.length} 盘` : `${scopeRecords.length} / ${state.records.length} 盘`;
  $('#library-loading').hidden = !loading;
  const filters = $('#category-filters'); filters.replaceChildren();
  const addCaption = (text) => { const caption = document.createElement('span'); caption.className = 'filter-caption'; caption.textContent = text; filters.append(caption); };
  const addFilter = ({ label, count, active = false, title = label, onClick }) => {
    const button = document.createElement('button'); button.className = `filter-chip${active ? ' active' : ''}`; button.type = 'button'; button.title = title;
    const name = document.createElement('span'); name.className = 'filter-name'; name.textContent = label; button.append(name);
    const badge = document.createElement('span'); badge.className = 'filter-count'; badge.textContent = count.toLocaleString('zh-CN'); button.append(badge);
    button.onclick = onClick; filters.append(button);
  };
  addCaption('棋谱类型');
  addFilter({ label: '全部', count: state.records.length, active: !state.selectedCategory, onClick: () => { state.selectedCategory = ''; state.selectedSourcePath = []; renderLibrary(); } });
  for (const category of categories) {
    const count = state.records.filter((record) => recordMatchesCategory(record, category)).length;
    addFilter({ label: category, count, active: state.selectedCategory === category, onClick: () => { state.selectedCategory = category; state.selectedSourcePath = []; renderLibrary(); } });
  }
  const sourceOptions = sourceFilterOptions();
  if (sourceOptions.length || state.selectedSourcePath.length) {
    addCaption(state.selectedSourcePath.length ? `来源目录 · ${state.selectedSourcePath.join(' / ')}` : '来源目录');
    if (state.selectedSourcePath.length) {
      addFilter({ label: '上一级', count: '', active: false, title: '返回上一级目录', onClick: () => { state.selectedSourcePath = state.selectedSourcePath.slice(0, -1); renderLibrary(); } });
    }
    for (const option of sourceOptions) {
      addFilter({ label: option.name, count: option.count, active: false, title: `${option.path.join(' / ')} · ${option.count.toLocaleString('zh-CN')} 盘`, onClick: () => { state.selectedSourcePath = option.path; renderLibrary(); } });
    }
  }
  const list = $('#game-list'); list.replaceChildren();
  const entries = libraryEntries();
  $('#empty-library').hidden = loading || state.records.length > 0;
  const renderRecord = (record, parent = list) => {
    const card = document.createElement('div'); card.className = `game-card${state.currentRecord?.id === record.id ? ' active' : ''}`;
    const select = document.createElement('button'); select.className = 'game-select';
    const title = document.createElement('strong'); title.textContent = record.title;
    const detail = document.createElement('span'); detail.textContent = `${categoryLabels(record).join(' · ')}　${record.players?.red ?? '红方'} / ${record.players?.black ?? '黑方'}`;
    select.append(title, detail); select.onclick = () => loadRecord(record); card.append(select);
    if (record.userImported) {
      const remove = document.createElement('button'); remove.className = 'delete-record'; remove.type = 'button'; remove.textContent = '删除';
      remove.setAttribute('aria-label', `删除棋谱：${record.title}`);
      remove.onclick = async () => {
        if (!window.confirm(`确定删除棋谱“${record.title}”吗？`)) return;
        try {
          await recordRepository.delete(record.id);
          if (state.currentRecord?.id === record.id) { stopPlayback(); state.currentRecord = null; state.studyPly = 0; renderStudyBoard(); }
          await refreshRecords(); toast(`已删除棋谱：${record.title}`);
        } catch (error) { toast(`删除失败：${error.message}`); }
      };
      card.append(remove);
    }
    parent.append(card);
  };
  for (const entry of entries) {
    if (entry.type === 'record') { renderRecord(entry.record); continue; }
    const folder = document.createElement('section'); folder.className = 'game-folder';
    const key = entry.key;
    const expanded = state.expandedRecordGroups.has(key);
    const toggle = document.createElement('button'); toggle.className = 'game-folder-toggle'; toggle.type = 'button';
    toggle.setAttribute('aria-expanded', String(expanded));
    toggle.setAttribute('aria-label', `${expanded ? '收起' : '展开'}棋谱集：${entry.name}，${entry.total} 局`);
    const heading = document.createElement('strong'); heading.textContent = entry.name;
    const count = document.createElement('span'); count.className = 'game-folder-count'; count.textContent = `${entry.total} 局`;
    const chevron = document.createElement('span'); chevron.className = 'game-folder-chevron'; chevron.textContent = expanded ? '⌄' : '›';
    toggle.append(heading, count, chevron);
    toggle.onclick = () => { expanded ? state.expandedRecordGroups.delete(key) : state.expandedRecordGroups.add(key); renderLibrary(); };
    folder.append(toggle);
    if (expanded) {
      const children = document.createElement('div'); children.className = 'game-folder-records';
      for (const record of entry.records) renderRecord(record, children);
      folder.append(children);
    }
    list.append(folder);
  }
  if (!entries.length && state.records.length) { const empty = document.createElement('div'); empty.className = 'move-empty'; empty.textContent = '没有匹配的棋谱'; list.append(empty); }
}

function loadRecord(raw) {
  stopPlayback();
  try {
    state.currentRecord = validateAndReplay(raw);
    state.studyPly = 0;
    $('#players-label').textContent = `${state.currentRecord.players?.red ?? '红方'} · ${state.currentRecord.players?.black ?? '黑方'}`;
    $('#study-source').textContent = `来源：${state.currentRecord.source.name ?? '未命名'} · 授权：${state.currentRecord.source.rights}`;
    renderLibrary(); renderStudyBoard();
  } catch (error) { toast(`棋谱无效：${error.message}`); }
}

function stopPlayback() {
  if (state.timer) clearInterval(state.timer);
  state.timer = null; $('#study-play').textContent = '▶'; $('#study-play').setAttribute('aria-label', '自动播放');
}
function stepStudy(delta) {
  if (!state.currentRecord) return;
  const nextPly = Math.max(0, Math.min(state.currentRecord.moves.length, state.studyPly + delta));
  if (delta > 0 && nextPly > state.studyPly) {
    const move = state.currentRecord.moves[nextPly - 1];
    const initialSide = state.currentRecord.initialSide ?? RED;
    const moveSide = nextPly % 2 === 1 ? initialSide : otherSide(initialSide);
    const captured = Boolean(state.currentRecord.positions[state.studyPly][move.to]);
    playMoveSound(moveAudio, captured, moveSide);
    if (captured) playCaptureSpeech();
    const nextSide = otherSide(moveSide);
    if (isInCheck(state.currentRecord.positions[nextPly], nextSide)) playCheckSound();
  }
  state.studyPly = nextPly;
  if (state.studyPly === state.currentRecord.moves.length) stopPlayback();
  renderStudyBoard();
}
function togglePlayback() {
  if (!state.currentRecord) { toast('请先选择一盘棋谱'); return; }
  if (state.timer) { stopPlayback(); return; }
  if (state.studyPly >= state.currentRecord.moves.length) state.studyPly = 0;
  const delay = Number($('#study-speed').value);
  state.timer = setInterval(() => stepStudy(1), delay);
  $('#study-play').textContent = 'Ⅱ'; $('#study-play').setAttribute('aria-label', '暂停自动播放');
  stepStudy(1);
}

async function refreshRecords() {
  try {
    const storedRecords = await recordRepository.all();
    const imported = storedRecords.map(normalizeLegacyImportedRecord);
    const repaired = imported.filter((record, index) => record !== storedRecords[index]);
    if (repaired.length) await recordRepository.putMany(repaired);
    const importedRecords = imported.map((record) => {
      const { positions, ...stored } = record;
      return stored;
    });
    state.records = [...state.builtinRecords, ...importedRecords.filter((record) => !state.builtinRecords.some((builtin) => builtin.id === record.id))];
    $('#storage-status').textContent = await recordRepository.projectStorageAvailable() ? '棋谱保存在项目 data/imported 文件夹及此浏览器' : '棋谱保存在此浏览器';
  } catch (error) {
    state.records = [];
    $('#storage-status').textContent = '本地存储不可用';
    toast(error.message);
  } finally {
    state.recordsLoading = false;
  }
  renderLibrary();
}

async function importJsonFile(file) {
  if (!file) return;
  if (file.size > MAX_IMPORT_SIZE) { toast('文件超过 500 MiB 上限'); return; }
  try {
    const data = JSON.parse(await file.text());
    const backup = data?.format === 'chuhe-backup/v1';
    const records = backup ? data.records : Array.isArray(data) ? data : [data];
    if (!Array.isArray(records)) throw new Error('备份文件缺少棋谱数组');
    const ids = new Set(state.records.map((record) => record.id));
    let overwritten = 0;
    const validated = records.map((record) => {
      const normalized = validateAndReplay(record);
      if (ids.has(normalized.id)) overwritten += 1;
      ids.add(normalized.id);
      return { ...record, userImported: true };
    });
    await recordRepository.putMany(validated);
    if (backup && data.game) await recordRepository.putState('active-game', data.game);
    if (backup && data.settings) { state.settings = { ...state.settings, apiUrl: data.settings.apiUrl ?? '', model: data.settings.model ?? '' }; await saveSettings(state.settings); }
    await refreshRecords();
    $('#import-file').value = '';
    if (validated.length === 1) loadRecord(validated[0]);
    toast(`成功导入 ${validated.length} 盘棋谱，覆盖 ${overwritten} 盘`);
  } catch (error) { toast(`导入失败：${error.message}`); }
}

async function importXqfFolder(files) {
  const input = $('#import-folder');
  const status = $('#folder-import-status');
  const selectedFiles = Array.from(files);
  const xqfCount = selectedFiles.filter((file) => /\.(xqf|cbl)$/i.test(file.name)).length;
  input.disabled = true;
  status.hidden = false;
  status.title = '';
  if (!xqfCount) {
    status.textContent = '所选文件夹及子文件夹中没有 .xqf 或 .cbl 棋谱。';
    input.value = '';
    input.disabled = false;
    return;
  }
  try {
    const result = await importXqfFolderFiles(selectedFiles, state.records, ({ current, total, sourceName }) => {
      status.title = sourceName;
      status.textContent = `正在校验 ${current}/${total}：${sourceName.split(/[\\/]/).at(-1)}`;
    });
    if (result.records.length) {
      await recordRepository.putMany(result.records);
      await refreshRecords();
    }
    const ignoredCount = selectedFiles.length - xqfCount;
    const summary = `批量导入完成：保存 ${result.records.length} 盘，其中覆盖 ${result.overwritten} 盘，失败 ${result.failures.length} 项${ignoredCount ? `，非 XQF/CBL 文件跳过 ${ignoredCount} 个` : ''}。`;
    const failureDetails = result.failures.slice(0, 3).map(({ sourceName, message }) => `${sourceName}：${message}`).join('；');
    status.textContent = failureDetails ? `${summary}失败示例：${failureDetails}${result.failures.length > 3 ? '；更多失败请检查文件后重试' : ''}` : summary;
    toast(summary);
  } catch (error) {
    status.textContent = `批量导入中止：${error.message}`;
    toast(`批量导入失败：${error.message}`);
  } finally {
    status.title = '';
    input.value = '';
    input.disabled = false;
  }
}

let pendingImportSource = '';
let pendingXqfMetadata = null;
async function importFile(file) {
  if (!file) return;
  if (file.size > MAX_IMPORT_SIZE) { toast('文件超过 500 MiB 上限'); $('#import-file').value = ''; return; }
  if (file.name.toLowerCase().endsWith('.json')) return importJsonFile(file);
  if (file.name.toLowerCase().endsWith('.cbl')) {
    try {
      $('#import-status').textContent = '正在解析 CBL 多盘棋谱库…';
      const library = parseCbl(await file.arrayBuffer(), file.name);
      let overwritten = 0;
      const records = [];
      const failures = [];
      for (const game of library.records) {
        try {
          const record = convertTextToRecord(cblMovesAsText(game), { title: game.title, sourceName: file.name });
          const existing = findExistingImportedRecord(state.records, file.name, game.title);
          if (existing) overwritten += 1;
          records.push({ ...record, id: existing?.id ?? record.id, players: game.players, result: game.result, initialPosition: game.initialPosition, userImported: true });
        } catch (error) { failures.push(`${game.title}：${error.message}`); }
      }
      if (!records.length) throw new Error(failures.slice(0, 2).join('；') || '棋库中没有可校验棋谱');
      await recordRepository.putMany(records);
      await refreshRecords();
      toast(`CBL 棋谱库导入完成：保存 ${records.length} 盘，覆盖 ${overwritten} 盘，失败 ${failures.length} 盘`);
    } catch (error) { toast(`CBL 导入失败：${error.message}`); }
    finally { $('#import-file').value = ''; }
    return;
  }
  try {
    $('#import-status').textContent = '正在提取棋谱内容…';
    $('#import-text').value = '';
    $('#import-title').value = file.name.replace(/\.[^.]+$/, '');
    pendingImportSource = file.name;
    pendingXqfMetadata = null;
    $('#import-dialog').showModal();
    let text;
    if (file.name.toLowerCase().endsWith('.xqf')) {
      pendingXqfMetadata = parseXqf(await file.arrayBuffer(), file.name);
      text = xqfMovesAsText(pendingXqfMetadata);
      $('#import-title').value = pendingXqfMetadata.title;
      $('#import-status').textContent = `已解码 XQF 主线共 ${pendingXqfMetadata.moves.length} 着；请检查后逐着进行规则校验。`;
    } else {
      text = await extractText(file, (message) => { $('#import-status').textContent = message; });
    }
    $('#import-text').value = text;
    if (!pendingXqfMetadata) $('#import-status').textContent = '请检查识别文本；棋谱将逐着匹配并验证合法性。';
  } catch (error) {
    $('#import-dialog').close();
    toast(`读取失败：${error.message}`);
  } finally {
    $('#import-file').value = '';
  }
}

async function convertAndImport() {
  const button = $('#convert-import');
  button.disabled = true;
  try {
    $('#import-status').textContent = '正在逐着校验并转换棋谱…';
    await new Promise((resolve) => requestAnimationFrame(resolve));
    const title = $('#import-title').value;
    const record = convertTextToRecord($('#import-text').value, { title, sourceName: pendingImportSource });
    const existing = findExistingImportedRecord(state.records, pendingImportSource, title);
    const normalized = { ...record, id: existing?.id ?? record.id, ...(pendingXqfMetadata ? { players: pendingXqfMetadata.players, result: pendingXqfMetadata.result } : {}), userImported: true };
    await recordRepository.put(normalized);
    await refreshRecords();
    loadRecord(normalized);
    $('#import-dialog').close();
    pendingXqfMetadata = null;
    toast(`已${existing ? '覆盖' : '导入'}棋谱，共 ${normalized.moves.length} 着`);
  } catch (error) {
    $('#import-status').textContent = error.message;
    toast(`转换失败：${error.message}`);
  } finally { button.disabled = false; }
}

function downloadJson(value, filename) {
  const blob = new Blob([JSON.stringify(value, null, 2)], { type: 'application/json' });
  const url = URL.createObjectURL(blob); const link = document.createElement('a'); link.href = url; link.download = filename; link.click(); URL.revokeObjectURL(url);
}
async function exportRecords() {
  const records = state.records.filter((record) => record.userImported);
  const game = await recordRepository.getState('active-game');
  const settings = await loadSettings();
  if (!records.length && !game) { toast('当前没有可导出的本机数据'); return; }
  const cleanRecords = records.map(({ userImported, ...record }) => record);
  downloadJson({ format: 'chuhe-backup/v1', exportedAt: new Date().toISOString(), records: cleanRecords, game: game ?? null, settings: { apiUrl: settings.apiUrl ?? '', model: settings.model ?? '' } }, 'chuhe-backup-v1.json');
}

function saveGame() {
  const payload = { board: state.board, side: state.side, history: state.history, gameOver: state.gameOver, adjudication: state.adjudication, repetitionPending: state.repetitionPending, mode: $('#mode-select').value, userSide: $('#side-select').value };
  recordRepository.putState('active-game', payload).catch(() => {});
}

function openSaveRecordDialog() {
  const select = $('#save-record-folder');
  const existingFolders = [...new Map(state.records.map((record) => recordGroup(record)?.name).filter(Boolean).map((name) => [name.toLocaleLowerCase(), name])).values()];
  select.replaceChildren();
  for (const name of existingFolders) select.add(new Option(name, `existing:${name}`));
  select.add(new Option('新建文件夹…', 'new'));
  select.value = existingFolders.length ? `existing:${existingFolders[0]}` : 'new';
  $('#save-record-new-folder-wrap').hidden = select.value !== 'new';
  $('#save-record-status').textContent = '棋谱夹是应用棋谱库中的分类。选择已有文件夹，或新建一个文件夹名称。';
  const now = new Date();
  $('#save-record-title').value = `对局 ${now.toLocaleDateString('zh-CN')} ${now.toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit' })}`;
  $('#save-record-dialog').showModal();
}

function createCurrentGameRecord(title, folder) {
  const jjMapping = state.jjGameAdapter?.ready ? state.jjGameAdapter.mapping : null;
  if (jjMapping) {
    const outcome = state.adjudication ?? gameStatus(state.board, state.side);
    const result = state.gameOver
      ? (outcome.winner === RED ? '红胜' : outcome.winner === BLACK ? '黑胜' : '和棋')
      : '未完';
    return {
      ...createJJSessionRecord({ history: state.history, mapping: jjMapping, result, title }),
      folder,
    };
  }
  const mode = $('#mode-select').value;
  const userSide = $('#side-select').value;
  const players = mode === 'ai'
    ? { red: userSide === 'red' ? '用户' : 'AI', black: userSide === 'black' ? '用户' : 'AI' }
    : mode === 'ai-vs-ai' ? { red: 'Pikafish', black: 'Pikafish' } : { red: '红方', black: '黑方' };
  const outcome = state.adjudication ?? gameStatus(state.board, state.side);
  const result = state.gameOver
    ? (outcome.winner === RED ? '红胜' : outcome.winner === BLACK ? '黑胜' : '和棋')
    : '未完';
  return {
    schema: 'xiangqi-study/v1',
    id: globalThis.crypto?.randomUUID?.() ?? `game-${Date.now()}-${Math.random().toString(36).slice(2, 9)}`,
    title,
    category: ['现代对局'],
    players,
    result,
    source: { name: '本机对弈', rights: '用户本机记录' },
    folder,
    initialPosition: 'standard',
    moves: state.history.map(({ move }) => ({ from: toICCS(move.from), to: toICCS(move.to) })),
    annotations: {},
    tags: ['本地对弈'],
    userImported: true,
  };
}

async function saveCurrentGameRecord() {
  const titleInput = $('#save-record-title');
  const title = titleInput.value.trim();
  if (!title) { toast('请输入棋谱名称'); titleInput.focus(); return; }
  const folderSelect = $('#save-record-folder');
  const folderInput = $('#save-record-new-folder');
  const folder = folderSelect.value === 'new' ? folderInput.value.trim() : folderSelect.value.slice('existing:'.length);
  if (!folder) {
    toast('请输入新文件夹名称'); folderInput.focus();
    return;
  }
  const record = createCurrentGameRecord(title, folder);
  try {
    await recordRepository.put(record);
    $('#save-record-dialog').close();
    await refreshRecords();
    toast(`棋谱已保存到“${folder}”`);
  } catch (error) {
    toast(`保存棋谱失败：${error.message}`);
  }
}

function renderPlayBoard() {
  const last = state.history.at(-1)?.move ?? null;
  const status = gameStatus(state.board, state.side);
  const analysis = state.engineAnalyses[state.side];
  const analysisArrows = analysis?.status === '分析完成' && analysis.position === positionKey(state.board, state.side) ? engineCandidateMoves(analysis.lines, analysis.board, analysis.side ?? state.side).slice(0, 1).map(({ move, notation }) => ({ ...move, side: state.side, notation })) : [];
  const lastEntry = state.history.at(-1);
  const arrows = [
    ...(lastEntry ? [{ ...lastEntry.move, side: lastEntry.previousSide, lastMove: true }] : []),
    ...analysisArrows,
  ];
  const hints = state.selectedSquare == null ? [] : legalMoves(state.board, state.side)
    .filter((move) => move.from === state.selectedSquare)
    .map((move) => {
      const after = applyMove(state.board, move);
      return { ...move, unsafe: legalMoves(after, otherSide(state.side)).some((reply) => reply.to === move.to) };
    });
  renderBoard($('#play-board'), state.board, state.playFlipped, onPlaySquare, state.selectedSquare ?? null, hints, last, pieceThreatStatus(state.board), arrows);
  const endStatus = state.adjudication ?? status;
  const endReason = state.adjudication?.reason ?? status.reason;
  $('#turn-label').textContent = state.gameOver
    ? endStatus.winner ? `${names[endStatus.winner]}胜 · ${endReason}` : `和棋 · ${endReason}`
    : `${names[state.side]}走棋${status.inCheck ? ' · 将军' : ''}`;
  $('#play-status').textContent = state.repetitionPending && !state.gameOver
    ? state.repetitionPending.reason
    : $('#turn-label').textContent;
  const strength = $('#engine-strength');
  const configuredSearch = getPikafishSearchConfig($('#pikafish-depth')?.value ?? '16');
  const { threads: configuredThreads, hashMb: configuredHash } = getPikafishResourceConfig(globalThis.navigator, state.pikafish?.version?.build_profile);
  if (strength) {
    strength.textContent = state.pikafish?.ready
      ? `AI 棋力：Pikafish 满强度 · ${configuredSearch.label} · ${configuredThreads}线程`
      : 'AI 棋力：Pikafish 未就绪';
    strength.title = `当前引擎配置：${configuredSearch.description}、${configuredThreads} 个 CPU 线程、${configuredHash} MiB 哈希（根据浏览器报告的内存自动配置），单主线。Pikafish 满强度表示未启用引擎限强；官方没有将该配置换算为人类等级分。实际棋力会受设备性能、用时和局面影响。`;
  }
  const bridgeControlled = Boolean(state.jjGameAdapter?.ready);
  $('#undo-button').disabled = !state.history.length || state.aiBusy || bridgeControlled;
  $('#restart-button').disabled = state.aiBusy || bridgeControlled;
  $('#mode-select').disabled = state.aiBusy || bridgeControlled;
  $('#side-select').disabled = state.aiBusy || bridgeControlled;
  const aiVsAi = $('#mode-select').value === 'ai-vs-ai';
  $('#side-select').closest('.engine-game-option').hidden = aiVsAi;
  // Search settings remain editable; an in-flight AI move keeps its original configuration.
  $('#pikafish-depth').disabled = false;
  const aiVsAiToggle = $('#ai-vs-ai-toggle');
  aiVsAiToggle.hidden = !aiVsAi;
  aiVsAiToggle.disabled = state.gameOver;
  aiVsAiToggle.textContent = state.gameOver ? 'AI 对局已结束' : state.aiVsAiRunning ? '暂停 AI 对弈' : '继续 AI 对弈';
  aiVsAiToggle.setAttribute('aria-pressed', String(state.aiVsAiRunning));
  renderHistory();
  renderEngineLines();
  renderPikafishAnalyzeButton();
}

function positionKey(board, side) { return `${board.map((piece) => piece ?? '.').join('')}:${side}`; }

function consecutiveNoCaptureMoves(history) {
  let count = 0;
  for (let index = history.length - 1; index >= 0; index -= 1) {
    const entry = history[index];
    const captured = entry.captured ?? entry.previousBoard?.[entry.move?.to];
    if (captured) break;
    count += 1;
  }
  return count;
}

function engineCandidateMoves(lines, board, side) {
  const legal = legalMoves(board, side);
  const candidates = [];
  for (const line of lines) {
    try {
      const iccs = engineMoveToICCS(line.pv?.[0]);
      const move = { from: fromICCS(iccs.slice(0, 2)), to: fromICCS(iccs.slice(2, 4)) };
      if (!legal.some((candidate) => sameMove(candidate, move)) || candidates.some((candidate) => sameMove(candidate.move, move))) continue;
      candidates.push({ line, move, notation: chineseNotation(board, move, side) });
    } catch { /* Ignore malformed UCI lines; they must never be shown as legal moves. */ }
  }
  return candidates;
}

function renderHistory() {
  const container = $('#play-history'); container.replaceChildren();
  if (!state.history.length) { const empty = document.createElement('span'); empty.className = 'move-empty'; empty.textContent = '棋局尚未开始'; container.append(empty); return; }
  state.history.forEach(({ move, captured, previousBoard, previousSide }, index) => {
    const item = document.createElement('span'); item.className = `history-ply ${previousSide}${index === state.history.length - 1 ? ' active' : ''}`;
    const number = document.createElement('strong'); number.textContent = `${Math.floor(index / 2) + 1}.`;
    const notation = document.createElement('span'); notation.textContent = `${chineseNotation(previousBoard, move, previousSide)}${captured ? ' ×' : ''}`;
    item.append(number, notation); container.append(item);
  });
}

async function onPlaySquare(square) {
  if (state.gameOver) return;
  if (state.jjGameAdapter?.ready) return;
  const mode = $('#mode-select').value; const userSide = $('#side-select').value;
  if (mode === 'ai-vs-ai') return;
  if (mode === 'ai' && state.side !== userSide) return;
  if (state.selectedSquare != null) {
    const move = legalMoves(state.board, state.side).find((candidate) => candidate.from === state.selectedSquare && candidate.to === square);
    if (move) { state.selectedSquare = null; await playMove(move); return; }
  }
  if (sideOf(state.board[square]) === state.side) state.selectedSquare = square;
  else state.selectedSquare = null;
  renderPlayBoard();
}

async function playMove(move, { origin = 'user', deferAi = false } = {}) {
  const mover = state.side;
  const beforeHash = positionKey(state.board, state.side);
  const captured = state.board[move.to];
  playMoveSound(moveAudio, Boolean(captured), state.side);
  if (captured) playCaptureSpeech();
  const previousBoard = state.board;
  state.board = applyMove(state.board, move);
  state.history.push({ move, captured, previousBoard, previousSide: state.side });
  state.side = otherSide(state.side); state.selectedSquare = null;
  const afterHash = positionKey(state.board, state.side);
  const status = gameStatus(state.board, state.side);
  if (status.inCheck) playCheckSound();
  const tacticalTargets = [...new Set(legalMoves(state.board, mover)
    .filter((candidate) => candidate.from === move.to && state.board[candidate.to] && sideOf(state.board[candidate.to]) !== mover)
    .filter((candidate) => {
      const afterCapture = applyMove(state.board, candidate);
      return !legalMoves(afterCapture, otherSide(mover)).some((reply) => reply.to === candidate.to);
    })
    .map((candidate) => candidate.to))];
  if (status.inCheck && tacticalTargets.length) {
    const priority = { R: 5, C: 4, H: 3, E: 2, A: 2, P: 1, K: 0 };
    const target = tacticalTargets.map((square) => state.board[square]).sort((a, b) => priority[kindOf(b)] - priority[kindOf(a)])[0];
    playTacticSpeech(`抽${labels[target]}`);
  } else if (tacticalTargets.length >= 3) playTacticSpeech('捉三');
  else if (tacticalTargets.length >= 2) playTacticSpeech('捉双');
  const initialPosition = state.history[0];
  const trace = [{ key: positionKey(initialPosition.previousBoard, initialPosition.previousSide) }];
  let traceBoard = [...initialPosition.previousBoard];
  let pieceIds = traceBoard.map((piece, square) => piece ? square : null);
  for (const entry of state.history) {
    const { from, to } = entry.move;
    const nextBoard = applyMove(traceBoard, entry.move);
    const nextIds = [...pieceIds];
    nextIds[to] = pieceIds[from];
    nextIds[from] = null;
    const nextSide = otherSide(entry.previousSide);
    trace.push({
      key: positionKey(nextBoard, nextSide),
      mover: entry.previousSide,
      moveKey: `${from}-${to}`,
      gaveCheck: isInCheck(nextBoard, nextSide),
      board: nextBoard,
      ids: nextIds,
    });
    traceBoard = nextBoard;
    pieceIds = nextIds;
  }
  const repetitionDecision = status.over ? null : adjudicateRepetition(trace, { includePending: true });
  const repetitionAdjudication = repetitionDecision?.over ? repetitionDecision : null;
  const quietMoveCount = consecutiveNoCaptureMoves(state.history);
  const noCaptureDraw = !status.over && !repetitionAdjudication && quietMoveCount >= 120
    ? { over: true, winner: null, reason: '连续120步未吃子，判和' }
    : null;
  const hadRepetitionPending = Boolean(state.repetitionPending);
  state.repetitionPending = !noCaptureDraw && repetitionDecision?.pending ? repetitionDecision : null;
  state.adjudication = repetitionAdjudication ?? noCaptureDraw;
  state.gameOver = status.over || Boolean(state.adjudication);
  if (!state.gameOver && state.repetitionPending && !hadRepetitionPending) toast(state.repetitionPending.reason);
  if (!state.gameOver && quietMoveCount === 110) toast('连续未吃子已达110步，再走10步将按自然限着判和。');
  state.jjGameAdapter?.onLocalMove({ move, mover, beforeHash, afterHash, origin });
  renderPlayBoard(); saveGame();
  if (state.gameOver) {
    state.aiVsAiRunning = false; clearTimeout(state.aiMoveTimer);
    const winner = state.adjudication?.winner ?? status.winner;
    const reason = state.adjudication?.reason ?? status.reason;
    if (winner) showCheckmateAnimation(winner);
    toast(winner ? `${names[winner]}胜：${reason}` : `和棋：${reason}`);
    renderPlayBoard(); return;
  }
  if (deferAi) return;
  const mode = $('#mode-select').value; const userSide = $('#side-select').value;
  if (mode === 'ai-vs-ai' && state.aiVsAiRunning) queueAiMove();
  else if (mode === 'ai' && state.side !== userSide) await scheduleAiMove();
  else if (state.pikafish?.ready) void requestPikafishAnalysis();
}

function queueAiMove() {
  clearTimeout(state.aiMoveTimer);
  state.aiMoveTimer = setTimeout(() => {
    state.aiMoveTimer = null;
    if ($('#mode-select').value === 'ai-vs-ai' && state.aiVsAiRunning && !state.gameOver) void scheduleAiMove();
  }, 250);
}

function toggleAiVsAi() {
  if ($('#mode-select').value !== 'ai-vs-ai' || state.gameOver) return;
  state.aiVsAiRunning = !state.aiVsAiRunning;
  clearTimeout(state.aiMoveTimer); state.aiMoveTimer = null;
  if (state.aiVsAiRunning) {
    if (state.pikafish?.ready) void scheduleAiMove();
    else if (!$('#pikafish-start').disabled) void startPikafish();
  } else {
    if (state.aiBusy) state.pikafish?.stop();
  }
  renderPlayBoard();
}

async function scheduleAiMove() {
  if (jjAutoConnectRequested && !state.jjGameAdapter?.ready) return;
  const bridgeMove = Boolean(state.jjGameAdapter?.ready);
  if (bridgeMove && (state.jjGameAdapter.autoPaused || jjNewGameRunning || jjEngineStarting
    || state.jjGameAdapter.pendingMove || state.side !== state.jjGameAdapter.mapping.chessAISide)) return;
  const generation = jjAiGeneration;
  const searchPosition = positionKey(state.board, state.side);
  if (state.aiBusy || state.gameOver) return;
  const aiVsAi = $('#mode-select').value === 'ai-vs-ai';
  if (aiVsAi && !state.aiVsAiRunning) return;
  if (aiVsAi && !state.pikafish?.ready) {
    renderPlayBoard();
    if (!$('#pikafish-start').disabled) void startPikafish();
    return;
  }
  const searchConfig = getPikafishSearchConfig($('#pikafish-depth')?.value ?? '16');
  const controller = new AbortController();
  // Preserve explicit movetime (including 30 s). The existing watchdog now
  // really cancels stalled linked searches, without capping ordinary play.
  const deadlineMs = Math.max(20_000, (searchConfig.moveTime ?? 0) + 2_000);
  const timeout = bridgeMove || !state.pikafish?.ready
    ? setTimeout(() => controller.abort('search-deadline'), deadlineMs) : null;
  if (bridgeMove) jjAiController = controller;
  state.aiBusy = true; renderPlayBoard();
  let move;
  try {
    if (state.pikafish?.ready) {
      const uciMove = await requestPikafishAnalysis({ multiPv: 1, forMove: true, signal: controller.signal, searchConfig });
      if (/^[a-i][0-9][a-i][0-9]$/.test(uciMove)) { const iccs = engineMoveToICCS(uciMove); move = { from: fromICCS(iccs.slice(0, 2)), to: fromICCS(iccs.slice(2, 4)) }; }
    } else if (!aiVsAi) {
      const result = await requestSuggestion({ board: state.board, side: state.side, moves: legalMoves(state.board, state.side), settings: state.settings, strength: 'max', signal: controller.signal });
      move = result.move;
    }
  } catch (error) {
    if (aiVsAi) {
      state.aiVsAiRunning = false;
    } else
    if ((!bridgeMove || !controller.signal.aborted) && state.settings.apiUrl && state.settings.apiKey && state.settings.model) {
      if (bridgeMove) {
        try { move = await chooseLocalMoveAsync(state.board, state.side, 'max', controller.signal); }
        catch (fallbackError) { if (!controller.signal.aborted) console.warn('[AI fallback]', fallbackError); }
      } else move = await chooseLocalMoveAsync(state.board, state.side, 'max');
    }
  } finally {
    clearTimeout(timeout);
    if (jjAiController === controller) jjAiController = null;
  }
  state.aiBusy = false;
  if (bridgeMove && (generation !== jjAiGeneration
    || !state.jjGameAdapter?.ready || state.jjGameAdapter.autoPaused || jjNewGameRunning
    || searchPosition !== positionKey(state.board, state.side))) {
    renderPlayBoard();
    state.jjGameAdapter?.scheduleNextAiMove();
    return;
  }
  if (!bridgeMove && (state.jjBridge?.state === 'ready' || state.jjGameAdapter?.ready)) {
    renderPlayBoard();
    state.jjGameAdapter?.scheduleNextAiMove();
    return;
  }
  if (controller.signal.aborted) {
    if (bridgeMove && controller.signal.reason === 'search-deadline') {
      state.jjGameAdapter.pauseAutoPlay();
      renderJJAutoPause();
      toast('落子搜索超时，此着未发送；请点“继续”重新核验棋盘。');
    }
    renderPlayBoard();
    return;
  }
  if (aiVsAi && !state.aiVsAiRunning) { renderPlayBoard(); return; }
  if (move && legalMoves(state.board, state.side).some((candidate) => sameMove(candidate, move))) {
    if (jjReadOnlyMode) {
      if (state.jjGameAdapter?.ready) {
        const mover = state.side;
        const beforeHash = positionKey(state.board, mover);
        const afterBoard = applyMove(state.board, move);
        const afterHash = positionKey(afterBoard, otherSide(mover));
        state.jjGameAdapter.onLocalMove({ move, mover, beforeHash, afterHash, origin: 'ai' });
        toast(`只读验证：AI 已计算 ${toICCS(move.from)}-${toICCS(move.to)}，未执行落子`);
      } else {
        toast('只读验证：AI 着法未执行，因为 JJ 棋盘尚未完成同步');
      }
      renderPlayBoard();
      return;
    }
    await playMove(move, { origin: 'ai' });
  }
  else {
    if (aiVsAi) state.aiVsAiRunning = false;
    renderPlayBoard(); toast('AI 未能提供合法着法');
  }
}

function undoMove() {
  if (!state.history.length || state.aiBusy) return;
  hideCheckmateAnimation();
  if ($('#mode-select').value === 'ai-vs-ai') { state.aiVsAiRunning = false; clearTimeout(state.aiMoveTimer); state.aiMoveTimer = null; }
  let count = 1;
  if ($('#mode-select').value === 'ai' && state.history.at(-1).previousSide !== $('#side-select').value && state.history.length > 1) count = 2;
  while (count-- && state.history.length) {
    const last = state.history.pop(); state.board = last.previousBoard; state.side = last.previousSide;
  }
  state.gameOver = false; state.adjudication = null; state.repetitionPending = null; state.selectedSquare = null; renderPlayBoard(); saveGame();
  if (state.pikafish?.ready) void requestPikafishAnalysis();
}

function resetEngineAnalyses() {
  state.pikafish?.stop();
  state.engineAnalyses = { red: null, black: null };
  state.engineAnalysisTask = null;
  state.engineAnalysisTarget = null;
  const button = $('#pikafish-analyze');
  if (button) { button.disabled = !state.pikafish?.ready; button.textContent = '重新分析'; }
}

function cancelJJAutoSearch() {
  jjAiGeneration += 1;
  clearTimeout(state.aiMoveTimer);
  state.aiMoveTimer = null;
  jjAiController?.abort();
  if (state.aiBusy) state.pikafish?.stop();
}

function finishJJRecheck() {
  if (jjRecheck) clearTimeout(jjRecheck.timer);
  jjRecheck = null;
}

function continueJJGame() {
  const adapter = state.jjGameAdapter;
  const gameID = adapter?.lastSnapshot?.gameID;
  if (!adapter?.ready || !gameID || state.jjBridge?.state !== 'ready' || jjNewGameRunning
    || jjRecheck || adapter.applyingExternal || adapter.pendingMove || state.jjBridge.pendingMove) return;
  adapter.pauseAutoPlay();
  cancelJJAutoSearch();
  const timer = setTimeout(() => {
    finishJJRecheck();
    renderJJAutoPause();
    $('#jj-bridge-detail').textContent = '核验超时：仍未确认当前棋盘，自动落子保持暂停。请保持 JJ 棋盘完整可见，再点“继续”。';
  }, 20000);
  const observedAt = state.jjBridge.latestSnapshot?.observedAt ?? adapter.lastSnapshot.observedAt;
  jjRecheck = { gameID, observedAt, timer, accepted: false };
  try {
    state.jjBridge.sendBusiness('jj.recheck', { gameID });
    renderJJAutoPause();
  } catch (error) {
    finishJJRecheck();
    renderJJAutoPause();
    $('#jj-bridge-detail').textContent = '联动操作失败，请在确认棋盘后重试。';
  }
}

function renderJJAutoPause() {
  const button = $('#jj-auto-pause');
  if (!button) return;
  const adapter = state.jjGameAdapter;
  const ready = Boolean(adapter?.ready && state.jjBridge?.state === 'ready');
  const draining = Boolean(adapter?.autoPaused && (adapter.pendingMove || state.jjBridge?.pendingMove));
  button.textContent = draining ? '暂停中…' : '暂停';
  const resume = $('#jj-continue');
  resume.disabled = !ready || jjNewGameRunning || Boolean(jjRecheck || adapter?.applyingExternal || adapter?.pendingMove || state.jjBridge?.pendingMove);
  resume.textContent = jjRecheck ? '核验中…' : '继续';
  button.disabled = !ready || jjNewGameRunning || Boolean(adapter?.autoPaused);
  button.setAttribute('aria-pressed', String(Boolean(adapter?.autoPaused)));
  if (ready && adapter.autoPaused && !jjNewGameRunning && $('#jj-bridge-panel').dataset.state === 'ready') {
    $('#jj-bridge-status').textContent = '已连接';
    $('#jj-bridge-detail').textContent = jjRecheck
      ? '正在重新识别同一局的棋盘；核验成功前不发送着法。'
      : draining ? '已禁止发送新着法；请等待已发出的这一着完成后再接手 JJ。'
        : '可以在 JJ 手动对弈，棋盘继续同步；点击“继续”恢复自动落子。';
  }
}

function toggleJJAutoPause() {
  const adapter = state.jjGameAdapter;
  if (!adapter?.ready || jjNewGameRunning) return;
  adapter.pauseAutoPlay();
  cancelJJAutoSearch();
  renderJJAutoPause();
}

function installJJBridgePanel() {
  if ($('#jj-bridge-panel')) return;
  const panel = document.createElement('section');
  panel.id = 'jj-bridge-panel';
  panel.className = 'panel jj-bridge-panel';
  panel.innerHTML = `<div class="panel-title"><div class="inline-panel-title"><h2>JJ 本机联动</h2><span id="jj-bridge-status" class="muted" role="status" aria-live="polite">未连接</span></div><span class="engine-badge">LOCAL</span></div><div class="jj-bridge-new-game-controls"><div class="jj-new-game-actions" role="group" aria-label="选择你在 JJ 的执方"><button class="secondary-button" type="button" data-jj-new-game-side="red">红方</button><button class="secondary-button" type="button" data-jj-new-game-side="black">黑方</button><button id="jj-auto-pause" class="secondary-button" type="button" aria-pressed="false" disabled>暂停</button></div></div><p id="jj-bridge-detail" class="jj-bridge-detail">配对令牌由本机服务安全提供，无需手动输入。</p>`;
  const newGameButtons = [...panel.querySelectorAll('[data-jj-new-game-side]')];
  for (const button of newGameButtons) {
    button.disabled = !jjAutoConnectRequested || !jjLaunchNonce;
    button.title = button.disabled ? '请先通过 ./start_jj.sh 启动本机联动' : 'JJ 中已手动开始新一局后，点击你在 JJ 执的一方';
  }
  const enginePanel = $('#pikafish-panel');
  if (enginePanel) enginePanel.after(panel);
  else $('.game-sidebar').prepend(panel);
}

function loadJJBridgeResumeState() {
  try {
    const legacy = sessionStorage.getItem(JJ_BRIDGE_RESUME_KEY);
    const stored = localStorage.getItem(JJ_BRIDGE_RESUME_KEY) ?? legacy;
    const value = JSON.parse(stored ?? 'null');
    if (value && !localStorage.getItem(JJ_BRIDGE_RESUME_KEY)) {
      localStorage.setItem(JJ_BRIDGE_RESUME_KEY, JSON.stringify(value));
    }
    return value && typeof value === 'object' ? value : null;
  } catch {
    return null;
  }
}

function saveJJBridgeResumeState(value) {
  try {
    if (!value?.reconnectToken) {
      localStorage.removeItem(JJ_BRIDGE_RESUME_KEY);
      sessionStorage.removeItem(JJ_BRIDGE_RESUME_KEY);
      return;
    }
    localStorage.setItem(JJ_BRIDGE_RESUME_KEY, JSON.stringify({ ...value, launchNonce: jjLaunchNonce }));
  } catch { /* The in-memory session remains usable when storage is unavailable. */ }
}

function clearJJBridgeResumeState() {
  try {
    localStorage.removeItem(JJ_BRIDGE_RESUME_KEY);
    sessionStorage.removeItem(JJ_BRIDGE_RESUME_KEY);
  } catch { /* Ignore unavailable storage. */ }
}

function ensureJJBridgeControlChannel() {
  if (typeof BroadcastChannel !== 'function') return;
  try {
    if (!jjBridgeControlChannel) {
      jjBridgeControlChannel = new BroadcastChannel('chuhe-jj-bridge-control-v1');
      jjBridgeControlChannel.addEventListener('message', (event) => {
        const message = event.data;
        if (message?.type !== 'launch-takeover'
          || typeof message.launchNonce !== 'string'
          || !message.launchNonce
          || message.launchNonce === jjLaunchNonce) return;
        jjAutoReconnectEnabled = false;
        jjAutoConnectRunning = false;
        if (jjReconnectTimer) clearTimeout(jjReconnectTimer);
        jjReconnectTimer = null;
        if (jjBridgeLockWaitTimer) clearTimeout(jjBridgeLockWaitTimer);
        jjBridgeLockWaitTimer = null;
        state.jjBridge?.disconnect('superseded-by-new-launch');
        state.jjGameAdapter?.reset();
        releaseJJBridgeTabOwnership();
        renderJJBridgeStatus({ state: 'disconnected', text: '新一轮 JJ 联动已接管此棋盘' });
        $('#jj-bridge-detail').textContent = '此标签页已让出联动控制权；请使用最新自动打开的 Chess 页面。';
      });
    }
  } catch (error) {
    console.warn('[JJ bridge] unable to initialize cross-tab control:', error);
  }
}

function announceJJLaunchTakeover() {
  ensureJJBridgeControlChannel();
  if (!jjLaunchNonce || !jjBridgeControlChannel) return;
  try {
    jjBridgeControlChannel.postMessage({ type: 'launch-takeover', launchNonce: jjLaunchNonce });
  } catch (error) {
    console.warn('[JJ bridge] unable to announce launch takeover:', error);
  }
}

async function acquireJJBridgeTabOwnership({ steal = false } = {}) {
  if (jjBridgeTabLockHeld) return true;
  if (!navigator.locks?.request) {
    $('#jj-bridge-status').textContent = '当前浏览器不支持单页面联动锁';
    $('#jj-bridge-detail').textContent = '为避免两个 Chess 页面争用同一重连令牌，本机联动需要支持 Web Locks 的浏览器。';
    return false;
  }
  if (jjBridgeTabLockPromise) return jjBridgeTabLockPromise;

  jjBridgeTabLockPromise = new Promise((resolve) => {
    let settled = false;
    const lockOptions = { mode: 'exclusive' };
    if (steal) lockOptions.steal = true;
    else lockOptions.ifAvailable = true;
    navigator.locks.request('chuhe-jj-bridge-owner-v1', lockOptions, async (lock) => {
      if (!lock) {
        settled = true;
        resolve(false);
        return;
      }
      jjBridgeTabLockHeld = true;
      settled = true;
      resolve(true);
      await new Promise((release) => { jjBridgeTabLockRelease = release; });
      jjBridgeTabLockRelease = null;
      jjBridgeTabLockHeld = false;
    }).catch((error) => {
      if (!settled) resolve(false);
      console.error('[JJ bridge] unable to acquire the single-tab lock:', error);
    });
  }).finally(() => {
    jjBridgeTabLockPromise = null;
  });
  return jjBridgeTabLockPromise;
}

window.addEventListener('pagehide', () => {
  releaseJJBridgeTabOwnership();
  jjBridgeControlChannel?.close();
  jjBridgeControlChannel = null;
});

function releaseJJBridgeTabOwnership() {
  const release = jjBridgeTabLockRelease;
  jjBridgeTabLockRelease = null;
  release?.();
}

function renderJJBridgeStatus(status) {
  const panel = $('#jj-bridge-panel');
  if (!panel) return;
  panel.dataset.state = status.state;
  const labels = {
    idle: '未连接', connecting: '正在连接', pairing: '正在验证', 'awaiting-sync': '正在同步',
    'awaiting-ready': '正在核验', ready: '已连接', paused: '已暂停',
    disconnected: '未连接', error: '连接异常', 'owned-by-other-tab': '其他页面正在联动',
  };
  $('#jj-bridge-status').textContent = labels[status.state] ?? '未连接';
  const client = state.jjBridge;
  if (status.state !== 'ready') {
    finishJJRecheck();
    const wasControlling = Boolean(state.jjGameAdapter?.ready);
    if (wasControlling) cancelJJAutoSearch();
    state.jjGameAdapter?.reset();
    if (wasControlling) renderPlayBoard();
  }
  const connect = $('#jj-bridge-connect');
  const disconnect = $('#jj-bridge-disconnect');
  const active = ['connecting', 'pairing', 'awaiting-sync', 'awaiting-ready', 'ready', 'paused'].includes(status.state);
  connect.disabled = active || status.state === 'connecting' || status.state === 'owned-by-other-tab';
  connect.textContent = client?.reconnectToken && ['disconnected', 'error'].includes(status.state) ? '重连' : '自动连接';
  disconnect.hidden = !active;
  if (status.state === 'ready') {
    const mapping = state.jjBridgeMapping;
    const snapshot = state.jjBridgeSnapshot;
    if (mapping && snapshot) {
      $('#jj-bridge-detail').textContent = `JJ ${mapping.jjUserSide === 'red' ? '红方' : '黑方'} · Chess ${mapping.chessUserSide === 'red' ? '红方' : '黑方'} · AI 应手将发送到 JJ`;
    }
  } else if (status.state === 'disconnected' || status.state === 'error') {
    $('#jj-bridge-detail').textContent = '连接已中断；重连后会重新核对完整棋盘。';
  }
  renderJJAutoPause();
}

function installJJBridgeClient() {
  if (state.jjBridge) return state.jjBridge;
  let client;
  try {
    client = new JJBridgeClient({
      resumeState: (() => {
        const saved = loadJJBridgeResumeState();
        return jjLaunchNonce && saved?.launchNonce !== jjLaunchNonce ? null : saved;
      })(),
      onResumeState: saveJJBridgeResumeState,
    });
  }
  catch (error) {
    $('#jj-bridge-status').textContent = '联动暂不可用';
    $('#jj-bridge-connect').disabled = true;
    return null;
  }
  state.jjBridge = client;
  state.jjGameAdapter = new JJGameAdapter({
    getGame: () => ({ board: [...state.board], side: state.side, history: state.history, gameOver: state.gameOver }),
    getMode: () => $('#mode-select').value,
    getUserSide: () => $('#side-select').value,
    sendChessMove: (request) => client.sendChessMove(request),
    applyExternalMove: async (move) => playMove(move, { origin: 'jj', deferAi: true }),
    scheduleAiMove: () => { if (!state.gameOver) void scheduleAiMove(); },
    adoptPosition: async ({ snapshot }) => {
      state.board = snapshot.board.slice();
      state.side = snapshot.sideToMove;
      state.history = [];
      state.gameOver = gameStatus(state.board, state.side).over;
      state.adjudication = null;
      state.repetitionPending = null;
      state.selectedSquare = null;
      renderPlayBoard();
      saveGame();
    },
    onFault: (error) => {
      jjLastAdapterFault = error.message;
      toast(`JJ 联动已暂停：${error.message}`);
      $('#jj-bridge-detail').textContent = `联动校验失败：请检查两端棋盘。已暂停棋步同步，但保留 WebSocket，避免反复断开和重连。请先核对两边棋盘，再手动重新同步。`;
      renderJJBridgeStatus({ state: 'paused', text: `联动已暂停：${error.message}` });
      console.error('[JJ bridge] adapter fault; protocol session will be paused without closing WebSocket:', error);
      try {
        if (client.state === 'ready') client.pause(`adapter-fault:${error.message}`);
      } catch (pauseError) {
        console.error('[JJ bridge] unable to pause protocol session:', pauseError);
      }
    },
  });
  let bridgeEverReady = false;
  client.on('status', renderJJBridgeStatus);
  client.on('paired', () => {
    jjBridgePairingToken = '';
    $('#jj-bridge-detail').textContent = '身份已验证，正在读取 JJ 当前完整棋盘。';
    const port = Number($('#jj-bridge-port').value);
    state.settings = { ...state.settings, jjBridgePort: port };
    saveSettings(state.settings).catch(() => {});
  });
  client.on('ready', ({ snapshot, mapping }) => {
    bridgeEverReady = true;
    jjLastAdapterFault = '';
    jjReconnectAttempts = 0;
    if (jjReconnectTimer) clearTimeout(jjReconnectTimer);
    jjReconnectTimer = null;
    const previousSnapshot = state.jjBridgeSnapshot;
    // A manually connected linked game can inherit a local preview. Stop it
    // before scheduling the linked position; no preview is queued thereafter.
    if (!state.jjGameAdapter.ready && state.engineAnalysisTask) state.pikafish?.stop();
    if (jjAutoConnectRequested) {
      $('#mode-select').value = 'ai';
      $('#side-select').value = mapping.chessUserSide;
      state.playFlipped = mapping.jjUserSide === 'black';
    }
    state.jjBridgeSnapshot = snapshot;
    state.jjBridgeMapping = mapping;
    renderJJBridgeStatus({ state: 'ready', text: `已同步 · JJ ${mapping.jjUserSide === 'red' ? '红方' : '黑方'}` });
    if ((!moveAudio || moveAudio.state !== 'running') && !audioUnlockHintShown) {
      audioUnlockHintShown = true;
      toast('浏览器尚未启用走子音效；请在 Chess 页面点击一次，之后自动对弈即可播放声音。');
    }
    void state.jjGameAdapter.onReady({ snapshot, mapping, previousSnapshot }).then((result) => {
      if (result.matched) renderPlayBoard();
      renderJJAutoPause();
    });
  });
  client.on('recheck-status', ({ gameID, reason }) => {
    if (!jjRecheck || jjRecheck.gameID !== gameID) return;
    if (reason === 'checking') jjRecheck.accepted = true;
    else {
      finishJJRecheck();
      renderJJAutoPause();
      $('#jj-bridge-detail').textContent = '当前联动正在处理其他操作，请稍后再点“继续”。';
    }
  });
  client.on('snapshot', ({ snapshot, mapping }) => {
    bridgeEverReady = true;
    state.jjBridgeSnapshot = snapshot;
    state.jjBridgeMapping = mapping;
    renderJJBridgeStatus({ state: 'ready', text: `已同步 · ${snapshot.gameID}` });
    const check = jjRecheck;
    void state.jjGameAdapter.onSnapshot({ snapshot, mapping }).then(() => {
      if (check?.accepted && jjRecheck === check && check.gameID === snapshot.gameID
        && snapshot.observedAt > check.observedAt && !jjNewGameRunning) {
        finishJJRecheck();
        if (state.jjGameAdapter.resumeAutoPlay()) {
          renderJJBridgeStatus({ state: 'ready', text: '已核验当前棋盘，继续本局' });
        }
      }
      renderJJAutoPause();
    });
  });
  client.on('move-accepted', () => {
    $('#jj-bridge-detail').textContent = 'AI 着法已提交，等待 JJ 棋盘确认。';
    renderJJAutoPause();
  });
  client.on('move-confirmed', () => {
    if (state.jjBridgeMapping) renderJJBridgeStatus({ state: 'ready', text: `已同步 · JJ ${state.jjBridgeMapping.jjUserSide === 'red' ? '红方' : '黑方'}` });
  });
  client.on('move-interrupted', () => toast('JJ 联动着法未完成，已暂停自动走子'));
  client.on('paused', ({ reason }) => {
    if (!jjLastAdapterFault) jjLastAdapterFault = reason;
    renderJJBridgeStatus({ state: 'paused', text: `联动会话已暂停：${reason}` });
    $('#jj-bridge-detail').textContent = '会话已暂停；请先核对两端棋盘，再从设置重新连接。';
  });
  client.on('error', () => {
    toast('JJ 联动连接异常，请检查设置。');
    if (jjAutoReconnectEnabled) scheduleJJBridgeReconnect();
  });
  client.on('socket-closed', ({ reason }) => {
    if (bridgeEverReady) {
      renderJJBridgeStatus({ state: 'disconnected', text: '此前已配对并完成棋盘同步；当前连接中断，正在恢复' });
      $('#jj-bridge-detail').textContent = '联动连接中断，正在恢复已配对会话。';
    } else {
      $('#jj-bridge-detail').textContent = '配对尚未完成，正在重试。';
    }
    if (reason !== 'user-disconnect' && jjAutoReconnectEnabled) scheduleJJBridgeReconnect();
  });
  client.on('socket-error', () => {
    $('#jj-bridge-detail').textContent = '联动通信中断，正在等待连接恢复。';
  });
  if (client.reconnectToken) {
    renderJJBridgeStatus({ state: 'disconnected', text: '可恢复上次联动会话' });
  }
  return client;
}

function scheduleJJBridgeReconnect() {
  if (!jjAutoReconnectEnabled || jjAutoConnectRunning || jjReconnectTimer) return;
  const delay = Math.min(250 * (2 ** Math.min(jjReconnectAttempts, 4)), 3000);
  jjReconnectAttempts += 1;
  $('#jj-bridge-detail').textContent = `联动连接已中断；${Math.ceil(delay / 1000)} 秒后自动重连，并重新核对完整棋盘（第 ${jjReconnectAttempts} 次）。`;
  jjReconnectTimer = setTimeout(async () => {
    jjReconnectTimer = null;
    const client = state.jjBridge;
    if (!jjAutoReconnectEnabled || !client || client.socket
      || ['connecting', 'pairing', 'awaiting-sync', 'awaiting-ready', 'ready'].includes(client.state)) return;
    const connected = await connectJJBridge();
    if (!connected && jjAutoReconnectEnabled) scheduleJJBridgeReconnect();
  }, delay);
}

async function discoverJJBridgePairing() {
  try {
    const pairingUrl = jjLaunchNonce
      ? `./api/jj-bridge-pairing?nonce=${encodeURIComponent(jjLaunchNonce)}`
      : './api/jj-bridge-pairing';
    const response = await fetch(pairingUrl, { cache: 'no-store' });
    if (!response.ok) return null;
    const pairing = await response.json();
    if (pairing?.available !== true
      || !Number.isInteger(pairing.port)
      || pairing.port < 1024
      || pairing.port > 65535
      || !/^[0-9a-f]{64}$/.test(pairing.pairingToken ?? '')) {
      return null;
    }
    $('#jj-bridge-port').value = String(pairing.port);
    jjBridgePairingToken = pairing.pairingToken;
    $('#jj-bridge-detail').textContent = '已发现本机联动服务，正在自动配对…';
    $('#jj-bridge-connect').textContent = '重新连接';
    return pairing;
  } catch {
    return null;
  }
}

async function connectJJBridge() {
  if (jjBridgeConnectPromise) return jjBridgeConnectPromise;
  const attempt = (async () => {
    if (!await acquireJJBridgeTabOwnership()) {
      $('#jj-bridge-status').textContent = '另一个 Chess 页面正在保持联动';
      $('#jj-bridge-detail').textContent = '为防止同一 JJ 棋盘被重复点击，只有持有本机联动锁的页面可以连接。关闭另一个 Chess 联动页面后会自动接管。';
      return false;
    }
    const client = installJJBridgeClient();
    if (!client) return false;
    if (client.socket || ['connecting', 'pairing', 'awaiting-sync', 'awaiting-ready', 'ready', 'paused'].includes(client.state)) {
      return true;
    }
    let pairingToken = jjBridgePairingToken;
    const discovered = await discoverJJBridgePairing();
    if (discovered) pairingToken = jjBridgePairingToken;
    const port = Number($('#jj-bridge-port').value);
    if (!Number.isInteger(port) || port < 1024 || port > 65535) {
      toast('联动端口必须在 1024–65535 之间');
      return false;
    }
    if (!pairingToken && !client.reconnectToken) return false;
    try {
      if (pairingToken) clearJJBridgeResumeState();
      client.connect({
        url: `ws://127.0.0.1:${port}`,
        pairingToken,
        reconnectToken: pairingToken ? '' : client.reconnectToken ?? '',
      });
      return true;
    } catch (error) {
      toast('无法连接 JJ 联动，请检查本机联动设置。');
      return false;
    }
  })();
  jjBridgeConnectPromise = attempt;
  try {
    return await attempt;
  } finally {
    if (jjBridgeConnectPromise === attempt) jjBridgeConnectPromise = null;
  }
}

function applyJJNewGameSide(side) {
  $('#mode-select').value = 'ai';
  $('#side-select').value = side === 'red' ? 'black' : 'red';
  state.playFlipped = side === 'black';
  clearTimeout(state.aiMoveTimer);
  state.aiMoveTimer = null;
  hideCheckmateAnimation();
  resetEngineAnalyses();
  state.board = initialBoard();
  state.side = RED;
  state.history = [];
  state.gameOver = false;
  state.adjudication = null;
  state.repetitionPending = null;
  state.selectedSquare = null;
  state.jjBridgeSnapshot = null;
  state.jjBridgeMapping = null;
  state.jjGameAdapter?.reset();
  renderPlayBoard();
  saveGame();
}

function canAutoRematch(gameID = state.jjBridgeSnapshot?.gameID) {
  return Boolean(gameID && jjAutoConnectRequested && jjLaunchNonce && !jjReadOnlyMode
    && jjAutoReconnectEnabled && jjBridgeTabLockHeld && !jjNewGameRunning
    && !jjAutoConnectRunning && state.jjGameAdapter && !state.jjGameAdapter.autoPaused
    && ['ready', 'paused'].includes(state.jjBridge?.state)
    && state.jjBridgeSnapshot?.gameID === gameID);
}

async function checkJJAutoRematch() {
  if (jjRematchCheckRunning || !canAutoRematch()) return;
  jjRematchCheckRunning = true;
  const gameID = state.jjBridgeSnapshot.gameID;
  try {
    const response = await fetch(`./api/jj-bridge-rematch?nonce=${encodeURIComponent(jjLaunchNonce)}`, { cache: 'no-store' });
    if (!response.ok) return;
    const evidence = await response.json();
    if (evidence.gameID === gameID && canAutoRematch(gameID)) {
      await startJJNewGame('auto', gameID);
    } else if (evidence.visualStall?.gameID === gameID && !jjRecheck && canAutoRematch(gameID)
      && evidence.visualStall.frameObservedAt > state.jjBridgeSnapshot.observedAt) {
      $('#jj-bridge-status').textContent = '棋盘识别未通过，正在重新核验';
      $('#jj-bridge-detail').textContent = '楚河保留最后确认的棋盘，不会猜走法。若 JJ 有遮罩，请先关闭，并保持棋盘可见。';
    }
  } catch (error) {
    console.warn('[JJ rematch] result check failed:', error);
  } finally {
    jjRematchCheckRunning = false;
  }
}

async function waitForJJNewGameStatus(statusUrl, automatic, observe) {
  // The launcher owns the retry/cancel state. Automatic polling must not
  // abandon a valid in-progress request and submit a second transition.
  for (let attempt = 0; automatic || attempt < 1200; attempt += 1) {
    const response = await fetch(statusUrl, { cache: 'no-store' });
    if (!response.ok) throw new Error(`无法读取新局状态（HTTP ${response.status}）`);
    const status = await response.json();
    observe(status);
    if (status.state === 'failed') throw new Error(status.message || '新局启动失败');
    if (status.state === 'ready') return status;
    await new Promise((resolve) => setTimeout(resolve, automatic && attempt >= 20 ? 1000 : 250));
  }
  throw new Error('等待新局启动超时；请检查 .runtime/jj-bridge.log');
}

async function startJJNewGame(side, rematchGameID = null) {
  if (!jjLaunchNonce || !jjAutoConnectRequested) {
    $('#jj-bridge-detail').textContent = '请先通过 ./start_jj.sh 启动 JJ 本机联动。';
    return;
  }
  const automatic = side === 'auto';
  if ((!automatic && side !== 'red' && side !== 'black') || jjNewGameRunning) return;
  if (automatic && !canAutoRematch(rematchGameID)) return;
  if (jjAutoConnectRunning) {
    toast('正在完成初次联动，请等待棋盘同步。');
    return;
  }
  state.jjGameAdapter?.pauseAutoPlay();
  cancelJJAutoSearch();
  if (!automatic && (state.jjGameAdapter?.pendingMove || state.jjBridge?.pendingMove)) {
    renderJJAutoPause();
    toast('上一着已发送；请等待确认后重新选择新局执方。');
    return;
  }
  finishJJRecheck();
  jjNewGameRunning = true;
  renderJJAutoPause();

  const hadActiveSession = Boolean(state.jjGameAdapter?.ready || state.jjBridge?.socket);
  const buttons = [...document.querySelectorAll('[data-jj-new-game-side]')];
  buttons.forEach((item) => { item.disabled = true; });
  jjAutoReconnectEnabled = false;
  if (jjReconnectTimer) clearTimeout(jjReconnectTimer);
  jjReconnectTimer = null;
  jjReconnectAttempts = 0;
  $('#jj-bridge-panel').dataset.state = 'connecting';
  $('#jj-bridge-status').textContent = '正在准备新一局…';
  $('#jj-bridge-detail').textContent = automatic ? '已检测到 JJ 局间切换，正在自动续局。'
    : `已选择 JJ ${side === 'red' ? '红方' : '黑方'}；正在请求本机启动器重新识别棋盘。`;

  try {
    const endpoint = `./api/jj-bridge-new-game?nonce=${encodeURIComponent(jjLaunchNonce)}`;
    const response = await fetch(endpoint, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(automatic ? { side, gameID: rematchGameID } : { side }),
      cache: 'no-store',
    });
    const result = await response.json().catch(() => ({}));
    if (!response.ok || result.accepted !== true || !/^[0-9a-f]{32}$/.test(result.requestID ?? '')) {
      throw new Error(result.error || `本机启动器拒绝请求（HTTP ${response.status}）`);
    }

    const statusUrl = `./api/jj-bridge-new-game-status?nonce=${encodeURIComponent(jjLaunchNonce)}&requestId=${encodeURIComponent(result.requestID)}`;
    let oldSessionStopped = false;
    const retireOldSession = () => {
      if (oldSessionStopped) return;
      // Keep the current session intact through Paddi preflight. Only release
      // it after the supervisor confirms that the new board passed validation.
      state.jjBridge?.disconnect('superseded-by-new-game');
      state.jjGameAdapter?.reset();
      clearJJBridgeResumeState();
      jjBridgePairingToken = '';
      oldSessionStopped = true;
    };
    const status = await waitForJJNewGameStatus(statusUrl, automatic, (status) => {
      if (status.state === 'restarting') retireOldSession();
      $('#jj-bridge-status').textContent = status.state === 'checking'
        ? '正在核验 JJ 画面' : status.state === 'restarting' ? '正在重启联动' : '正在准备新局';
      $('#jj-bridge-detail').textContent = '正在等待 JJ 启动器…';
    });
    if (!['red', 'black'].includes(status.side) || (!automatic && status.side !== side)) throw new Error('新局执方校验失败');
    const confirmedSide = status.side;
    retireOldSession();

    applyJJNewGameSide(confirmedSide);
    state.jjGameAdapter.autoPaused = false;
    jjNewGameRunning = false;
    jjAutoReconnectEnabled = true;
    jjReconnectAttempts = 0;
    const connected = await connectJJBridge();
    if (!connected) {
      scheduleJJBridgeReconnect();
      $('#jj-bridge-status').textContent = '新局已启动，正在重连';
      $('#jj-bridge-detail').textContent = 'JJ 新局已经通过视觉预检；Chess 正在重新配对并同步棋盘。';
    }
  } catch (error) {
    $('#jj-bridge-panel').dataset.state = 'error';
    $('#jj-bridge-status').textContent = '新局启动失败';
    $('#jj-bridge-detail').textContent = '当前不会发送新局棋步；确认 JJ 已进入新棋盘后可重试。';
    if (hadActiveSession && !automatic) {
      jjAutoReconnectEnabled = true;
      if (state.jjBridge?.state !== 'ready') scheduleJJBridgeReconnect();
    }
  } finally {
    jjNewGameRunning = false;
    buttons.forEach((item) => { item.disabled = !jjAutoConnectRequested || !jjLaunchNonce; });
    renderJJAutoPause();
  }
}

async function autoConnectJJBridgeFromStartup() {
  if (jjAutoConnectRunning) return;
  const params = new URLSearchParams(location.search);
  if (params.get('jjAutoConnect') !== '1') return;
  const jjSide = params.get('jjSide');
  if (jjSide !== 'red' && jjSide !== 'black' && jjSide !== 'auto') {
    $('#jj-bridge-detail').textContent = '自动连接参数无效，请重新运行 start_jj.sh。';
    return;
  }

  jjAutoConnectRunning = true;
  jjAutoReconnectEnabled = true;

  // Apply the JJ-side mapping before waiting for the browser lock. This makes
  // the Chess board orientation immediately reflect the real player side,
  // even when an older tab still owns the previous lock.
  $('#mode-select').value = 'ai';
  if (jjSide !== 'auto') {
    $('#side-select').value = jjSide === 'red' ? 'black' : 'red';
    state.playFlipped = jjSide === 'black';
  }
  clearTimeout(state.aiMoveTimer);
  state.aiMoveTimer = null;
  resetEngineAnalyses();
  state.board = initialBoard();
  state.side = RED;
  state.history = [];
  state.gameOver = false;
  state.adjudication = null;
  state.repetitionPending = null;
  state.selectedSquare = null;
  renderPlayBoard();
  saveGame();

  // Every new launcher nonce is a new authoritative Chess↔JJ session. Notify
  // upgraded tabs, force-acquire the Web Lock, and discard old reconnect
  // credentials before constructing this launch's WebSocket client.
  announceJJLaunchTakeover();
  if (jjLaunchNonce && loadJJBridgeResumeState()?.launchNonce !== jjLaunchNonce) clearJJBridgeResumeState();
  while (jjAutoReconnectEnabled && !jjBridgeTabLockHeld) {
    if (await acquireJJBridgeTabOwnership({ steal: Boolean(jjLaunchNonce) })) break;
    $('#jj-bridge-status').textContent = '等待另一个 Chess 页面释放联动锁';
    $('#jj-bridge-detail').textContent = '同一局棋只允许一个 Chess 页面持有连接。当前页面会持续等待，不会另建连接或抢用重连令牌。';
    await new Promise((resolve) => { jjBridgeLockWaitTimer = setTimeout(resolve, 1000); });
    jjBridgeLockWaitTimer = null;
  }
  if (!jjAutoReconnectEnabled || !jjBridgeTabLockHeld) {
    jjAutoConnectRunning = false;
    return;
  }

  $('#jj-bridge-detail').textContent = '正在自动发现本机视觉服务并建立安全配对…';
  const client = installJJBridgeClient();
  if (!client) {
    jjAutoConnectRunning = false;
    return;
  }

  // Keep trying until the protocol reaches READY, not merely until a TCP
  // socket opens. A one-shot pairing token may be consumed before the first
  // full-board sync, in which case the client must resume with its rotated
  // reconnect token instead of attempting to reuse the one-time grant.
  let lastAttempt = 0;
  for (let attempt = 0; attempt < 45 && jjAutoReconnectEnabled; attempt += 1) {
    if (client.state === 'ready') {
      jjAutoConnectRunning = false;
      return;
    }
    if (client.socket || ['connecting', 'pairing', 'awaiting-sync', 'awaiting-ready'].includes(client.state)) {
      await new Promise((resolve) => setTimeout(resolve, 500));
      continue;
    }
    const connected = await connectJJBridge();
    if (!connected && !client.reconnectToken && !jjBridgePairingToken) {
      $('#jj-bridge-detail').textContent = '正在等待 JJ 视觉服务发布有效配对信息…';
    }
    lastAttempt = attempt;
    const retryDelay = Math.min(500 * (2 ** Math.min(attempt, 2)), 2000);
    await new Promise((resolve) => setTimeout(resolve, retryDelay));
  }
  jjAutoConnectRunning = false;
  $('#jj-bridge-detail').textContent = `自动连接未完成（${lastAttempt + 1} 次尝试）。请检查 JJ 窗口及本机联动设置。`;
  if (jjAutoReconnectEnabled && client.state !== 'ready') scheduleJJBridgeReconnect();
}

function installEnginePanel() {
  if ($('#pikafish-panel')) return;
  const panel = document.createElement('section');
  panel.id = 'pikafish-panel';
  panel.className = 'panel engine-panel';
  panel.innerHTML = `<div class="panel-title"><div><div class="inline-panel-title"><h2>Pikafish 引擎</h2><button id="pikafish-upgrade" class="secondary-button" type="button">升级</button></div><span id="pikafish-status" class="muted" role="status">正在准备本地引擎…</span></div><span class="engine-badge">WASM</span></div><div class="engine-toolbar"><button id="pikafish-start" class="secondary-button">正在加载…</button><button id="pikafish-analyze" class="primary-button" disabled>分析局面</button><label class="engine-depth"><span>搜索</span><select id="pikafish-depth" aria-label="搜索方式"><optgroup label="按深度"><option value="12">快速 · 12 层</option><option value="16" selected>中速 · 16 层</option><option value="20">标准 · 20 层</option><option value="30">最强 · 30 层</option></optgroup><optgroup label="按时间"><option value="time:3000">限时 · 3 秒</option><option value="time:5000">限时 · 5 秒</option><option value="time:7000">限时 · 7 秒</option><option value="time:10000">限时 · 10 秒</option><option value="time:30000">限时 · 30 秒</option></optgroup></select></label></div><div class="engine-game-options"><label class="engine-game-option">对弈模式<select id="mode-select"><option value="local">本地双人</option><option value="ai" selected>用户 vs AI</option><option value="ai-vs-ai">AI vs AI</option></select></label><label class="engine-game-option">你执哪方<select id="side-select"><option value="red">红方</option><option value="black">黑方</option></select></label></div><div id="pikafish-lines" class="engine-lines"></div>`;
  $('.game-sidebar').prepend(panel);
  renderEngineLines();
}

function renderEngineLines() {
  const container = $('#pikafish-lines');
  if (!container) return;
  container.replaceChildren();
  const analysis = state.engineAnalyses[RED];
  if (!analysis) return;
  const current = analysis.position === positionKey(state.board, state.side);
  const section = document.createElement('section');
  section.className = 'engine-side-analysis red';
  const status = document.createElement('p'); status.className = 'engine-side-status'; status.textContent = analysis.status; section.append(status);
  const rows = document.createElement('div'); rows.className = 'engine-side-lines';
  const analysisSide = analysis.side ?? RED;
  for (const { line, move, notation: moveNotation } of engineCandidateMoves(analysis.lines, analysis.board, analysisSide)) {
    const row = document.createElement(current && $('#mode-select').value !== 'ai-vs-ai' ? 'button' : 'div');
    if (row instanceof HTMLButtonElement) row.type = 'button';
    row.className = `engine-line${current ? '' : ' historical'}`;
    const notation = document.createElement('strong'); notation.textContent = moveNotation;
    const score = document.createElement('span');
    score.textContent = line.score ? (line.score.type === 'mate' ? `杀棋 ${line.score.value}` : `${(line.score.value / 100).toFixed(2)} 分`) : '评估中';
    const depth = document.createElement('small'); depth.textContent = `深度 ${line.depth}`;
    row.append(notation, score, depth);
    if (current) row.addEventListener('click', async () => {
      if ($('#mode-select').value === 'ai-vs-ai' || state.gameOver || state.aiBusy || state.jjGameAdapter?.ready || analysis.position !== positionKey(state.board, state.side) || !legalMoves(state.board, analysisSide).some((candidate) => sameMove(candidate, move))) return;
      await playMove(move);
    });
    rows.append(row);
  }
  if (!rows.children.length) {
    const empty = document.createElement('p'); empty.className = 'move-empty';
    const positionMoves = legalMoves(analysis.board, analysisSide);
    empty.textContent = analysis.status === '分析中' ? '正在计算候选着法…' : positionMoves.length ? '暂无有效引擎候选着法（局面仍有合法着法）' : '该局面确实没有合法着法';
    rows.append(empty);
  }
  section.append(rows);
  container.append(section);
}

function getPikafishSearchConfig(value) {
  if (String(value).startsWith('time:')) {
    const moveTime = Number(String(value).slice(5));
    return { moveTime, label: `${moveTime / 1000}秒`, description: `每步限时 ${moveTime / 1000} 秒搜索` };
  }
  const depth = Number(value);
  return { depth, label: `${depth}层`, description: `${depth} 层深度搜索` };
}

function reservePikafishForJJ() {
  return jjAutoConnectRequested || Boolean(state.jjGameAdapter?.ready)
    || ['awaiting-sync', 'awaiting-ready', 'ready'].includes(state.jjBridge?.state);
}

function renderPikafishAnalyzeButton() {
  const button = $('#pikafish-analyze');
  if (!button) return;
  const reserved = reservePikafishForJJ();
  button.disabled = !state.pikafish?.ready || Boolean(state.engineAnalysisTask) || reserved;
  button.textContent = state.engineAnalysisTask ? '分析中…' : reserved ? '联动优先'
    : state.engineAnalysisTarget ? '重新分析' : '分析局面';
  button.title = reserved ? 'JJ 联动时只搜索需要落子的局面，避免占用用时。' : '';
}

async function requestPikafishAnalysis({ multiPv = 1, forMove = false, signal, searchConfig } = {}) {
  if (!state.pikafish?.ready || state.gameOver || signal?.aborted || (!forMove && reservePikafishForJJ())) return null;
  const board = [...state.board]; const side = state.side; const position = positionKey(board, side);
  const previousTarget = state.engineAnalysisTarget;
  if (previousTarget) {
    const previous = state.engineAnalyses[previousTarget.side];
    if (previous?.analysisId === previousTarget.analysisId && previous.status === '分析中') {
      previous.status = '局面更新，保留已得结果';
    }
  }
  searchConfig ??= getPikafishSearchConfig($('#pikafish-depth').value);
  const firstMove = state.history[0];
  const positionHistory = firstMove ? {
    board: firstMove.previousBoard,
    side: firstMove.previousSide,
    moves: state.history.map(({ move }) => move),
  } : { board, side, moves: [] };
  const task = state.pikafish.analyze(board, side, { ...searchConfig, multiPv, positionHistory, signal });
  const analysisId = task.analysisId;
  const analysis = { analysisId, board, side, position, ply: state.history.length, ...searchConfig, lines: [], status: '分析中' };
  state.engineAnalyses[side] = analysis;
  state.engineAnalysisTarget = { analysisId, side };
  state.engineAnalysisTask = task;
  renderEngineLines();
  renderPikafishAnalyzeButton();
  $('#pikafish-status').textContent = `${forMove ? '落子搜索' : '自动分析'} · ${names[side]}行棋 · ${searchConfig.label}`;
  try {
    const bestmove = await task;
    if (state.engineAnalyses[side]?.analysisId === analysisId && bestmove && bestmove !== '(none)' && !engineCandidateMoves(analysis.lines, board, side).length) {
      const fallback = { multipv: 1, depth: analysis.lines[0]?.depth ?? searchConfig.depth ?? 0, score: null, pv: [bestmove] };
      if (engineCandidateMoves([fallback], board, side).length) analysis.lines = [fallback];
    }
    if (state.engineAnalyses[side]?.analysisId === analysisId && analysis.status === '分析中') analysis.status = '分析完成';
    if (state.engineAnalysisTask === task) $('#pikafish-status').textContent = `分析完成 · ${names[side]}行棋`;
    return bestmove;
  } catch (error) {
    if (state.engineAnalyses[side]?.analysisId === analysisId && analysis.status === '分析中') analysis.status = error.name === 'AbortError' ? '已停止' : `分析失败：${error.message}`;
    if (state.engineAnalysisTask === task && error.name !== 'AbortError') $('#pikafish-status').textContent = `分析中断：${error.message}`;
    return null;
  } finally {
    if (state.engineAnalysisTask === task) {
      state.engineAnalysisTask = null;
      renderPlayBoard();
    }
  }
}

let pikafishStarting = false;
let pikafishUpgrading = false;

async function startPikafish({ automatic = false } = {}) {
  if (pikafishStarting || pikafishUpgrading) return;
  pikafishStarting = true;
  const button = $('#pikafish-start'); const status = $('#pikafish-status');
  if (jjAutoConnectRequested) jjEngineStarting = true;
  beginEngineDownloadNotice();
  button.disabled = true; button.textContent = '正在加载…';
  status.textContent = '正在下载并初始化引擎资源…';
  let analysisPaintPending = false;
  const engine = new PikafishEngine((message) => {
    updateEngineDownloadNotice(message);
    if (message.type === 'progress') {
      const assetName = { js: '引擎程序', wasm: 'WebAssembly', nnue: '棋力网络' }[message.asset] ?? '引擎资源';
      status.textContent = message.total
        ? `下载${assetName} ${Math.round(message.loaded / message.total * 100)}%`
        : `下载${assetName} ${(message.loaded / 1048576).toFixed(1)} MiB`;
    } else if (message.type === 'status') status.textContent = message.text;
    else if (message.type === 'analysis') {
      const analysis = state.engineAnalyses[message.side];
      if (state.pikafish === engine && analysis?.analysisId === message.analysisId) {
        analysis.lines = message.lines;
        if (!analysisPaintPending) {
          analysisPaintPending = true;
          requestAnimationFrame(() => {
            analysisPaintPending = false;
            if (state.pikafish === engine) renderPlayBoard();
          });
        }
      }
    } else if (message.type === 'runtime-error') {
      status.textContent = `引擎搜索失败：${message.message}`;
      button.disabled = false;
      button.textContent = '重试加载';
      $('#pikafish-analyze').disabled = true;
    }
  });
  try {
    await engine.start();
    jjEngineStarting = false;
    state.pikafish?.close(); state.pikafish = engine;
    finishEngineDownloadNotice();
    status.textContent = engine.version?.version ? `已就绪 · Pikafish ${engine.version.version}` : '已就绪 · Pikafish WebAssembly';
    $('#pikafish-analyze').disabled = false;
    button.textContent = '引擎已加载';
    renderPlayBoard();
    if (reservePikafishForJJ()) {
      state.jjGameAdapter?.scheduleNextAiMove();
    } else if ($('#mode-select').value === 'ai-vs-ai') {
      if (state.aiVsAiRunning) void scheduleAiMove();
    } else if ($('#mode-select').value === 'ai' && state.side !== $('#side-select').value) {
      void scheduleAiMove();
    } else void requestPikafishAnalysis();
  } catch (error) {
    jjEngineStarting = false;
    finishEngineDownloadNotice(error);
    engine.close(); button.disabled = false; button.textContent = '重试加载';
    status.textContent = `加载失败：${error.message}`;
    if ($('#mode-select').value === 'ai-vs-ai' && state.aiVsAiRunning) {
      state.aiVsAiRunning = false;
      renderPlayBoard();
    } else if ($('#mode-select').value === 'ai' && state.side !== $('#side-select').value) {
      void scheduleAiMove();
    }
    if (!automatic) toast('Pikafish 加载失败，请查看引擎状态中的具体原因');
  } finally {
    pikafishStarting = false;
  }
}

async function upgradePikafish() {
  if (pikafishUpgrading) return;
  if (pikafishStarting || state.aiBusy || state.aiVsAiRunning || reservePikafishForJJ()) {
    toast('请等当前引擎任务结束后再升级');
    return;
  }
  const old = state.pikafish;
  const button = $('#pikafish-upgrade');
  const status = $('#pikafish-status');
  const previousStatus = status.textContent;
  pikafishUpgrading = true;
  button.disabled = true;
  button.textContent = '升级中…';
  let candidate;
  let analysisPaintPending = false;
  candidate = new PikafishEngine((message) => {
    if (pikafishUpgrading && message.type === 'status') status.textContent = message.text;
    if (state.pikafish !== candidate) return;
    if (message.type === 'analysis') {
      const analysis = state.engineAnalyses[message.side];
      if (analysis?.analysisId !== message.analysisId) return;
      analysis.lines = message.lines;
      if (analysisPaintPending) return;
      analysisPaintPending = true;
      requestAnimationFrame(() => {
        analysisPaintPending = false;
        if (state.pikafish === candidate) renderPlayBoard();
      });
    }
    if (message.type === 'runtime-error') {
      status.textContent = '引擎搜索失败，请重新加载';
      $('#pikafish-start').disabled = false;
      $('#pikafish-start').textContent = '重试加载';
      $('#pikafish-analyze').disabled = true;
    }
  });
  try {
    const newer = await candidate.start({ upgradeFrom: old?.version ?? {} });
    if (!newer) {
      toast('暂无更新的兼容版本，保留当前引擎');
      return;
    }
    const initial = initialBoard();
    const best = await candidate.analyze(initial, RED, { depth: 1, signal: AbortSignal.timeout(10000) });
    const bestICCS = best && engineMoveToICCS(best);
    const selected = bestICCS && { from: fromICCS(bestICCS.slice(0, 2)), to: fromICCS(bestICCS.slice(2, 4)) };
    const legal = selected && legalMoves(initial, RED).some((move) => sameMove(move, selected));
    if (!legal) throw new Error('新引擎未返回合法着法');
    if (state.pikafish !== old || state.aiBusy || state.aiVsAiRunning || reservePikafishForJJ()) {
      toast('检测到新的对弈任务，已保留当前引擎');
      return;
    }
    await candidate.saveUpgrade();
    if (state.pikafish !== old || state.aiBusy || state.aiVsAiRunning || reservePikafishForJJ()) {
      toast('新版已验证保存，下次启动生效');
      return;
    }
    state.pikafish = candidate;
    old?.close();
    resetEngineAnalyses();
    $('#pikafish-start').disabled = true;
    $('#pikafish-start').textContent = '引擎已加载';
    $('#pikafish-analyze').disabled = false;
    status.textContent = `已就绪 · ${candidate.version.version}`;
    renderPlayBoard();
    void requestPikafishAnalysis();
    toast('Pikafish 已升级');
  } catch {
    toast('暂未能升级，当前引擎未更改');
  } finally {
    if (state.pikafish !== candidate) {
      candidate.close();
      status.textContent = previousStatus;
    }
    pikafishUpgrading = false;
    button.disabled = false;
    button.textContent = '升级';
  }
}

async function analyzePikafish() {
  if (!state.pikafish || state.gameOver) return;
  await requestPikafishAnalysis();
}

function setView(view) {
  stopPlayback(); state.view = view;
  document.querySelectorAll('.nav-button').forEach((button) => button.classList.toggle('active', button.dataset.view === view));
  document.querySelectorAll('.view').forEach((node) => node.classList.toggle('active', node.id === `${view}-view`));
  $('#study-header-actions').hidden = view !== 'study';
  if (view === 'play') {
    renderPlayBoard();
    if (!jjBridgePairingToken && !jjAutoConnectRequested) void discoverJJBridgePairing();
  }
}

function bindEvents() {
  installEnginePanel();
  installJJBridgePanel();
  installJJBridgeClient();
  ensureJJBridgeControlChannel();
  $('#engine-download-close').addEventListener('click', () => {
    engineDownloadDismissed = true;
    $('#engine-download-banner').hidden = true;
  });
  document.addEventListener('pointerdown', unlockMoveAudio);
  document.addEventListener('keydown', unlockMoveAudio);
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden && moveAudio?.state === 'suspended') {
      moveAudio.resume().catch(() => {});
    }
  });
  document.querySelectorAll('.nav-button').forEach((button) => button.addEventListener('click', () => setView(button.dataset.view)));
  $('#import-file').addEventListener('change', (event) => importFile(event.target.files[0]));
  $('#import-folder').addEventListener('change', (event) => importXqfFolder(event.target.files));
  $('#convert-import').addEventListener('click', convertAndImport);
  $('#search-input').addEventListener('input', (event) => { state.query = event.target.value; renderLibrary(); });
  $('#export-button').addEventListener('click', exportRecords);
  $('#study-first').addEventListener('click', () => { stopPlayback(); state.studyPly = 0; renderStudyBoard(); });
  $('#study-prev').addEventListener('click', () => { stopPlayback(); stepStudy(-1); });
  $('#study-next').addEventListener('click', () => { stopPlayback(); stepStudy(1); });
  $('#study-last').addEventListener('click', () => { stopPlayback(); if (state.currentRecord) state.studyPly = state.currentRecord.moves.length; renderStudyBoard(); });
  $('#study-play').addEventListener('click', togglePlayback);
  $('#study-speed').addEventListener('input', (event) => {
    const seconds = Number(event.target.value) / 1000; $('#speed-value').value = `${Number.isInteger(seconds) ? seconds : seconds.toFixed(2)} 秒`;
    if (state.timer) { stopPlayback(); togglePlayback(); }
  });
  $('#study-flip').addEventListener('click', () => { state.studyFlipped = !state.studyFlipped; renderStudyBoard(); });
  $('#play-flip').addEventListener('click', () => { state.playFlipped = !state.playFlipped; renderPlayBoard(); });
  $('#jj-bridge-connect').addEventListener('click', () => {
    jjAutoReconnectEnabled = true;
    if (jjReconnectTimer) clearTimeout(jjReconnectTimer);
    jjReconnectTimer = null;
    void connectJJBridge();
  });
  $('#jj-continue').addEventListener('click', continueJJGame);
  $('#jj-auto-pause').addEventListener('click', toggleJJAutoPause);
  document.querySelectorAll('[data-jj-new-game-side]').forEach((button) => {
    button.addEventListener('click', () => { void startJJNewGame(button.dataset.jjNewGameSide); });
  });
  $('#jj-bridge-disconnect').addEventListener('click', () => {
    jjAutoReconnectEnabled = false;
    if (jjReconnectTimer) clearTimeout(jjReconnectTimer);
    jjReconnectTimer = null;
    if (jjBridgeLockWaitTimer) clearTimeout(jjBridgeLockWaitTimer);
    jjBridgeLockWaitTimer = null;
    jjReconnectAttempts = 0;
    state.jjBridge?.disconnect('user-disconnect');
    releaseJJBridgeTabOwnership();
  });
  $('#save-record-open').addEventListener('click', openSaveRecordDialog);
  $('#save-record-folder').addEventListener('change', (event) => {
    const newFolder = event.target.value === 'new';
    $('#save-record-new-folder-wrap').hidden = !newFolder;
    if (newFolder) $('#save-record-new-folder').focus();
  });
  $('#save-record-confirm').addEventListener('click', saveCurrentGameRecord);
  $('#undo-button').addEventListener('click', undoMove);
  $('#ai-vs-ai-toggle').addEventListener('click', toggleAiVsAi);
  $('#restart-button').addEventListener('click', () => {
    hideCheckmateAnimation();
    clearTimeout(state.aiMoveTimer); state.aiMoveTimer = null;
    state.aiVsAiRunning = $('#mode-select').value === 'ai-vs-ai';
    resetEngineAnalyses(); state.board = initialBoard(); state.side = RED; state.history = []; state.gameOver = false; state.adjudication = null; state.repetitionPending = null; state.selectedSquare = null; renderPlayBoard(); saveGame();
    if ($('#mode-select').value === 'ai-vs-ai') queueAiMove();
    else if ($('#mode-select').value === 'ai' && $('#side-select').value === 'black') scheduleAiMove();
    else if (state.pikafish?.ready) void requestPikafishAnalysis();
  });
  $('#mode-select').addEventListener('change', () => {
    hideCheckmateAnimation();
    clearTimeout(state.aiMoveTimer); state.aiMoveTimer = null;
    const mode = $('#mode-select').value;
    state.aiVsAiRunning = mode === 'ai-vs-ai' && !state.gameOver;
    state.selectedSquare = null;
    resetEngineAnalyses();
    renderPlayBoard(); saveGame();
    if (mode === 'ai-vs-ai' && state.aiVsAiRunning) queueAiMove();
    else if (mode === 'ai' && state.side !== $('#side-select').value && !state.gameOver) void scheduleAiMove();
    else if (state.pikafish?.ready && !state.gameOver) void requestPikafishAnalysis();
  });
  $('#side-select').addEventListener('change', () => { if ($('#mode-select').value === 'ai') { hideCheckmateAnimation(); resetEngineAnalyses(); state.board = initialBoard(); state.side = RED; state.history = []; state.gameOver = false; state.adjudication = null; state.repetitionPending = null; renderPlayBoard(); saveGame(); if ($('#side-select').value === 'black') scheduleAiMove(); else if (state.pikafish?.ready) void requestPikafishAnalysis(); } });
  $('#pikafish-start').addEventListener('click', startPikafish);
  $('#pikafish-upgrade').addEventListener('click', upgradePikafish);
  $('#pikafish-analyze').addEventListener('click', analyzePikafish);
  $('#pikafish-depth').addEventListener('change', () => { renderPlayBoard(); if (!state.aiBusy && state.pikafish?.ready) void requestPikafishAnalysis(); });
  $('#settings-button').addEventListener('click', openSettings);
  $('#clear-key').addEventListener('click', async () => { state.settings = { ...state.settings, apiKey: '' }; await saveSettings(state.settings); $('#api-key').value = ''; toast('本机 API 密钥已清除'); });
  $('#clear-data').addEventListener('click', async () => {
    if (!confirm('这会删除此浏览器中的导入棋谱、对局和设置，且无法恢复。建议先导出备份。继续吗？')) return;
    jjAutoReconnectEnabled = false;
    if (jjReconnectTimer) clearTimeout(jjReconnectTimer);
    jjReconnectTimer = null;
    if (jjBridgeLockWaitTimer) clearTimeout(jjBridgeLockWaitTimer);
    jjBridgeLockWaitTimer = null;
    jjAutoConnectRunning = false;
    releaseJJBridgeTabOwnership();
    state.jjBridge?.disconnect('user-disconnect'); clearJJBridgeResumeState();
    await recordRepository.clearAll(); state.records = []; state.currentRecord = null; state.history = []; state.board = initialBoard(); state.side = RED; state.gameOver = false; state.adjudication = null; state.repetitionPending = null; state.settings = {};
    renderLibrary(); renderStudyBoard(); renderPlayBoard(); $('#api-url').value = ''; $('#api-model').value = ''; $('#api-key').value = ''; toast('本机数据已清除');
  });
  $('#save-settings').addEventListener('click', async (event) => {
    event.preventDefault(); state.settings = { ...state.settings, apiUrl: $('#api-url').value.trim(), model: $('#api-model').value.trim(), apiKey: $('#api-key').value.trim() };
    await saveSettings(state.settings); $('#settings-dialog').close(); toast('设置已保存在本机浏览器');
  });
}

function openSettings() {
  $('#api-url').value = state.settings.apiUrl ?? ''; $('#api-model').value = state.settings.model ?? ''; $('#api-key').value = state.settings.apiKey ?? '';
  $('#settings-dialog').showModal();
}

async function initialize() {
  document.querySelector('[data-view="study"]').textContent = '棋谱复盘';
  document.querySelector('[data-view="play"]').textContent = 'AI 研究与对弈';
  bindEvents();
  setView('play');
  setupPwaInstall();
  if (jjAutoConnectRequested) void startPikafish({ automatic: true });
  try {
    const responses = await Promise.all([
      fetch('./data/records/modern-games.json'),
      fetch('./data/records/ancient-games.json'),
    ]);
    const catalogues = await Promise.all(responses.map((response) => response.ok ? response.json() : []));
    state.builtinRecords = catalogues.flat();
  } catch { toast('内置棋谱暂时无法读取'); }
  try {
    state.settings = await loadSettings();
    const savedBridgePort = Number(state.settings.jjBridgePort);
    if (Number.isInteger(savedBridgePort) && savedBridgePort >= 1024 && savedBridgePort <= 65535) {
      $('#jj-bridge-port').value = String(savedBridgePort);
    }
    const savedGame = await recordRepository.getState('active-game');
    if (savedGame?.board?.length === 90 && Array.isArray(savedGame.history)) {
      state.board = savedGame.board; state.side = savedGame.side; state.history = savedGame.history; state.gameOver = savedGame.gameOver; state.adjudication = savedGame.adjudication ?? null; state.repetitionPending = savedGame.repetitionPending ?? null;
      $('#mode-select').value = savedGame.mode ?? 'ai'; $('#side-select').value = savedGame.userSide ?? 'red';
    }
  } catch { $('#storage-status').textContent = '本地存储不可用'; }
  const startupParams = new URLSearchParams(location.search);
  if (startupParams.get('jjAutoConnect') === '1') {
    const startupJJSide = startupParams.get('jjSide');
    if (startupJJSide === 'red' || startupJJSide === 'black') {
      $('#mode-select').value = 'ai';
      $('#side-select').value = startupJJSide === 'red' ? 'black' : 'red';
    }
  }
  renderStudyBoard(); renderPlayBoard();
  // Start the engine before loading the large self-hosted game collection.
  // Fresh clones can contain tens of thousands of records, so catalogue I/O
  // must not hold engine initialization behind one huge API response.
  if (!jjAutoConnectRequested) void startPikafish({ automatic: true });
  void autoConnectJJBridgeFromStartup();
  if (jjAutoConnectRequested && !jjReadOnlyMode) setInterval(() => { void checkJJAutoRematch(); }, 1500);
  void refreshRecords();
  if ('serviceWorker' in navigator && location.protocol.startsWith('http')) {
    navigator.serviceWorker.register('./service-worker.js', { updateViaCache: 'none' }).catch(() => {});
  }
  void checkMobileAppUpdate();
}

initialize();
