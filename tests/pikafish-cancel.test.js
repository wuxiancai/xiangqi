import test from 'node:test';
import assert from 'node:assert/strict';
import { PikafishEngine } from '../engine/pikafish/engine.js';
import { initialBoard } from '../src/rules.js';

// Exercise the real protocol queue and AbortSignal plumbing against a
// deterministic worker. A stopped search only acknowledges when we let it.
async function makeEngine(t) {
  const saved = new Map();
  for (const key of ['isSecureContext', 'crossOriginIsolated', 'fetch', 'Worker']) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
  }
  t.after(() => {
    for (const [key, val] of saved) {
      if (val) Object.defineProperty(globalThis, key, val);
      else delete globalThis[key];
    }
  });
  const updates = [];
  let worker;
  class FixtureWorker {
    constructor() { worker = this; this.commands = []; }
    emit(data) { this.onmessage({ data }); }
    line(line) { this.emit({ type: 'line', line }); }
    terminate() {}
    postMessage({ type, command }) {
      if (type === 'init') queueMicrotask(() => this.emit({ type: 'ready' }));
      if (type !== 'command') return;
      this.commands.push(command);
      if (command === 'uci') queueMicrotask(() => this.line('uciok'));
      if (command === 'isready') queueMicrotask(() => this.line('readyok'));
    }
  }
  Object.defineProperties(globalThis, {
    isSecureContext: { configurable: true, value: true },
    crossOriginIsolated: { configurable: true, value: true },
    Worker: { configurable: true, value: FixtureWorker },
    fetch: { configurable: true, value: async (url) => new URL(url).pathname.endsWith('/version.json')
      ? Response.json({ commit: '6a59ee2f7b105bff64d9efc2692591107787e2b1', net_sha256: '7d13d73569a9b571ba0eb20cf1596247bc2a42738967e61afef6482b231e900e' })
      : new Response(null, { status: new URL(url).pathname.endsWith('/worker.js') ? 200 : 503 }) },
  });
  const engine = new PikafishEngine(update => updates.push(update));
  await engine.start();
  t.after(() => engine.close());
  return { engine, worker, updates };
}

test('an aborted search settles immediately but cannot hand an old bestmove to the next position', async (t) => {
  const { engine, worker, updates } = await makeEngine(t);
  const board = initialBoard();
  const abort = new AbortController();
  const old = engine.analyze(board, 'red', { depth: 16, signal: abort.signal });
  old.catch(() => {});
  abort.abort();
  assert.equal(worker.commands.filter(command => command === 'stop').length, 1);
  await assert.rejects(old, { name: 'AbortError' });
  worker.line('info depth 16 score cp 20 pv a3a4');
  assert.equal(updates.some(update => update.type === 'analysis' && update.analysisId === old.analysisId), false);
  const next = engine.analyze(board, 'black', { moveTime: 5000 });
  next.catch(() => {});
  assert.deepEqual(worker.commands.filter(command => command.startsWith('go ')), ['go depth 16']);
  assert.equal(worker.commands.filter(command => command === 'stop').length, 1);
  worker.line('bestmove a3a4');
  assert.deepEqual(worker.commands.filter(command => command.startsWith('go ')), ['go depth 16', 'go movetime 5000']);
  worker.line('bestmove a6a5');
  assert.equal(await next, 'a6a5');
});

test('aborting a queued search leaves no command to run after the old stop acknowledgement', async (t) => {
  const { engine, worker } = await makeEngine(t);
  const board = initialBoard();
  const old = engine.analyze(board, 'red');
  old.catch(() => {});
  const abort = new AbortController();
  const queued = engine.analyze(board, 'black', { signal: abort.signal });
  queued.catch(() => {});
  abort.abort();
  worker.line('bestmove a3a4');
  assert.deepEqual(worker.commands.filter(command => command.startsWith('go ')), ['go depth 30']);
  await assert.rejects(queued, { name: 'AbortError' });
  await assert.rejects(old, { name: 'AbortError' });
});
