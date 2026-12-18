import test from 'node:test';
import assert from 'node:assert/strict';
import { BLACK, RED, initialBoard, positionKey } from '../src/rules.js';
import { parseJJArchive } from '../src/jj-archive.js';

const INITIAL_FEN = 'rnbakabnr/9/1c5c1/p1p1p1p1p/9/9/P1P1P1P1P/1C5C1/9/RNBAKABNR';
const BLACK_CHECKMATED_FEN = '4k4/3RRR3/9/9/9/9/9/9/9/4K4';

test('replays JJ archive moves using its observed w=black side convention', () => {
  const result = parseJJArchive(`fen ${INITIAL_FEN} w moves h2e2 b7e7`);

  assert.equal(result.initialSide, BLACK);
  assert.equal(result.sideToMove, BLACK);
  assert.deepEqual(result.moves, [
    { from: 'h2', to: 'e2' },
    { from: 'b7', to: 'e7' },
  ]);
  assert.equal(result.positions.length, 3);
  assert.equal(result.board[22], 'c');
  assert.equal(result.board[70], 'C');
  assert.equal(result.status.over, false);
});

test('maps JJ archive b marker to red and validates the first move against the board', () => {
  const result = parseJJArchive(`fen ${INITIAL_FEN} b moves h7e7`);

  assert.equal(result.initialSide, RED);
  assert.equal(result.sideToMove, BLACK);
  assert.equal(result.moves[0].from, 'h7');
});

test('returns the final standard board key for an archive without moves', () => {
  const result = parseJJArchive(`fen ${INITIAL_FEN} w moves`);

  assert.deepEqual(result.board, initialBoard());
  assert.equal(result.positionKey, positionKey(initialBoard(), BLACK));
  assert.equal(result.positions.length, 1);
});

test('rejects malformed, wrong-side, illegal, and post-game archive moves', () => {
  assert.throws(() => parseJJArchive('fen invalid w moves'), /FEN/);
  assert.throws(() => parseJJArchive(`fen ${INITIAL_FEN} x moves h2e2`), /标记无效/);
  assert.throws(() => parseJJArchive(`fen ${INITIAL_FEN} w moves h2e9`), /不符合/);
  assert.throws(() => parseJJArchive(`fen ${INITIAL_FEN} w moves h7e7`), /当前行棋方棋子/);
  assert.throws(() => parseJJArchive(`fen ${BLACK_CHECKMATED_FEN} w moves e0e1`), /第 1 着开始时棋局已经结束/);
});
