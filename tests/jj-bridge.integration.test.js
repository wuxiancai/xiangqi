import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { once } from 'node:events';
import net from 'node:net';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { bridgeBoardHash, JJBridgeClient } from '../src/jj-bridge-client.js';

const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const bridgeDirectory = path.join(projectRoot, 'macos', 'JJBridge');
const bridgeBinary = process.env.JJ_TEST_BRIDGE_BINARY || path.join(bridgeDirectory, '.build', 'debug', 'jj-bridge');
const bridgeCwd = process.env.JJ_TEST_BRIDGE_CWD || projectRoot;
const debug = (...args) => {
  if (process.env.JJ_BRIDGE_DEBUG === '1') console.error(...args);
};

async function reserveLoopbackPort() {
  const probe = net.createServer();
  probe.listen(0, '127.0.0.1');
  await once(probe, 'listening');
  const { port } = probe.address();
  await new Promise((resolve, reject) => {
    probe.close((error) => (error ? reject(error) : resolve()));
  });
  return port;
}

function waitForStdoutMarker(child, marker, timeoutMs = 3000) {
  return new Promise((resolve, reject) => {
    let output = '';
    const timeout = setTimeout(() => {
      cleanup();
      reject(new Error('等待服务端标记超时：' + marker + '\nstdout: ' + output));
    }, timeoutMs);
    const onStdout = (chunk) => {
      output += chunk.toString();
      if (output.includes(marker)) {
        cleanup();
        resolve(output);
      }
    };
    const onExit = (code, signal) => {
      cleanup();
      reject(new Error('等待服务端标记期间进程退出：code=' + code + ' signal=' + signal));
    };
    const cleanup = () => {
      clearTimeout(timeout);
      child.stdout.off('data', onStdout);
      child.off('exit', onExit);
    };
    child.stdout.on('data', onStdout);
    child.once('exit', onExit);
  });
}

function waitForServerStartup(child) {
  return new Promise((resolve, reject) => {
    let stdout = '';
    let stderr = '';
    const timeout = setTimeout(() => {
      cleanup();
      reject(new Error('JJ Bridge 启动超时。stdout: ' + stdout + '\nstderr: ' + stderr));
    }, 5000);

    const onStdout = (chunk) => {
      stdout += chunk.toString();
      let pairingToken = stdout.match(/一次性配对令牌（5 分钟有效）：([0-9a-f]{64})/)?.[1];
      if (!pairingToken && process.env.JJ_TEST_BRIDGE_BINARY && process.env.JJ_RUNTIME_DIR
          && stdout.includes('配对信息已写入：')) {
        const grant = JSON.parse(readFileSync(path.join(process.env.JJ_RUNTIME_DIR, 'jj-bridge-pairing.json'), 'utf8'));
        if (grant.pid === child.pid) pairingToken = grant.pairingToken;
      }
      if (stdout.includes('WebSocket 已监听 ws://127.0.0.1:') && /^[0-9a-f]{64}$/.test(pairingToken || '')) {
        cleanup();
        resolve({ pairingToken, stdout });
      }
    };
    const onStderr = (chunk) => {
      stderr += chunk.toString();
    };
    const onExit = (code, signal) => {
      cleanup();
      reject(new Error('JJ Bridge 提前退出：code=' + code + ' signal=' + signal + '\nstderr: ' + stderr));
    };
    const onError = (error) => {
      cleanup();
      reject(new Error('无法启动 JJ Bridge 子进程：' + error.message));
    };
    const cleanup = () => {
      clearTimeout(timeout);
      child.stdout.off('data', onStdout);
      child.stderr.off('data', onStderr);
      child.off('exit', onExit);
      child.off('error', onError);
    };

    child.stdout.on('data', onStdout);
    child.stderr.on('data', onStderr);
    child.once('exit', onExit);
    child.once('error', onError);
  });
}

async function connectClient(port) {
  const socket = new WebSocket('ws://127.0.0.1:' + port);
  const messages = [];
  const waiters = [];
  let closed = false;
  let closeEvent;
  const closedPromise = new Promise((resolve) => {
    socket.addEventListener('close', (event) => {
      closed = true;
      closeEvent = event;
      for (const waiter of waiters.splice(0)) {
        clearTimeout(waiter.timeout);
        waiter.reject(new Error('WebSocket 已关闭，未收到预期消息：' + event.code));
      }
      resolve(event);
    }, { once: true });
  });

  socket.addEventListener('message', (event) => {
    const message = JSON.parse(event.data.toString());
    const index = waiters.findIndex((waiter) => waiter.predicate(message));
    if (index >= 0) {
      const [waiter] = waiters.splice(index, 1);
      clearTimeout(waiter.timeout);
      waiter.resolve(message);
    } else {
      messages.push(message);
    }
  });

  await new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error('WebSocket 连接超时')), 3000);
    socket.addEventListener('open', () => {
      clearTimeout(timeout);
      resolve();
    }, { once: true });
    socket.addEventListener('error', () => {
      clearTimeout(timeout);
      reject(new Error('WebSocket 连接失败'));
    }, { once: true });
  });

  return {
    send(message) {
      socket.send(JSON.stringify({ protocolVersion: 1, ...message }));
    },
    next(predicate, timeoutMs = 3000) {
      const index = messages.findIndex(predicate);
      if (index >= 0) return Promise.resolve(messages.splice(index, 1)[0]);
      if (closed) return Promise.reject(new Error('WebSocket 已关闭：' + closeEvent?.code));
      return new Promise((resolve, reject) => {
        const waiter = {
          predicate,
          resolve,
          reject,
          timeout: setTimeout(() => {
            const waiterIndex = waiters.indexOf(waiter);
            if (waiterIndex >= 0) waiters.splice(waiterIndex, 1);
            reject(new Error('等待 WebSocket 消息超时'));
          }, timeoutMs),
        };
        waiters.push(waiter);
      });
    },
    async close() {
      if (!closed) socket.close();
      let timeout;
      try {
        await Promise.race([
          closedPromise,
          new Promise((_, reject) => {
            timeout = setTimeout(() => reject(new Error('等待 WebSocket 关闭超时')), 3000);
          }),
        ]);
      } finally {
        clearTimeout(timeout);
      }
    },
    closed: closedPromise,
  };
}

async function startBridge(t, { closeDelayMs = 0, fixture = true, jjSide = 'red' } = {}) {
  const port = await reserveLoopbackPort();
  const args = ['--port', String(port), '--jj-side', jjSide];
  if (fixture) args.push('--test-fixture');
  else if (process.env.JJ_TEST_BRIDGE_BINARY) args.push('--snapshot-input', '--read-only');
  if (closeDelayMs > 0) args.push('--test-close-delay-ms', String(closeDelayMs));
  const child = spawn(bridgeBinary, args, {
    cwd: bridgeCwd,
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const stderr = [];
  child.stderr.on('data', (chunk) => {
    stderr.push(chunk.toString());
  });
  if (process.env.JJ_BRIDGE_DEBUG === '1') {
    child.stderr.on('data', (chunk) => process.stderr.write(chunk));
  }
  t.after(async () => {
    if (child.exitCode !== null || child.signalCode !== null) return;
    child.kill('SIGTERM');
    const exited = once(child, 'exit');
    let timeout;
    await Promise.race([
      exited,
      new Promise((resolve) => {
        timeout = setTimeout(resolve, 2000);
      }),
    ]);
    clearTimeout(timeout);
    if (child.exitCode === null && child.signalCode === null) {
      child.kill('SIGKILL');
      await once(child, 'exit');
    }
  });
  const { pairingToken } = await waitForServerStartup(child);
  return { port, pairingToken, child, stderr };
}

function standardBoard() {
  const board = Array(90).fill(null);
  const backRank = [...'rheakaehr'];
  for (let file = 0; file < 9; file += 1) {
    board[file] = backRank[file];
    board[81 + file] = backRank[file].toUpperCase();
  }
  for (const file of [1, 7]) {
    board[18 + file] = 'c';
    board[63 + file] = 'C';
  }
  for (const file of [0, 2, 4, 6, 8]) {
    board[27 + file] = 'p';
    board[54 + file] = 'P';
  }
  return board;
}

function sendSnapshot(child, snapshot) {
  const boardHash = snapshot.board.map((piece) => piece ?? '.').join('') + ':' + snapshot.sideToMove;
  child.stdin.write(JSON.stringify({ type: 'snapshot', ...snapshot, boardHash }) + '\n');
  return boardHash;
}

function hello(pairingToken, reconnectToken) {
  return {
    type: 'hello',
    sequence: 0,
    payload: {
      role: 'chess',
      clientID: 'node-integration-test',
      supportedVersions: [1],
      ...(pairingToken ? { pairingToken } : { reconnectToken }),
    },
  };
}

function clientMessage(type, sessionID, sequence, payload) {
  return { type, sessionID, sequence, ...(payload ? { payload } : {}) };
}

test('Bridge refuses to publish a pairing token when its loopback WebSocket port is already occupied', {
  skip: process.platform !== 'darwin' || process.env.JJ_BRIDGE_INTEGRATION !== '1',
}, async () => {
  const holder = net.createServer();
  holder.listen(0, '127.0.0.1');
  await once(holder, 'listening');
  const { port } = holder.address();
  const child = spawn(bridgeBinary, [
    '--port', String(port),
    '--jj-side', 'red',
    '--test-fixture',
  ], {
    cwd: bridgeCwd,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let stdout = '';
  let stderr = '';
  child.stdout.on('data', (chunk) => { stdout += chunk.toString(); });
  child.stderr.on('data', (chunk) => { stderr += chunk.toString(); });

  try {
    const [code] = await Promise.race([
      once(child, 'exit'),
      new Promise((_, reject) => setTimeout(() => reject(new Error('Bridge did not fail promptly for an occupied port')), 5000)),
    ]);
    assert.equal(code, 1);
    assert.match(stderr, /无法启动 JJ Bridge/);
    assert.match(stderr, /Address already in use|address already in use/);
    assert.doesNotMatch(stdout, /一次性配对令牌/);
    assert.doesNotMatch(stdout, /配对信息已写入/);
  } finally {
    if (child.exitCode === null && child.signalCode === null) {
      child.kill('SIGKILL');
      await once(child, 'exit');
    }
    await new Promise((resolve) => holder.close(resolve));
  }
});

function waitForClientEvent(client, type, predicate = () => true) {
  return new Promise((resolve, reject) => {
    const off = client.on(type, (detail) => {
      if (!predicate(detail)) return;
      off();
      resolve(detail);
    });
    const offError = client.on('error', (error) => {
      off();
      offError();
      reject(error);
    });
  });
}

async function receiveFullSync(client, { jjUserSide = 'red', chessUserSide = 'black', chessAISide = 'red' } = {}) {
  const start = await client.next((message) => message.type === 'session.start');
  const snapshot = await client.next((message) => message.type === 'jj.snapshot');
  assert.equal(start.payload.jjUserSide, jjUserSide);
  assert.equal(start.payload.chessUserSide, chessUserSide);
  assert.equal(start.payload.chessAISide, chessAISide);
  assert.equal(snapshot.payload.full, true);
  assert.equal(snapshot.payload.board.length, 90);
  assert.equal(snapshot.payload.board[4], 'k');
  assert.equal(snapshot.payload.board[85], 'K');
  return snapshot.payload.boardHash;
}

test('Node.js completes pairing, full sync, pause, reconnect, replay rejection and sequence recovery over real WebSocket', {
  skip: process.platform !== 'darwin' || typeof WebSocket !== 'function' || process.env.JJ_BRIDGE_INTEGRATION !== '1',
}, async (t) => {
  const { port, pairingToken } = await startBridge(t);
  const first = await connectClient(port);
  first.send(hello(pairingToken));

  const firstHello = await first.next((message) => message.type === 'hello');
  assert.equal(firstHello.sequence, 1);
  assert.equal(firstHello.payload.nextClientSequence, 1);
  const firstHash = await receiveFullSync(first);
  first.send(clientMessage('sync.ack', firstHello.sessionID, 1, { boardHash: firstHash }));
  const firstReady = await first.next((message) => message.type === 'session.ready');
  assert.equal(firstReady.sequence, 4);
  first.send(clientMessage('session.pause', firstHello.sessionID, 2, { reason: 'integration-test' }));
  assert.equal((await first.next((message) => message.type === 'session.paused')).sequence, 5);
  await first.close();

  const second = await connectClient(port);
  second.send(hello(undefined, firstHello.payload.reconnectToken));
  const secondHello = await second.next((message) => message.type === 'hello');
  assert.equal(secondHello.sequence, 6);
  assert.equal(secondHello.payload.nextClientSequence, 3);
  assert.notEqual(secondHello.payload.reconnectToken, firstHello.payload.reconnectToken);
  const secondHash = await receiveFullSync(second);
  second.send(clientMessage('sync.ack', secondHello.sessionID, 3, { boardHash: secondHash }));
  assert.equal((await second.next((message) => message.type === 'session.ready')).sequence, 9);
  await second.close();

  const replay = await connectClient(port);
  replay.send(hello(undefined, firstHello.payload.reconnectToken));
  await replay.closed;

  const third = await connectClient(port);
  third.send(hello(undefined, secondHello.payload.reconnectToken));
  const thirdHello = await third.next((message) => message.type === 'hello');
  assert.equal(thirdHello.sequence, 10);
  assert.equal(thirdHello.payload.nextClientSequence, 4);
  const thirdHash = await receiveFullSync(third);
  third.send(clientMessage('sync.ack', thirdHello.sessionID, 5, { boardHash: thirdHash }));
  await third.closed;

  const fourth = await connectClient(port);
  fourth.send(hello(undefined, thirdHello.payload.reconnectToken));
  const fourthHello = await fourth.next((message) => message.type === 'hello');
  assert.equal(fourthHello.sequence, 13);
  assert.equal(fourthHello.payload.nextClientSequence, 4);
  const fourthHash = await receiveFullSync(fourth);
  fourth.send(clientMessage('sync.ack', fourthHello.sessionID, 4, { boardHash: fourthHash }));
  assert.equal((await fourth.next((message) => message.type === 'session.ready')).sequence, 16);
  await fourth.close();
});

test('a reconnect arriving during connection cleanup is promoted after the old session closes', {
  skip: process.platform !== 'darwin' || typeof WebSocket !== 'function' || process.env.JJ_BRIDGE_INTEGRATION !== '1',
}, async (t) => {
  const { port, pairingToken, child } = await startBridge(t, { closeDelayMs: 1200 });
  const first = await connectClient(port);
  await assert.rejects(connectClient(port), /WebSocket 连接失败/);

  first.send(hello(pairingToken));

  const firstHello = await first.next((message) => message.type === 'hello');
  const firstHash = await receiveFullSync(first);
  first.send(clientMessage('sync.ack', firstHello.sessionID, 1, { boardHash: firstHash }));
  await first.next((message) => message.type === 'session.ready');

  first.send(clientMessage('session.pause', firstHello.sessionID, 2, { reason: 'concurrent-client-check' }));
  await first.next((message) => message.type === 'session.paused');
  const closingStarted = waitForStdoutMarker(child, 'JJ_BRIDGE_TEST_CLOSE_STARTED');
  const firstClose = first.close();
  await closingStarted;

  const pendingAccepted = waitForStdoutMarker(child, 'JJ_BRIDGE_TEST_PENDING_ACCEPTED');
  const reconnectAttempt = connectClient(port);
  await pendingAccepted;
  await assert.rejects(connectClient(port), /WebSocket 连接失败/);

  const reconnect = await reconnectAttempt;
  await firstClose;
  reconnect.send(hello(undefined, firstHello.payload.reconnectToken));
  const reconnectHello = await reconnect.next((message) => message.type === 'hello');
  assert.equal(reconnectHello.payload.nextClientSequence, 3);
  assert.notEqual(reconnectHello.payload.reconnectToken, firstHello.payload.reconnectToken);
  const reconnectHash = await receiveFullSync(reconnect);
  reconnect.send(clientMessage('sync.ack', reconnectHello.sessionID, 3, { boardHash: reconnectHash }));
  await reconnect.next((message) => message.type === 'session.ready');

  // The old connection's delayed .cancelled callback must not close the new socket.
  reconnect.send(clientMessage('session.pause', reconnectHello.sessionID, 4, { reason: 'stale-close-isolation' }));
  await reconnect.next((message) => message.type === 'session.paused');
  await reconnect.close();
});

test('the local WebSocket stays open across a real server ping/pong heartbeat', {
  skip: process.platform !== 'darwin' || typeof WebSocket !== 'function' || process.env.JJ_BRIDGE_INTEGRATION !== '1',
}, async (t) => {
  const { port, pairingToken, child } = await startBridge(t);
  const client = await connectClient(port);
  t.after(() => client.close());
  client.send(hello(pairingToken));
  const paired = await client.next((message) => message.type === 'hello');
  const hash = await receiveFullSync(client);
  client.send(clientMessage('sync.ack', paired.sessionID, 1, { boardHash: hash }));
  await client.next((message) => message.type === 'session.ready');

  const ping = waitForStdoutMarker(child, 'JJ_WS_PING', 15_000);
  const pong = waitForStdoutMarker(child, 'JJ_WS_PONG', 15_000);
  await ping;
  await pong;
  const closed = await Promise.race([
    client.closed.then(() => true),
    new Promise((resolve) => setTimeout(() => resolve(false), 100)),
  ]);
  assert.equal(closed, false);
  await client.close();
});

test('production stdin snapshots drive full sync, incremental updates and reconnect recovery', {
  skip: process.platform !== 'darwin' || typeof WebSocket !== 'function' || process.env.JJ_BRIDGE_INTEGRATION !== '1',
}, async (t) => {
  const { port, pairingToken, child } = await startBridge(t, { fixture: false, jjSide: 'black' });
  const initialBoard = standardBoard();
  sendSnapshot(child, {
    gameID: 'production-input',
    board: initialBoard,
    sideToMove: 'red',
    phase: 'playing',
    observedAt: 100,
  });

  const first = await connectClient(port);
  debug('production: connected');
  first.send(hello(pairingToken));
  debug('production: hello sent');
  const firstHello = await first.next((message) => message.type === 'hello');
  debug('production: hello received');
  const firstHash = await receiveFullSync(first, {
    jjUserSide: 'black',
    chessUserSide: 'red',
    chessAISide: 'black',
  });
  debug('production: full sync received');
  first.send(clientMessage('sync.ack', firstHello.sessionID, 1, { boardHash: firstHash }));
  await first.next((message) => message.type === 'session.ready');
  debug('production: ready received');

  const movedBoard = standardBoard();
  movedBoard[82] = null;
  movedBoard[65] = 'H';
  const movedHash = sendSnapshot(child, {
    gameID: 'production-input',
    board: movedBoard,
    sideToMove: 'black',
    phase: 'playing',
    observedAt: 200,
  });
  debug('production: update snapshot sent');
  const update = await first.next((message) => message.type === 'jj.snapshot' && message.payload?.full === false);
  debug('production: update received');
  assert.equal(update.payload.boardHash, movedHash);
  assert.equal(update.payload.sideToMove, 'black');
  assert.equal(update.payload.board[65], 'H');
  await first.close();

  const second = await connectClient(port);
  second.send(hello(undefined, firstHello.payload.reconnectToken));
  const secondHello = await second.next((message) => message.type === 'hello');
  const secondHash = await receiveFullSync(second, {
    jjUserSide: 'black',
    chessUserSide: 'red',
    chessAISide: 'black',
  });
  assert.equal(secondHash, movedHash);
  second.send(clientMessage('sync.ack', secondHello.sessionID, 2, { boardHash: secondHash }));
  await second.next((message) => message.type === 'session.ready');
  await second.close();
});

test('browser protocol client completes a real sync against the Swift server', {
  skip: process.platform !== 'darwin' || typeof WebSocket !== 'function' || process.env.JJ_BRIDGE_INTEGRATION !== '1',
}, async (t) => {
  const { port, pairingToken, child, stderr } = await startBridge(t, { fixture: false, jjSide: 'red' });
  const board = standardBoard();
  sendSnapshot(child, {
    gameID: 'browser-client-input',
    board,
    sideToMove: 'red',
    phase: 'playing',
    observedAt: 300,
  });

  const client = new JJBridgeClient({
    WebSocketImpl: WebSocket,
    clientID: 'browser-integration-client',
    handshakeTimeoutMs: 3000,
    syncTimeoutMs: 3000,
  });
  t.after(() => client.disconnect());
  const readyEvent = waitForClientEvent(client, 'ready');
  client.connect({ url: `ws://127.0.0.1:${port}`, pairingToken });
  const synchronized = await readyEvent;
  assert.equal(synchronized.mapping.jjUserSide, 'red');
  assert.equal(synchronized.mapping.chessUserSide, 'black');
  assert.equal(synchronized.snapshot.gameID, 'browser-client-input');
  for (const [gameID, reason] of [['old-game', 'busy'], ['browser-client-input', 'checking']]) {
    const reply = waitForClientEvent(client, 'recheck-status');
    client.sendBusiness('jj.recheck', { gameID });
    assert.deepEqual(await reply, { gameID, reason });
    assert.equal(client.state, 'ready');
  }
  assert.equal(synchronized.snapshot.board[4], 'k');

  const moved = standardBoard();
  moved[82] = null;
  moved[65] = 'H';
  const updateEvent = waitForClientEvent(client, 'snapshot');
  sendSnapshot(child, {
    gameID: 'browser-client-input',
    board: moved,
    sideToMove: 'black',
    phase: 'playing',
    observedAt: 301,
  });
  const update = await updateEvent;
  assert.equal(update.snapshot.sideToMove, 'black');
  assert.equal(update.snapshot.board[65], 'H');
  const resumeState = client.resumeState();
  client.disconnect();
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.doesNotMatch(stderr.join(''), /不是有效的协议 JSON/);

  const restoredClient = new JJBridgeClient({
    WebSocketImpl: WebSocket,
    resumeState,
    handshakeTimeoutMs: 3000,
    syncTimeoutMs: 3000,
  });
  t.after(() => restoredClient.disconnect());
  const restoredReadyEvent = waitForClientEvent(restoredClient, 'ready');
  restoredClient.connect({ url: `ws://127.0.0.1:${port}` });
  const restoredReady = await restoredReadyEvent;
  assert.equal(restoredReady.snapshot.gameID, 'browser-client-input');
  assert.equal(restoredReady.snapshot.board[65], 'H');
  assert.equal(restoredReady.snapshot.observedAt, 301);
  restoredClient.disconnect();
});

test('browser AI move becomes a validated local mouse command and waits for JJ confirmation', {
  skip: process.platform !== 'darwin' || typeof WebSocket !== 'function' || process.env.JJ_BRIDGE_INTEGRATION !== '1',
}, async (t) => {
  const { port, pairingToken, child } = await startBridge(t, { fixture: false, jjSide: 'black' });
  const beforeBoard = standardBoard();
  sendSnapshot(child, {
    gameID: 'browser-move-input',
    board: beforeBoard,
    sideToMove: 'black',
    phase: 'playing',
    observedAt: 400,
  });

  const client = new JJBridgeClient({
    WebSocketImpl: WebSocket,
    clientID: 'browser-move-client',
    handshakeTimeoutMs: 3000,
    syncTimeoutMs: 3000,
  });
  t.after(() => client.disconnect());
  const readyEvent = waitForClientEvent(client, 'ready');
  client.connect({ url: `ws://127.0.0.1:${port}`, pairingToken });
  await readyEvent;

  const afterBoard = beforeBoard.slice();
  afterBoard[27] = null;
  afterBoard[36] = 'p';
  const expectedAfterHash = bridgeBoardHash(afterBoard, 'red');
  const acceptedEvent = waitForClientEvent(client, 'move-accepted');
  const commandEvent = waitForStdoutMarker(child, 'JJ_BRIDGE_COMMAND');
  client.sendChessMove({
    requestId: 'browser-request-1',
    gameID: 'browser-move-input',
    mover: 'black',
    from: 'a3',
    to: 'a4',
    beforeHash: client.latestSnapshot.boardHash,
    expectedAfterHash,
  });
  assert.equal((await acceptedEvent).requestId, 'browser-request-1');
  const commandOutput = await commandEvent;
  const commandLine = commandOutput.split('\n').find((line) => line.startsWith('JJ_BRIDGE_COMMAND '));
  const command = JSON.parse(commandLine.slice('JJ_BRIDGE_COMMAND '.length));
  assert.equal(command.type, 'jj.move');
  assert.equal(command.requestId, 'browser-request-1');
  assert.equal(command.from, 'a3');
  assert.equal(command.to, 'a4');

  const confirmedEvent = waitForClientEvent(client, 'move-confirmed');
  sendSnapshot(child, {
    gameID: 'browser-move-input',
    board: afterBoard,
    sideToMove: 'red',
    phase: 'playing',
    observedAt: 401,
  });
  assert.equal((await confirmedEvent).afterHash, expectedAfterHash);
  client.disconnect();
});
