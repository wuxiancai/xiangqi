import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import * as engine from '../engine/pikafish/engine.js';

const current = { version: 'Pikafish-2026-09-19-compatible', commit: 'a'.repeat(40), net_sha256: 'c'.repeat(64) };
const manifest = (version, commit = 'b'.repeat(40)) => {
  const net = 'd'.repeat(64);
  const releaseId = version + '-' + commit.slice(0, 12) + '-' + net.slice(0, 12) + '-adaptive-resources-2gb-v1';
  return { schema: 'chuhe-pikafish/v1', engine_api: 1, version, commit, net_sha256: net,
    build_profile: 'adaptive-resources-2gb-v1', release_id: releaseId,
    base_url: 'https://raw.githubusercontent.com/wuxiancai/xiangqi/engine-updates/releases/' + releaseId + '/',
    assets: { 'pikafish.js': {sha256: 'e'.repeat(64)}, 'pikafish.wasm': {sha256: 'f'.repeat(64)}, 'pikafish.nnue': {sha256: net} } };
};

test('upgrade accepts newer project WASM built from the official release, never a downgrade', () => {
  const older = manifest('Pikafish-2026-09-06');
  const next = manifest('Pikafish-2026-12-01');
  assert.equal(engine.checkPikafishUpgrade(older, current), false);
  assert.equal(engine.checkPikafishUpgrade(next, current), true);
  assert.equal(engine.checkPikafishUpgrade(next, next), false);
  assert.throws(() => engine.checkPikafishUpgrade({...next, base_url: 'https://example.invalid/'}, current), /地址/);
  assert.throws(() => engine.checkPikafishUpgrade({...next, assets: {...next.assets, 'pikafish.nnue': {sha256: 'a'.repeat(64)}}}, current), /校验/);
});

test('main page omits the marked text, keeps manual JJ controls in settings, and exposes Upgrade', async () => {
  const html = await readFile(new URL('../index.html', import.meta.url), 'utf8');
  const src = await readFile(new URL('../src/app.js', import.meta.url), 'utf8');
  assert.doesNotMatch(html, /id="red-evaluation"/);
  assert.doesNotMatch(src, /engine-footnote|jj-new-game-hint|status\.text\b/);
  assert.match(html, /id="settings-dialog"[\s\S]*id="jj-bridge-port"[\s\S]*id="jj-bridge-connect"/);
  assert.match(src, /id="pikafish-upgrade"/);
});

test('no redundant Node binary or Python alias is staged for distribution', async () => {
  const src = await readFile(new URL('../macos/desktop/package.cjs', import.meta.url), 'utf8');
  assert.doesNotMatch(src, /copy\(process\.execPath|path\.join\(pythonDir,'bin\/python3\.12'\)/);
  assert.match(src, /ELECTRON_RUN_AS_NODE=1/);
});

test('a proposed upgrade starts only after official commit and script digest are verified', async (t) => {
  const { createHash } = await import('node:crypto');
  const next = manifest('Pikafish-2026-12-01');
  const js = 'unit test asset; never interpreted';
  next.assets['pikafish.js'].sha256 = createHash('sha256').update(js).digest('hex');
  let verified = false;
  let script = js;
  let workers = 0;
  const restorers = [];
  for (const [key, value] of Object.entries({
    isSecureContext: true,
    crossOriginIsolated: true,
    fetch: async (input) => {
      const url = new URL(input);
      if (url.pathname.endsWith('/manifest.json')) return Response.json(next);
      if (url.pathname.includes('/releases/tags/')) return Response.json({ tag_name: next.version, draft: false, prerelease: false });
      if (url.pathname.includes('/commits/')) return Response.json({ sha: next.commit, commit: {verification: {verified}}});
      if (url.pathname.endsWith('/pikafish.js')) return new Response(script);
      if (url.pathname.endsWith('/worker.js')) return new Response();
      throw new Error('unexpected request: ' + url.pathname);
    },
    Worker: class {
      constructor() { workers++; }
      terminate() {}
      postMessage(message) {
        const emit = (data) => queueMicrotask(() => this.onmessage({data}));
        if (message.type === 'init') emit({ type: 'ready' });
        if (message.command === 'uci') emit({ type: 'line', line: 'uciok' });
        if (message.command === 'isready') emit({ type: 'line', line: 'readyok' });
      }
    },
  })) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, key);
    restorers.push(() => previous ? Object.defineProperty(globalThis, key, previous) : delete globalThis[key]);
    Object.defineProperty(globalThis, key, { configurable: true, value });
  }
  t.after(() => restorers.reverse().forEach((restore) => restore()));
  const instance = new engine.PikafishEngine();
  t.after(() => instance.close());
  await assert.rejects(instance.start({ upgradeFrom: current }), /官方签名/);
  assert.equal(workers, 0);
  verified = true;
  script = 'tampered';
  await assert.rejects(instance.start({ upgradeFrom: current }), /校验失败/);
  assert.equal(workers, 0);
  script = js;
  assert.equal(await instance.start({ upgradeFrom: current }), true);
  assert.equal(instance.ready, true);
  assert.equal(instance.version.commit, next.commit);
  assert.equal(workers, 1);
});
