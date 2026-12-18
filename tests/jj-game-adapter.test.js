import test from 'node:test';
import assert from 'node:assert/strict';
import { applyMove, fromICCS, initialBoard, legalMoves, positionKey, toICCS } from '../src/rules.js';
import { inferBridgeMove, JJGameAdapter } from '../src/jj-game-adapter.js';

function snapshot(board, sideToMove, overrides = {}) {
  return {
    gameID: 'game-1',
    board: board.slice(),
    sideToMove,
    phase: 'playing',
    observedAt: 100,
    boardHash: positionKey(board, sideToMove),
    ...overrides,
  };
}

function game(board, side, history = []) {
  return { board: board.slice(), side, history, gameOver: false };
}

function moveEvent(beforeBoard, beforeSide, move, origin = 'ai') {
  const afterBoard = applyMove(beforeBoard, move);
  return {
    move,
    mover: beforeSide,
    beforeHash: positionKey(beforeBoard, beforeSide),
    afterHash: positionKey(afterBoard, beforeSide === 'red' ? 'black' : 'red'),
    origin,
    afterBoard,
  };
}

test('infers exactly one legal bridge move and rejects multi-square differences', () => {
  const beforeBoard = initialBoard();
  const move = { from: fromICCS('a6'), to: fromICCS('a5') };
  const afterBoard = applyMove(beforeBoard, move);
  const inferred = inferBridgeMove(snapshot(beforeBoard, 'red'), snapshot(afterBoard, 'black', { observedAt: 101 }));
  assert.deepEqual(inferred.iccs, { from: 'a6', to: 'a5' });
  assert.equal(inferred.mover, 'red');

  const invalid = afterBoard.slice();
  invalid[fromICCS('c6')] = null;
  invalid[fromICCS('c5')] = 'P';
  assert.throws(() => inferBridgeMove(snapshot(beforeBoard, 'red'), snapshot(invalid, 'black')), /变化格数/);
});

test('adapter refuses unknown-phase network snapshots even when the board hash is unchanged', async () => {
  let current = game(initialBoard(), 'black');
  const faults = [];
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'black',
    sendChessMove: () => assert.fail('unknown snapshots must never authorize a move'),
    applyExternalMove: async () => {},
    scheduleAiMove: () => assert.fail('unknown snapshots must not schedule AI'),
    onFault: (error) => faults.push(error.message),
  });
  const initial = snapshot(initialBoard(), 'black');
  const rejected = await adapter.onReady({
    snapshot: { ...initial, phase: 'unknown' },
    mapping: { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' },
  });
  assert.equal(rejected.matched, false);
  assert.match(faults.at(-1), /尚未确认/);

  await adapter.onReady({
    snapshot: initial,
    mapping: { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' },
  });
  await adapter.onSnapshot({
    snapshot: { ...initial, phase: 'unknown', observedAt: 101 },
    mapping: adapter.mapping,
  });
  assert.match(faults.at(-1), /已暂停/);
  assert.equal(adapter.ready, false);
});

test('adapter forwards AI moves and applies the following JJ user move once', async () => {
  let current = game(initialBoard(), 'black');
  const sentMoves = [];
  const scheduled = [];
  const faults = [];
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'red',
    sendChessMove: (request) => sentMoves.push(request),
    applyExternalMove: async (move) => {
      const next = applyMove(current.board, move);
      current = game(next, 'black');
    },
    scheduleAiMove: () => scheduled.push(positionKey(current.board, current.side)),
    onFault: (error) => faults.push(error.message),
    makeRequestID: () => 'request-1',
  });

  const initial = snapshot(initialBoard(), 'black');
  await adapter.onReady({ snapshot: initial, mapping: { jjUserSide: 'black', chessUserSide: 'red', chessAISide: 'black' } });
  assert.equal(scheduled.length, 1);

  const aiMove = { from: fromICCS('a3'), to: fromICCS('a4') };
  const aiEvent = moveEvent(current.board, current.side, aiMove);
  current = game(aiEvent.afterBoard, 'red', [{ move: aiMove, previousBoard: current.board, previousSide: 'black' }]);
  adapter.onLocalMove(aiEvent);
  assert.equal(sentMoves.length, 1);
  assert.equal(sentMoves[0].requestId, 'request-1');
  assert.equal(sentMoves[0].from, 'a3');
  assert.equal(sentMoves[0].to, 'a4');

  await adapter.onSnapshot({
    snapshot: snapshot(current.board, 'red', { observedAt: 101 }),
    mapping: adapter.mapping,
  });
  assert.equal(adapter.pendingMove, null);

  const userMove = { from: fromICCS('a6'), to: fromICCS('a5') };
  const userBoard = applyMove(current.board, userMove);
  const userSnapshot = snapshot(userBoard, 'black', { observedAt: 102 });
  await adapter.onSnapshot({ snapshot: userSnapshot, mapping: adapter.mapping });
  assert.equal(positionKey(current.board, current.side), userSnapshot.boardHash);
  assert.equal(scheduled.length, 2);
  assert.deepEqual(faults, []);
});

test('JJ red mapping applies the black opponent reply to Chess and schedules the next red AI move', async () => {
  const opening = initialBoard();
  const chessRedMove = { from: fromICCS('h7'), to: fromICCS('g7') };
  const afterChessRed = applyMove(opening, chessRedMove);
  const jjBlackMove = { from: fromICCS('b2'), to: fromICCS('e2') };
  const afterJJBlack = applyMove(afterChessRed, jjBlackMove);
  let current = game(afterChessRed, 'black', [{
    move: chessRedMove,
    previousBoard: opening,
    previousSide: 'red',
  }]);
  const applied = [];
  const scheduled = [];
  const sentMoves = [];
  const faults = [];
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'black',
    sendChessMove: (request) => sentMoves.push(request),
    applyExternalMove: async (move) => {
      applied.push(move);
      current = game(applyMove(current.board, move), 'red');
    },
    scheduleAiMove: () => scheduled.push(positionKey(current.board, current.side)),
    onFault: (error) => faults.push(error.message),
    makeRequestID: () => 'red-again-request',
  });

  const mapping = { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' };
  const initialSnapshot = snapshot(afterChessRed, 'black', { observedAt: 101 });
  const ready = await adapter.onReady({ snapshot: initialSnapshot, mapping });
  assert.equal(ready.matched, true);
  assert.equal(current.side, 'black');
  assert.equal(scheduled.length, 0);

  const blackSnapshot = snapshot(afterJJBlack, 'red', { observedAt: 102 });
  await adapter.onSnapshot({ snapshot: blackSnapshot, mapping });
  assert.deepEqual(applied, [jjBlackMove]);
  assert.equal(positionKey(current.board, current.side), blackSnapshot.boardHash);
  assert.deepEqual(scheduled, [blackSnapshot.boardHash]);

  const nextRedMove = legalMoves(current.board, 'red')[0];
  const redEvent = moveEvent(current.board, current.side, nextRedMove);
  current = game(redEvent.afterBoard, 'black', [{
    move: nextRedMove,
    previousBoard: current.board,
    previousSide: 'red',
  }]);
  adapter.onLocalMove(redEvent);
  assert.equal(sentMoves.length, 1);
  assert.equal(sentMoves[0].mover, 'red');
  assert.equal(sentMoves[0].beforeHash, blackSnapshot.boardHash);
  assert.deepEqual(faults, []);

  await adapter.onSnapshot({
    snapshot: snapshot(current.board, 'black', { observedAt: 103 }),
    mapping,
  });
  assert.equal(adapter.pendingMove, null);
  assert.deepEqual(faults, []);
});

test('adapter adopts the already-played first AI move when connecting with JJ red mapping', async () => {
  const beforeBoard = initialBoard();
  const aiMove = { from: fromICCS('a6'), to: fromICCS('a5') };
  const afterBoard = applyMove(beforeBoard, aiMove);
  const sentMoves = [];
  const current = game(afterBoard, 'black', [{ move: aiMove, previousBoard: beforeBoard, previousSide: 'red' }]);
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'black',
    sendChessMove: (request) => sentMoves.push(request),
    applyExternalMove: async () => {},
    scheduleAiMove: () => {},
    makeRequestID: () => 'first-ai-request',
  });

  const result = await adapter.onReady({
    snapshot: snapshot(beforeBoard, 'red'),
    mapping: { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' },
  });
  assert.equal(result.sentMove, true);
  assert.equal(sentMoves.length, 1);
  assert.equal(sentMoves[0].requestId, 'first-ai-request');
  assert.equal(sentMoves[0].from, toICCS(aiMove.from));
  assert.equal(sentMoves[0].expectedAfterHash, positionKey(afterBoard, 'black'));
});

test('adapter adopts JJ black position after the red first move and immediately schedules black AI', async () => {
  const beforeBoard = initialBoard();
  const redFirstMove = { from: fromICCS('b7'), to: fromICCS('f7') };
  const afterRedMove = applyMove(beforeBoard, redFirstMove);
  let current = game(beforeBoard, 'red');
  const scheduled = [];
  const sentMoves = [];
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'red',
    sendChessMove: (request) => sentMoves.push(request),
    applyExternalMove: async () => assert.fail('the initial red move is already in the adopted snapshot'),
    scheduleAiMove: () => scheduled.push(positionKey(current.board, current.side)),
    adoptPosition: async ({ snapshot: liveSnapshot }) => {
      current = game(liveSnapshot.board, liveSnapshot.sideToMove);
    },
  });

  const liveSnapshot = snapshot(afterRedMove, 'black');
  const result = await adapter.onReady({
    snapshot: liveSnapshot,
    mapping: { jjUserSide: 'black', chessUserSide: 'red', chessAISide: 'black' },
  });

  assert.equal(result.matched, true);
  assert.equal(result.adoptedPosition, true);
  assert.equal(adapter.ready, true);
  assert.equal(current.side, 'black');
  assert.equal(positionKey(current.board, current.side), liveSnapshot.boardHash);
  assert.deepEqual(scheduled, [liveSnapshot.boardHash]);
  assert.deepEqual(sentMoves, []);
});

test('adapter recovers exactly one JJ user move missed during a WebSocket interruption', async () => {
  const beforeBoard = initialBoard();
  const aiMove = { from: fromICCS('a3'), to: fromICCS('a4') };
  const afterAiBoard = applyMove(beforeBoard, aiMove);
  const userMove = { from: fromICCS('a6'), to: fromICCS('a5') };
  const afterUserBoard = applyMove(afterAiBoard, userMove);
  let current = game(afterAiBoard, 'red', [{
    move: aiMove,
    previousBoard: beforeBoard,
    previousSide: 'black',
  }]);
  const scheduled = [];
  const applied = [];
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'red',
    sendChessMove: () => assert.fail('recovered user move must not be sent to JJ'),
    applyExternalMove: async (move, context) => {
      applied.push({ move, recoveredAfterReconnect: context.recoveredAfterReconnect });
      current = game(applyMove(current.board, move), 'black');
    },
    scheduleAiMove: () => scheduled.push(positionKey(current.board, current.side)),
  });

  const previousSnapshot = snapshot(afterAiBoard, 'red', { observedAt: 101 });
  const latestSnapshot = snapshot(afterUserBoard, 'black', { observedAt: 103 });
  const result = await adapter.onReady({
    snapshot: latestSnapshot,
    previousSnapshot,
    mapping: { jjUserSide: 'black', chessUserSide: 'red', chessAISide: 'black' },
  });

  assert.equal(result.matched, true);
  assert.equal(result.recoveredUserMove, true);
  assert.deepEqual(applied, [{ move: userMove, recoveredAfterReconnect: true }]);
  assert.equal(positionKey(current.board, current.side), latestSnapshot.boardHash);
  assert.equal(scheduled.length, 1);
});

test('adapter adopts the current JJ position when no prior snapshot exists', async () => {
  const localBoard = initialBoard();
  localBoard[fromICCS('a6')] = null;
  localBoard[fromICCS('a5')] = 'P';
  let current = game(localBoard, 'black');
  const observed = initialBoard();
  observed[fromICCS('h7')] = null;
  observed[fromICCS('e7')] = 'C';
  const scheduled = [];
  const adopted = [];
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'black',
    sendChessMove: () => assert.fail('fresh standard start must reset before sending'),
    applyExternalMove: async () => {},
    scheduleAiMove: () => scheduled.push(positionKey(current.board, current.side)),
    adoptPosition: async ({ snapshot: currentSnapshot }) => {
      adopted.push(currentSnapshot.boardHash);
      current = game(currentSnapshot.board, currentSnapshot.sideToMove);
    },
  });
  const result = await adapter.onReady({
    snapshot: snapshot(observed, 'red'),
    mapping: { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' },
  });
  assert.equal(result.matched, true);
  assert.equal(result.adoptedPosition, true);
  assert.deepEqual(adopted, [positionKey(observed, 'red')]);
  assert.equal(current.history.length, 0);
  assert.equal(current.side, 'red');
  assert.deepEqual(current.board, observed);
  assert.equal(scheduled.length, 1);
  assert.equal(adapter.ready, true);
});

test('adapter adopts the current JJ position despite a stale reconnect snapshot', async () => {
  let current = game(initialBoard(), 'red');
  const staleSnapshot = snapshot(initialBoard(), 'red', { observedAt: 90 });
  const redMove = { from: fromICCS('h7'), to: fromICCS('e7') };
  const blackMove = { from: fromICCS('h0'), to: fromICCS('g2') };
  const afterRed = applyMove(initialBoard(), redMove);
  const observedBoard = applyMove(afterRed, blackMove);
  const observed = snapshot(observedBoard, 'red', { observedAt: 104 });
  const adopted = [];
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'black',
    sendChessMove: () => assert.fail('adopting an existing position must not send a move'),
    applyExternalMove: async () => assert.fail('a stale two-ply snapshot must not be inferred as one move'),
    scheduleAiMove: () => {},
    adoptPosition: async ({ snapshot: currentSnapshot }) => {
      adopted.push(currentSnapshot.boardHash);
      current = game(currentSnapshot.board, currentSnapshot.sideToMove);
    },
    adoptSnapshot: async () => assert.fail('JJ must not be reconstructed from the standard opening'),
    onFault: (error) => assert.fail(`position adoption must not fault: ${error.message}`),
  });

  const result = await adapter.onReady({
    snapshot: observed,
    previousSnapshot: staleSnapshot,
    mapping: { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' },
  });

  assert.equal(result.matched, true);
  assert.equal(result.adoptedPosition, true);
  assert.deepEqual(adopted, [observed.boardHash]);
  assert.deepEqual(current.board, observedBoard);
  assert.equal(current.side, 'red');
  assert.equal(adapter.ready, true);
});

test('adapter pauses when local and bridge positions cannot be reconciled', async () => {
  const localBoard = initialBoard();
  localBoard[fromICCS('a6')] = null;
  localBoard[fromICCS('a5')] = 'P';
  const faults = [];
  const adapter = new JJGameAdapter({
    getGame: () => game(localBoard, 'black'),
    getMode: () => 'ai',
    getUserSide: () => 'black',
    sendChessMove: () => {},
    applyExternalMove: async () => {},
    scheduleAiMove: () => {},
    onFault: (error) => faults.push(error.message),
  });
  const result = await adapter.onReady({
    snapshot: snapshot(initialBoard(), 'red'),
    mapping: { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' },
  });
  assert.equal(result.matched, false);
  assert.match(faults[0], /局面与 JJ 快照不一致/);
});

test('manual pause keeps the adapter ready, mirrors both sides, and resumes on the current AI turn', async () => {
  let current = game(initialBoard(), 'red');
  const scheduled = [];
  const sent = [];
  const faults = [];
  const mapping = { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' };
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'black',
    sendChessMove: (request) => sent.push(request),
    applyExternalMove: async (move) => {
      current = game(applyMove(current.board, move), current.side === 'red' ? 'black' : 'red');
    },
    scheduleAiMove: () => scheduled.push(positionKey(current.board, current.side)),
    onFault: (error) => faults.push(error.message),
  });
  await adapter.onReady({ snapshot: snapshot(current.board, current.side), mapping });
  assert.equal(scheduled.length, 1);
  adapter.pauseAutoPlay();
  assert.equal(adapter.ready, true);
  const manualRed = moveEvent(current.board, current.side, { from: fromICCS('a6'), to: fromICCS('a5') });
  adapter.onLocalMove(manualRed); // a late AI result must not produce a command
  assert.equal(sent.length, 0);
  await adapter.onSnapshot({ snapshot: snapshot(manualRed.afterBoard, 'black', { observedAt: 101 }), mapping });
  const manualBlack = moveEvent(current.board, current.side, { from: fromICCS('a3'), to: fromICCS('a4') });
  await adapter.onSnapshot({ snapshot: snapshot(manualBlack.afterBoard, 'red', { observedAt: 102 }), mapping });
  assert.equal(positionKey(current.board, current.side), adapter.lastSnapshot.boardHash);
  assert.equal(scheduled.length, 1);
  assert.equal(adapter.resumeAutoPlay(), true);
  assert.equal(scheduled.length, 2);
  assert.equal(adapter.ready, true);
  assert.deepEqual(faults, []);
});

test('pause drains an already-sent move, blocks further AI, and survives a full resync', async () => {
  let current = game(initialBoard(), 'red');
  const mapping = { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' };
  const scheduled = [];
  const sent = [];
  const faults = [];
  const adapter = new JJGameAdapter({
    getGame: () => current,
    getMode: () => 'ai',
    getUserSide: () => 'black',
    sendChessMove: (request) => sent.push(request),
    applyExternalMove: async (move) => {
      current = game(applyMove(current.board, move), current.side === 'red' ? 'black' : 'red');
    },
    scheduleAiMove: () => scheduled.push(positionKey(current.board, current.side)),
    onFault: (error) => faults.push(error.message),
  });
  const original = snapshot(current.board, current.side);
  await adapter.onReady({ snapshot: original, mapping });
  const ai = moveEvent(current.board, current.side, { from: fromICCS('a6'), to: fromICCS('a5') });
  current = game(ai.afterBoard, 'black');
  adapter.onLocalMove(ai);
  adapter.pauseAutoPlay();
  assert.equal(adapter.resumeAutoPlay(), false);
  const confirmed = snapshot(current.board, current.side, { observedAt: 101 });
  await adapter.onSnapshot({ snapshot: confirmed, mapping });
  assert.equal(adapter.pendingMove, null);
  assert.equal(adapter.ready, true);
  const reply = moveEvent(current.board, current.side, { from: fromICCS('a3'), to: fromICCS('a4') });
  const replySnapshot = snapshot(reply.afterBoard, 'red', { observedAt: 102 });
  await adapter.onSnapshot({ snapshot: replySnapshot, mapping });
  assert.equal(scheduled.length, 1);
  adapter.reset();
  await adapter.onReady({ snapshot: replySnapshot, mapping });
  assert.equal(adapter.autoPaused, true);
  assert.equal(scheduled.length, 1);
  assert.equal(sent.length, 1);
  assert.equal(adapter.resumeAutoPlay(), true);
  assert.equal(scheduled.length, 2);
  assert.deepEqual(faults, []);
});
