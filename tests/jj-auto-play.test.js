import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';
import { initialBoard, positionKey, legalMoves, sameMove, applyMove, otherSide, fromICCS, toICCS } from '../src/rules.js';
import { engineMoveToICCS } from '../engine/pikafish/engine.js';

const app = await readFile(new URL('../src/app.js', import.meta.url), 'utf8');
const source = app.slice(app.indexOf('async function scheduleAiMove()'), app.indexOf('function undoMove()'))
  + app.slice(app.indexOf('function cancelJJAutoSearch()'), app.indexOf('function renderJJAutoPause()'))
  + app.slice(app.indexOf('function getPikafishSearchConfig('), app.indexOf('function reservePikafishForJJ('));

function makeHarness() {
  let resolveSearch;
  let searches = 0;
  const searchOptions = [];
  let fallbackSearches = 0;
  const moves = [];
  const adapter = { ready: true, autoPaused: false, pendingMove: null, mapping: { chessAISide: 'red' } };
  const state = {
    board: initialBoard(), side: 'red', history: [], aiBusy: false, gameOver: false,
    pikafish: { ready: true, stop() {} }, jjGameAdapter: adapter, settings: {},
  };
  const context = vm.createContext({
    state, jjAutoConnectRequested: true, jjReadOnlyMode: false, jjNewGameRunning: false,
    jjEngineStarting: false, jjAiGeneration: 0, jjAiController: null,
    positionKey, legalMoves, sameMove, applyMove, otherSide, fromICCS, toICCS, engineMoveToICCS,
    AbortController, setTimeout, clearTimeout, console,
    $: key => ({ value: key === '#pikafish-depth' ? '16' : 'ai' }), renderPlayBoard() {}, toast() {},
    requestPikafishAnalysis: (options) => { searches++; searchOptions.push(options); return new Promise((resolve) => { resolveSearch = resolve; }); },
    requestSuggestion: async () => { fallbackSearches++; return { move: legalMoves(state.board, state.side)[0] }; },
    playMove: async (move) => { moves.push(move); },
  });
  vm.runInContext(source, context);
  adapter.scheduleNextAiMove = () => {};
  return { context, state, adapter, moves, searchOptions, get searches() { return searches; },
    get fallbackSearches() { return fallbackSearches; }, resolve: (move) => resolveSearch(move) };
}

test('JJ waits for Pikafish initialization instead of launching a competing fallback search', async () => {
  const h = makeHarness();
  h.context.jjEngineStarting = true;
  h.state.pikafish = null;
  await h.context.scheduleAiMove();
  assert.equal(h.fallbackSearches, 0);
  h.context.jjEngineStarting = false;
  h.state.pikafish = { ready: true, stop() {} };
  const run = h.context.scheduleAiMove();
  assert.equal(h.searches, 1);
  h.resolve('a3a4');
  await run;
  assert.equal(h.moves.length, 1);
});

test('pause invalidates a late engine result even after immediate resume on the same board', async () => {
  const h = makeHarness();
  const run = h.context.scheduleAiMove();
  h.adapter.autoPaused = true;
  h.context.cancelJJAutoSearch();
  h.adapter.autoPaused = false;
  h.resolve('a3a4');
  await run;
  assert.equal(h.moves.length, 0);
  assert.equal(h.state.aiBusy, false);
  const next = h.context.scheduleAiMove();
  h.resolve('a3a4');
  await next;
  assert.equal(h.moves.length, 1);
});

test('paused, pending, new-game and wrong-turn states cannot start an automatic search', async () => {
  const h = makeHarness();
  h.adapter.autoPaused = true;
  await h.context.scheduleAiMove();
  h.adapter.autoPaused = false;
  h.adapter.pendingMove = { requestId: 'pending' };
  await h.context.scheduleAiMove();
  h.adapter.pendingMove = null;
  h.context.jjNewGameRunning = true;
  await h.context.scheduleAiMove();
  h.context.jjNewGameRunning = false;
  h.state.side = 'black';
  await h.context.scheduleAiMove();
  assert.equal(h.searches, 0);
  assert.equal(h.moves.length, 0);
});

test('a manual position change during an old search discards its result', async () => {
  const h = makeHarness();
  const run = h.context.scheduleAiMove();
  h.state.board = applyMove(h.state.board, { from: fromICCS('a6'), to: fromICCS('a5') });
  h.state.side = 'black';
  h.resolve('a3a4');
  await run;
  assert.equal(h.moves.length, 0);
});

test('Continue waits for a new snapshot of this game, not a queued duplicate', async () => {
  const handlers = new Map();
  let resumes = 0;
  const check = { gameID: 'local-game', observedAt: 200, accepted: true };
  const adapter = { onSnapshot: async () => {}, resumeAutoPlay: () => { resumes++; return true; } };
  const sandbox = vm.createContext({
    client: { on(event, handler) { handlers.set(event, handler); } },
    state: { jjGameAdapter: adapter }, jjRecheck: check, jjNewGameRunning: false,
    renderJJBridgeStatus() {}, renderJJAutoPause() {},
    finishJJRecheck() { sandbox.jjRecheck = null; },
  });
  vm.runInContext(app.slice(app.indexOf("  client.on('snapshot'"), app.indexOf("  client.on('move-accepted'")), sandbox);
  const send = async (observedAt) => {
    handlers.get('snapshot')({ snapshot: { gameID: check.gameID, observedAt }, mapping: {} });
    await new Promise(resolve => setImmediate(resolve));
  };
  await send(200);
  assert.equal(resumes, 0);
  await send(201);
  assert.equal(resumes, 1);
});

test('JJ leaves the engine idle between confirmed turns but preserves local preview and explicit move time', async () => {
  const board = initialBoard();
  const calls = [];
  const state = {
    board, side: 'red', history: [], gameOver: false,
    jjGameAdapter: { ready: true }, engineAnalyses: {},
    pikafish: { ready: true, analyze: (...args) => {
      calls.push(args);
      return Object.assign(Promise.resolve('a3a4'), { analysisId: calls.length });
    } },
  };
  const elements = new Map();
  const harness = vm.createContext({ state, positionKey, jjAutoConnectRequested: false, names: { red: '红方' },
    $: key => { if (!elements.has(key)) elements.set(key, { value: 'time:30000' }); return elements.get(key); },
    renderEngineLines() {}, renderPlayBoard() {}, engineCandidateMoves: () => [],
  });
  vm.runInContext(app.slice(app.indexOf('function getPikafishSearchConfig('), app.indexOf('async function startPikafish(')), harness);
  await harness.requestPikafishAnalysis();
  assert.equal(calls.length, 0, 'linked UI preview must not occupy the engine');
  const abort = new AbortController();
  await harness.requestPikafishAnalysis({ forMove: true, signal: abort.signal });
  assert.equal(calls.length, 1);
  assert.equal(calls[0][2].moveTime, 30000);
  assert.equal(calls[0][2].signal, abort.signal);
  state.jjGameAdapter = null;
  await harness.requestPikafishAnalysis();
  assert.equal(calls.length, 2, 'ordinary local preview remains available');
});


test('linked timeout aborts Pikafish, never submits a late legal move and preserves the 30s choice', async () => {
  const h = makeHarness();
  let expire, timeoutMs, paused = 0;
  h.context.$ = key => ({ value: key === '#pikafish-depth' ? 'time:30000' : 'ai' });
  h.context.setTimeout = (action, delay) => { expire = action; timeoutMs = delay; return 1; };
  h.context.clearTimeout = () => {};
  h.context.renderJJAutoPause = () => {};
  h.adapter.pauseAutoPlay = () => { paused++; h.adapter.autoPaused = true; };
  const run = h.context.scheduleAiMove();
  assert.equal(h.searchOptions[0].searchConfig.moveTime, 30000);
  assert.equal(timeoutMs, 32000);
  expire();
  assert.equal(h.searchOptions[0].signal.aborted, true);
  h.resolve('a3a4');
  await run;
  assert.equal(h.moves.length, 0);
  assert.equal(paused, 1);
});
