import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import {
  clickComputerUse,
  decodeFrames,
  encodeFrame,
} from '../scripts/jj-computer-use-click.mjs';

function waitFor(predicate, timeoutMs = 1500) {
  return new Promise((resolve, reject) => {
    const started = Date.now();
    const poll = () => {
      if (predicate()) {
        resolve();
        return;
      }
      if (Date.now() - started > timeoutMs) {
        reject(new Error('timed out waiting for computer-use requests'));
        return;
      }
      setTimeout(poll, 5);
    };
    poll();
  });
}

test('computer-use frames round-trip length-prefixed JSON', () => {
  const first = Buffer.from(JSON.stringify({ id: 1, result: 'ok' }));
  const firstFrame = encodeFrame(JSON.parse(first.toString()));
  const secondFrame = encodeFrame({ id: 2, result: 'next' }).subarray(0, 6);
  const decoded = decodeFrames(Buffer.concat([firstFrame, secondFrame]));
  assert.equal(decoded.messages.length, 1);
  assert.deepEqual(JSON.parse(decoded.messages[0]), { id: 1, result: 'ok' });
  assert.deepEqual(decoded.remaining, secondFrame);
});

test('computer-use helper starts the app, refreshes state, and clicks a local coordinate', async (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'jj-cua-'));
  const socketPath = path.join(directory, 'computeruse.sock');
  const requests = [];
  const server = net.createServer((connection) => {
    let pending = Buffer.alloc(0);
    connection.on('data', (chunk) => {
      const decoded = decodeFrames(Buffer.concat([pending, chunk]));
      pending = decoded.remaining;
      for (const raw of decoded.messages) {
        const message = JSON.parse(raw);
        requests.push(message);
        let result;
        if (message.method === 'ping') {
          result = { serverApiVersion: 'CodexComputerUseIPC-5' };
        } else if (message.params?.requestType === 'ComputerUseIPCAppStartRequest') {
          result = { active: true };
        } else if (message.params?.requestType === 'ComputerUseIPCAppGetSkyshotRequest') {
          result = { skyshot: { text: 'JJ象棋' } };
        } else if (message.params?.requestType === 'ComputerUseIPCAppPerformActionRequest') {
          result = { app: { bundleIdentifier: 'com.tencent.xinWeChat' } };
        } else {
          throw new Error(`unexpected request ${JSON.stringify(message)}`);
        }
        connection.write(encodeFrame({ id: message.id, result }));
      }
    });
  });
  t.after(() => {
    server.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  await new Promise((resolve) => server.listen(socketPath, resolve));

  await clickComputerUse({
    socketPath,
    app: 'com.tencent.xinWeChat',
    x: 450,
    y: 662,
  });

  await waitFor(() => requests.length === 4);
  assert.equal(requests[0].method, 'ping');
  assert.equal(requests[0].params.clientApiVersion, 'CodexComputerUseIPC-5');
  assert.deepEqual(requests.slice(1).map((request) => request.params.requestType), [
    'ComputerUseIPCAppStartRequest',
    'ComputerUseIPCAppGetSkyshotRequest',
    'ComputerUseIPCAppPerformActionRequest',
  ]);
  assert.deepEqual(requests[3].params.request, {
    app: 'com.tencent.xinWeChat',
    action: {
      click: {
        at: { coordinate: { _0: [450, 662] } },
        clickCount: 1,
        mouseButton: 0,
      },
    },
  });
});

test('computer-use helper refuses to click when the current app surface is not JJ Xiangqi', async (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'jj-cua-wrong-target-'));
  const socketPath = path.join(directory, 'computeruse.sock');
  let actionRequests = 0;
  const server = net.createServer((connection) => {
    let pending = Buffer.alloc(0);
    connection.on('data', (chunk) => {
      const decoded = decodeFrames(Buffer.concat([pending, chunk]));
      pending = decoded.remaining;
      for (const raw of decoded.messages) {
        const message = JSON.parse(raw);
        let result;
        if (message.method === 'ping') result = { serverApiVersion: 'CodexComputerUseIPC-5' };
        else if (message.params?.requestType === 'ComputerUseIPCAppStartRequest') result = { active: true };
        else if (message.params?.requestType === 'ComputerUseIPCAppGetSkyshotRequest') result = { skyshot: { text: '微信聊天列表' } };
        else if (message.params?.requestType === 'ComputerUseIPCAppPerformActionRequest') actionRequests += 1;
        connection.write(encodeFrame({ id: message.id, result }));
      }
    });
  });
  t.after(() => {
    server.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  await new Promise((resolve) => server.listen(socketPath, resolve));

  await assert.rejects(
    clickComputerUse({ socketPath, x: 120, y: 240 }),
    /未确认 JJ 象棋窗口/,
  );
  assert.equal(actionRequests, 0);
});
