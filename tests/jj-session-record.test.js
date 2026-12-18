import test from 'node:test';
import assert from 'node:assert/strict';
import { validateAndReplay } from '../src/rules.js';
import { createJJSessionRecord } from '../src/jj-session-record.js';

test('creates a JJ archive in the existing study schema with correct player sides', () => {
  const record = createJJSessionRecord({
    id: 'jj-test-1',
    title: 'JJ 测试对局',
    history: [{ move: { from: 54, to: 45 } }],
    mapping: { jjUserSide: 'red', chessAISide: 'red', chessUserSide: 'black' },
    result: '未完',
  });

  assert.equal(record.schema, 'xiangqi-study/v1');
  assert.deepEqual(record.players, { red: '楚河 · Pikafish', black: 'JJ 对手' });
  assert.deepEqual(record.moves, [{ from: 'a6', to: 'a5' }]);
  assert.equal(record.source.name, 'JJ 象棋本机联动');
  assert.deepEqual(validateAndReplay(record).moves, [{ from: 54, to: 45 }]);
});

test('rejects inconsistent JJ/Chess side mappings and malformed moves', () => {
  assert.throws(() => createJJSessionRecord({
    history: [], mapping: { jjUserSide: 'red', chessAISide: 'black', chessUserSide: 'red' }, result: '未完',
  }), /执方映射无效/);
  assert.throws(() => createJJSessionRecord({
    history: [{ move: { from: -1, to: 90 } }],
    mapping: { jjUserSide: 'red', chessAISide: 'red', chessUserSide: 'black' }, result: '未完',
  }), /坐标/);
});
