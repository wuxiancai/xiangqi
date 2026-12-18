import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';

const app = await readFile(new URL('../src/app.js', import.meta.url), 'utf8');
const source = app.slice(app.indexOf('function canAutoRematch('), app.indexOf('async function startJJNewGame('));

function harness() {
  const gameID = '12345678-1234-1234-1234-123456789abc';
  let evidence = { gameID };
  let requests = 0;
  const calls = [];
  const visual = new Map();
  const context = vm.createContext({
    state: { gameOver: false, jjBridgeSnapshot: { gameID, observedAt: 1000 }, jjGameAdapter: { autoPaused: false }, jjBridge: { state: 'ready' } },
    jjAutoConnectRequested: true, jjLaunchNonce: 'nonce', jjReadOnlyMode: false,
    jjAutoReconnectEnabled: true, jjBridgeTabLockHeld: true, jjNewGameRunning: false,
    jjAutoConnectRunning: false, jjRematchCheckRunning: false, jjRecheck: null, console, encodeURIComponent,
    fetch: async () => { requests++; return { ok: true, json: async () => evidence }; },
    startJJNewGame: async (...args) => calls.push(args),
    $: key => { if (!visual.has(key)) visual.set(key, {}); return visual.get(key); },
  });
  vm.runInContext(source, context);
  return { context, calls, gameID, visual, setEvidence(value) { evidence = value; }, get requests() { return requests; } };
}

test('JJ terminal evidence can trigger auto rematch regardless of Chess winner or local gameOver', async () => {
  for (const localOver of [true, false]) {
    const h = harness();
    h.context.state.gameOver = localOver;
    await h.context.checkJJAutoRematch();
    assert.deepEqual(h.calls, [['auto', h.gameID]]);
  }
});

test('manual pause, read-only, inactive tab, and pending new game suppress auto rematch', async () => {
  for (const flag of ['jjReadOnlyMode', 'jjNewGameRunning', 'jjAutoConnectRunning']) {
    const h = harness(); h.context[flag] = true;
    await h.context.checkJJAutoRematch();
    assert.equal(h.requests, 0);
  }
  for (const flag of ['jjAutoReconnectEnabled', 'jjBridgeTabLockHeld']) {
    const h = harness(); h.context[flag] = false;
    await h.context.checkJJAutoRematch();
    assert.equal(h.requests, 0);
  }
  const h = harness(); h.context.state.jjGameAdapter.autoPaused = true;
  await h.context.checkJJAutoRematch();
  assert.equal(h.requests, 0);
});

test('missing or previous-game result evidence never submits a rematch', async () => {
  const h = harness();
  for (const value of [{}, { gameID: 'old-game' }]) {
    h.setEvidence(value);
    await h.context.checkJJAutoRematch();
  }
  assert.equal(h.calls.length, 0);
});

test('new game uses detected side instead of previous side or auto sentinel', () => {
  assert.match(app, /confirmedSide = status\.side/);
  assert.match(app, /applyJJNewGameSide\(confirmedSide\)/);
  assert.match(app, /\['red', 'black'\]\.includes\(status\.side\)/);
});


test('current visual stall shows a warning but can never trigger a rematch', async () => {
  const h = harness();
  h.setEvidence({ visualStall: { gameID: h.gameID, frameObservedAt: 900 } });
  await h.context.checkJJAutoRematch();
  assert.equal(h.visual.size, 0);
  h.setEvidence({ visualStall: { gameID: h.gameID, frameObservedAt: 1100 } });
  await h.context.checkJJAutoRematch();
  assert.match(h.visual.get('#jj-bridge-status').textContent, /重新核验/);
  assert.equal(h.calls.length, 0);
});

test('automatic rematch status remains pending past the old polling cap without resubmitting', async () => {
  const waitSource = app.slice(app.indexOf('async function waitForJJNewGameStatus('), app.indexOf('async function startJJNewGame('));
  assert.ok(waitSource.startsWith('async function waitForJJNewGameStatus('));
  let count = 0;
  const context = vm.createContext({
    fetch: async (_url, options) => {
      assert.equal(options.method, undefined);
      count++;
      return { ok: true, json: async () => count === 1203 ? { state: 'ready', side: 'black' } : { state: 'checking' } };
    },
    setTimeout: (callback) => callback(),
  });
  vm.runInContext(waitSource, context);
  const result = await context.waitForJJNewGameStatus('/status', true, () => {});
  assert.equal(count, 1203);
  assert.equal(result.side, 'black');
});

test('explicit stop or expired launcher status ends the automatic status watcher', async () => {
  const waitSource = app.slice(app.indexOf('async function waitForJJNewGameStatus('), app.indexOf('async function startJJNewGame('));
  assert.ok(waitSource.startsWith('async function waitForJJNewGameStatus('));
  let count = 0;
  const context = vm.createContext({
    fetch: async () => ++count === 3 ? { ok: false, status: 403 } : { ok: true, json: async () => ({ state: 'checking' }) },
    setTimeout: (callback) => callback(),
  });
  vm.runInContext(waitSource, context);
  await assert.rejects(context.waitForJJNewGameStatus('/status', true, () => {}), /HTTP 403/);
  assert.equal(count, 3);
});
