import test from 'node:test';
import assert from 'node:assert/strict';
import { fromICCS, initialBoard } from '../src/rules.js';
import {
  bridgeBoardHash,
  JJBridgeClient,
  normalizeBridgeSnapshot,
} from '../src/jj-bridge-client.js';

class FakeWebSocket {
  static instances = [];
  static OPEN = 1;

  constructor(url) {
    this.url = url;
    this.readyState = 0;
    this.sent = [];
    this.closeCode = null;
    FakeWebSocket.instances.push(this);
  }

  open() {
    this.readyState = FakeWebSocket.OPEN;
    this.onopen?.();
  }

  send(raw) {
    if (this.readyState !== FakeWebSocket.OPEN) throw new Error('socket is not open');
    this.sent.push(JSON.parse(raw));
  }

  server({ type, sessionID, sequence, payload }) {
    this.onmessage?.({ data: JSON.stringify({ protocolVersion: 1, type, sessionID, sequence, payload }) });
  }

  close(code = 1000, reason = '') {
    if (this.readyState === 3) return;
    this.readyState = 3;
    this.closeCode = code;
    this.closeReason = reason;
    this.onclose?.({ code, reason, wasClean: code === 1000 });
  }
}

function event(client, type, predicate = () => true) {
  return new Promise((resolve) => {
    const off = client.on(type, (detail) => {
      if (!predicate(detail)) return;
      off();
      resolve(detail);
    });
  });
}

function snapshot(overrides = {}) {
  const board = [...initialBoard()];
  const sideToMove = overrides.sideToMove ?? 'red';
  return {
    gameID: 'jj-test-game',
    board,
    sideToMove,
    phase: 'playing',
    observedAt: 100,
    boardHash: bridgeBoardHash(board, sideToMove),
    ...overrides,
  };
}

function hello(sessionID = 'session-1', nextClientSequence = 1) {
  return {
    type: 'hello',
    sessionID,
    sequence: 1,
    payload: {
      selectedVersion: 1,
      clientID: 'browser-test-client',
      reconnectToken: 'a'.repeat(64),
      nextClientSequence,
    },
  };
}

function start(sessionID = 'session-1') {
  return {
    type: 'session.start',
    sessionID,
    sequence: 2,
    payload: { jjUserSide: 'black', chessUserSide: 'red', chessAISide: 'black' },
  };
}

function fullSnapshot(sessionID = 'session-1', data = snapshot()) {
  return {
    type: 'jj.snapshot',
    sessionID,
    sequence: 3,
    payload: { ...data, full: true },
  };
}

function ready(sessionID = 'session-1', data = snapshot()) {
  return {
    type: 'session.ready',
    sessionID,
    sequence: 4,
    payload: { boardHash: data.boardHash },
  };
}

function makeClient() {
  return new JJBridgeClient({
    WebSocketImpl: FakeWebSocket,
    clientID: 'browser-test-client',
    handshakeTimeoutMs: 1000,
    syncTimeoutMs: 1000,
  });
}

function makeRestoredClient(resumeState, onResumeState = () => {}) {
  return new JJBridgeClient({
    WebSocketImpl: FakeWebSocket,
    resumeState,
    onResumeState,
    handshakeTimeoutMs: 1000,
    syncTimeoutMs: 1000,
  });
}

test('bridge snapshot rejects invalid board, hash and timestamp shapes', () => {
  const valid = snapshot();
  assert.equal(normalizeBridgeSnapshot(valid).boardHash, valid.boardHash);
  assert.throws(() => normalizeBridgeSnapshot({ ...valid, board: valid.board.slice(0, 89) }), /90 格/);
  assert.throws(() => normalizeBridgeSnapshot({ ...valid, boardHash: 'wrong' }), /摘要/);
  assert.throws(() => normalizeBridgeSnapshot({ ...valid, observedAt: -1 }), /observedAt/);
});

test('invalid persisted resume state is ignored', () => {
  const client = makeRestoredClient({
    clientID: 'browser-test-client',
    sessionID: 'session-1',
    reconnectToken: 'not-a-token',
    nextClientSequence: 2,
    lastServerSequence: 4,
    url: 'ws://127.0.0.1:8765/',
  });
  assert.notEqual(client.clientID, 'browser-test-client');
  assert.equal(client.sessionID, null);
  assert.equal(client.reconnectToken, null);
  assert.equal(client.nextClientSequence, 1);
  assert.equal(client.lastServerSequence, 0);
});

test('browser client pairs, acknowledges full sync and accepts incremental snapshots', async () => {
  FakeWebSocket.instances = [];
  const client = makeClient();
  const readyEvent = event(client, 'ready');

  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const firstSocket = FakeWebSocket.instances.at(-1);
  firstSocket.open();
  assert.equal(firstSocket.sent[0].type, 'hello');
  assert.equal(firstSocket.sent[0].sequence, 0);
  firstSocket.server(hello());
  assert.equal(client.state, 'awaiting-sync');
  assert.equal(firstSocket.sent[0].payload.pairingToken, 'pairing-token');

  firstSocket.server(start());
  firstSocket.server(fullSnapshot());
  assert.equal(firstSocket.sent.at(-1).type, 'sync.ack');
  assert.equal(firstSocket.sent.at(-1).sequence, 1);
  firstSocket.server(ready());
  const synchronized = await readyEvent;
  assert.equal(synchronized.mapping.jjUserSide, 'black');
  assert.equal(client.state, 'ready');
  assert.equal(client.latestSnapshot.gameID, 'jj-test-game');

  const moved = snapshot({ sideToMove: 'black', observedAt: 101 });
  moved.board[82] = null;
  moved.board[65] = 'H';
  moved.boardHash = bridgeBoardHash(moved.board, moved.sideToMove);
  const updateEvent = event(client, 'snapshot');
  firstSocket.server({
    type: 'jj.snapshot',
    sessionID: 'session-1',
    sequence: 5,
    payload: { ...moved, full: false },
  });
  const update = await updateEvent;
  assert.equal(update.full, false);
  assert.equal(client.latestSnapshot.board[65], 'H');

  const beforeHash = client.latestSnapshot.boardHash;
  const afterBoard = client.latestSnapshot.board.slice();
  afterBoard[fromICCS('a3')] = null;
  afterBoard[fromICCS('a4')] = 'p';
  const expectedAfterHash = bridgeBoardHash(afterBoard, 'red');
  const acceptedEvent = event(client, 'move-accepted');
  const confirmedEvent = event(client, 'move-confirmed');
  client.sendChessMove({
    requestId: 'request-1',
    gameID: client.latestSnapshot.gameID,
    mover: 'black',
    from: 'a3',
    to: 'a4',
    beforeHash,
    expectedAfterHash,
  });
  firstSocket.server({
    type: 'chess.move.accepted',
    sessionID: 'session-1',
    sequence: 6,
    payload: {
      requestId: 'request-1',
      gameID: 'jj-test-game',
      mover: 'black',
      from: 'a3',
      to: 'a4',
      beforeHash,
      expectedAfterHash,
    },
  });
  assert.equal((await acceptedEvent).requestId, 'request-1');
  firstSocket.server({
    type: 'jj.snapshot',
    sessionID: 'session-1',
    sequence: 7,
    payload: {
      gameID: 'jj-test-game',
      board: afterBoard,
      sideToMove: 'red',
      phase: 'playing',
      observedAt: 102,
      boardHash: expectedAfterHash,
      full: false,
    },
  });
  assert.equal((await confirmedEvent).afterHash, expectedAfterHash);

  client.disconnect();
  assert.equal(client.state, 'disconnected');
});

test('browser client validates both JJ player-side mappings end to end', async () => {
  for (const mapping of [
    { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' },
    { jjUserSide: 'black', chessUserSide: 'red', chessAISide: 'black' },
  ]) {
    FakeWebSocket.instances = [];
    const client = makeClient();
    const readyEvent = event(client, 'ready');
    client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
    const socket = FakeWebSocket.instances.at(-1);
    socket.open();
    socket.server(hello());
    socket.server({ ...start(), payload: mapping });
    const current = snapshot();
    socket.server(fullSnapshot(undefined, current));
    socket.server(ready(undefined, current));
    const synchronized = await readyEvent;
    assert.deepEqual(synchronized.mapping, mapping);
    client.disconnect();
  }
});

test('browser client reconnects with the rotated token and preserves sequence state', async () => {
  FakeWebSocket.instances = [];
  const client = makeClient();
  const readyEvent = event(client, 'ready');
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const firstSocket = FakeWebSocket.instances.at(-1);
  firstSocket.open();
  firstSocket.server(hello());
  firstSocket.server(start());
  firstSocket.server(fullSnapshot());
  firstSocket.server(ready());
  await readyEvent;
  client.disconnect();

  client.connect({ url: 'ws://127.0.0.1:8765' });
  const secondSocket = FakeWebSocket.instances.at(-1);
  secondSocket.open();
  assert.equal(secondSocket.sent[0].payload.reconnectToken, 'a'.repeat(64));
  assert.equal(secondSocket.sent[0].sequence, 0);
  assert.equal(client.nextClientSequence, 2);

  const reconnectReady = event(client, 'ready');
  secondSocket.server({ ...hello(undefined, 2), sequence: 5 });
  secondSocket.server({ ...start(), sequence: 6 });
  secondSocket.server({ ...fullSnapshot(undefined, snapshot({ observedAt: 101 })), sequence: 7 });
  assert.equal(secondSocket.sent.at(-1).sequence, 2);
  secondSocket.server({
    ...ready(undefined, snapshot({ observedAt: 101 })),
    sequence: 8,
  });
  await reconnectReady;
  client.disconnect();
});

test('a fresh browser client restores session credentials and both sequence checkpoints', async () => {
  FakeWebSocket.instances = [];
  let persisted;
  const first = new JJBridgeClient({
    WebSocketImpl: FakeWebSocket,
    clientID: 'browser-test-client',
    onResumeState: (value) => { persisted = value; },
    handshakeTimeoutMs: 1000,
    syncTimeoutMs: 1000,
  });
  const firstReady = event(first, 'ready');
  first.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const firstSocket = FakeWebSocket.instances.at(-1);
  firstSocket.open();
  firstSocket.server(hello());
  firstSocket.server(start());
  firstSocket.server(fullSnapshot());
  firstSocket.server(ready());
  await firstReady;
  first.disconnect();

  assert.equal(persisted.sessionID, 'session-1');
  assert.equal(persisted.reconnectToken, 'a'.repeat(64));
  assert.equal(persisted.nextClientSequence, 2);
  assert.equal(persisted.lastServerSequence, 4);
  assert.equal(persisted.url, 'ws://127.0.0.1:8765/');

  FakeWebSocket.instances = [];
  const restored = makeRestoredClient(structuredClone(persisted));
  assert.equal(restored.clientID, 'browser-test-client');
  assert.equal(restored.reconnectToken, 'a'.repeat(64));
  assert.equal(restored.nextClientSequence, 2);
  assert.equal(restored.lastServerSequence, 4);
  const restoredReady = event(restored, 'ready');
  restored.connect({ url: 'ws://127.0.0.1:8765' });
  const secondSocket = FakeWebSocket.instances.at(-1);
  secondSocket.open();
  assert.equal(secondSocket.sent[0].type, 'hello');
  assert.equal(secondSocket.sent[0].payload.reconnectToken, 'a'.repeat(64));
  secondSocket.server({
    ...hello(undefined, 2),
    sequence: 5,
    payload: { ...hello(undefined, 2).payload, reconnectToken: 'b'.repeat(64) },
  });
  secondSocket.server({ ...start(), sequence: 6 });
  secondSocket.server({ ...fullSnapshot(undefined, snapshot({ observedAt: 101 })), sequence: 7 });
  assert.equal(secondSocket.sent.at(-1).sequence, 2);
  secondSocket.server({ ...ready(undefined, snapshot({ observedAt: 101 })), sequence: 8 });
  await restoredReady;
  assert.equal(restored.state, 'ready');
  restored.disconnect();
});

test('browser client fails closed on a mismatched full-sync hash', async () => {
  FakeWebSocket.instances = [];
  const client = makeClient();
  const errorEvent = event(client, 'error');
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const socket = FakeWebSocket.instances.at(-1);
  socket.open();
  socket.server(hello());
  socket.server(start());
  socket.server({
    ...fullSnapshot(),
    payload: { ...snapshot(), boardHash: 'wrong', full: true },
  });
  const error = await errorEvent;
  assert.match(error.message, /摘要/);
  assert.equal(client.state, 'error');
  assert.equal(socket.closeCode, 1002);
});

test('browser client rejects a server sequence jump before accepting a snapshot', async () => {
  FakeWebSocket.instances = [];
  const client = makeClient();
  const errorEvent = event(client, 'error');
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const socket = FakeWebSocket.instances.at(-1);
  socket.open();
  socket.server({ ...hello(), sequence: 2 });
  const error = await errorEvent;
  assert.match(error.message, /重复或跳跃/);
  assert.equal(client.state, 'error');
});

test('browser client exposes WebSocket close diagnostics', () => {
  FakeWebSocket.instances = [];
  const client = makeClient();
  let closeDetail;
  client.on('socket-closed', (detail) => { closeDetail = detail; });
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const socket = FakeWebSocket.instances.at(-1);
  socket.close(1006, 'peer reset');
  assert.equal(client.state, 'disconnected');
  assert.match(client.lastError.message, /code=1006/);
  assert.match(client.lastError.message, /wasClean=false/);
  assert.equal(closeDetail.code, 1006);
  assert.equal(closeDetail.wasClean, false);
  assert.equal(closeDetail.reason, 'peer reset');
});

test('browser client distinguishes an adapter fault from an intentional user disconnect', () => {
  FakeWebSocket.instances = [];
  const client = makeClient();
  let closeDetail;
  client.on('socket-closed', (detail) => { closeDetail = detail; });
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const socket = FakeWebSocket.instances.at(-1);
  client.disconnect('adapter-fault');
  assert.equal(socket.closeCode, 1000);
  assert.equal(socket.closeReason, 'adapter-fault');
  assert.equal(closeDetail.reason, 'adapter-fault');
  assert.equal(client.state, 'disconnected');
});

test('pausing a mismatched game keeps the WebSocket connected for diagnosis', () => {
  FakeWebSocket.instances = [];
  const client = makeClient();
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const socket = FakeWebSocket.instances.at(-1);
  socket.open();
  socket.server(hello());
  socket.server(start());
  socket.server(fullSnapshot());
  socket.server(ready());
  assert.equal(client.state, 'ready');

  client.pause('adapter-fault');
  assert.equal(client.state, 'pausing');
  assert.equal(socket.readyState, FakeWebSocket.OPEN);
  assert.equal(socket.closeCode, null);
  assert.equal(socket.sent.at(-1).type, 'session.pause');
  assert.equal(socket.sent.at(-1).payload.reason, 'adapter-fault');

  let pauseEvent;
  client.on('paused', (detail) => { pauseEvent = detail; });
  socket.server({ type: 'session.paused', sessionID: 'session-1', sequence: 5, payload: { reason: 'adapter-fault' } });
  assert.equal(client.state, 'paused');
  assert.deepEqual(pauseEvent, { reason: 'adapter-fault' });
  assert.equal(socket.readyState, FakeWebSocket.OPEN);
});

test('adapter pause preserves a readable validation reason for server diagnostics', () => {
  FakeWebSocket.instances = [];
  const client = makeClient();
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const socket = FakeWebSocket.instances.at(-1);
  socket.open();
  socket.server(hello());
  socket.server(start());
  socket.server(fullSnapshot());
  socket.server(ready());
  client.pause('adapter-fault:Chess 当前局面与 JJ 快照不一致');
  assert.equal(socket.sent.at(-1).payload.reason, 'adapter-fault:Chess 当前局面与 JJ 快照不一致');
});

test('browser client allows a slower local WebSocket upgrade before retrying', () => {
  FakeWebSocket.instances = [];
  const client = new JJBridgeClient({ WebSocketImpl: FakeWebSocket });
  assert.equal(client.handshakeTimeoutMs, 5000);
});

test('a stopped session clears resumable credentials', async () => {
  FakeWebSocket.instances = [];
  let persisted;
  const client = new JJBridgeClient({
    WebSocketImpl: FakeWebSocket,
    clientID: 'browser-test-client',
    onResumeState: (value) => { persisted = value; },
    handshakeTimeoutMs: 1000,
    syncTimeoutMs: 1000,
  });
  const readyEvent = event(client, 'ready');
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'pairing-token' });
  const socket = FakeWebSocket.instances.at(-1);
  socket.open();
  socket.server(hello());
  socket.server(start());
  socket.server(fullSnapshot());
  socket.server(ready());
  await readyEvent;
  socket.server({ type: 'session.stopped', sessionID: 'session-1', sequence: 5 });
  assert.equal(client.state, 'stopped');
  assert.equal(client.reconnectToken, null);
  assert.equal(persisted.reconnectToken, null);
  assert.equal(persisted.sessionID, null);
});

test('delayed close from retired socket cannot clear a newly connected socket', () => {
  const client = makeClient();
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'old' });
  const old = FakeWebSocket.instances.at(-1);
  const delayedClose = old.onclose;
  old.onclose = null;
  client.disconnect('superseded-by-new-game');
  client.connect({ url: 'ws://127.0.0.1:8765', pairingToken: 'new' });
  const fresh = FakeWebSocket.instances.at(-1);
  delayedClose({ code: 1000, wasClean: true, reason: 'superseded-by-new-game' });
  assert.equal(client.socket, fresh);
  assert.equal(client.state, 'connecting');
  fresh.close();
});
