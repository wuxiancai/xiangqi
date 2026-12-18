import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { createComputerUseDaemon } from '../scripts/jj-computer-use-daemon.mjs';

async function waitFor(predicate, timeoutMs = 1000) {
  const started = Date.now();
  while (!predicate()) {
    if (Date.now() - started > timeoutMs) throw new Error('timed out waiting for daemon');
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

test('persistent computer-use daemon forwards local clicks and returns success', async (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'jj-cua-daemon-'));
  const socketPath = path.join(directory, 'driver.sock');
  const clicks = [];
  const daemon = createComputerUseDaemon({
    socketPath,
    click: async ({ app, x, y }) => {
      clicks.push({ app, x, y });
      return { ok: true };
    },
    diagnostic: () => {},
  });
  t.after(() => {
    daemon.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  await daemon.ready;

  const client = net.createConnection(socketPath);
  let response = '';
  client.on('data', (chunk) => { response += chunk.toString(); });
  await new Promise((resolve, reject) => {
    client.once('connect', resolve);
    client.once('error', reject);
  });
  client.write(`${JSON.stringify({
    app: 'com.tencent.xinWeChat',
    x: 88,
    y: 662,
  })}\n`);
  await waitFor(() => response.includes('\n'));
  assert.deepEqual(clicks, [{ app: 'com.tencent.xinWeChat', x: 88, y: 662 }]);
  assert.deepEqual(JSON.parse(response), { ok: true });
  client.destroy();
});

test('persistent computer-use daemon rejects requests targeting another app', async (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'jj-cua-daemon-app-'));
  const socketPath = path.join(directory, 'driver.sock');
  const clicks = [];
  const daemon = createComputerUseDaemon({
    socketPath,
    app: 'com.tencent.xinWeChat',
    click: async (request) => clicks.push(request),
    diagnostic: () => {},
  });
  t.after(() => {
    daemon.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  await daemon.ready;

  const client = net.createConnection(socketPath);
  let response = '';
  client.on('data', (chunk) => { response += chunk.toString(); });
  await new Promise((resolve, reject) => {
    client.once('connect', resolve);
    client.once('error', reject);
  });
  client.write(`${JSON.stringify({ app: 'com.apple.finder', x: 88, y: 662 })}\n`);
  await waitFor(() => response.includes('\n'));
  assert.deepEqual(JSON.parse(response), { ok: false, error: '拒绝操作未授权应用：com.apple.finder' });
  assert.deepEqual(clicks, []);
  client.destroy();
});
