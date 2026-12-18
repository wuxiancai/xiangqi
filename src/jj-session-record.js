import { toICCS } from './rules.js';

const SIDES = new Set(['red', 'black']);

/** Convert a completed local JJ bridge game into the app's existing study schema. */
export function createJJSessionRecord({ history, mapping, result, title, id }) {
  if (!Array.isArray(history)) throw new Error('JJ 对局历史必须是数组');
  if (!mapping || !SIDES.has(mapping.chessAISide) || !SIDES.has(mapping.chessUserSide)
      || !SIDES.has(mapping.jjUserSide)
      || mapping.chessAISide !== mapping.jjUserSide
      || mapping.chessUserSide === mapping.chessAISide) {
    throw new Error('JJ 对局执方映射无效');
  }
  if (!['红胜', '黑胜', '和棋', '未完'].includes(result)) throw new Error('JJ 对局结果无效');
  const engineSide = mapping.chessAISide;
  const opponentSide = engineSide === 'red' ? 'black' : 'red';
  const moves = history.map((entry, index) => {
    if (!entry?.move || !Number.isSafeInteger(entry.move.from) || !Number.isSafeInteger(entry.move.to)
        || entry.move.from < 0 || entry.move.from >= 90 || entry.move.to < 0 || entry.move.to >= 90
        || entry.move.from === entry.move.to) {
      throw new Error(`JJ 对局第 ${index + 1} 着坐标无效`);
    }
    return { from: toICCS(entry.move.from), to: toICCS(entry.move.to) };
  });

  return {
    schema: 'xiangqi-study/v1',
    id: id ?? globalThis.crypto?.randomUUID?.() ?? `jj-game-${Date.now()}`,
    title: title ?? `JJ 对局 ${new Date().toLocaleString('zh-CN')}`,
    category: ['现代对局'],
    players: {
      [engineSide]: '楚河 · Pikafish',
      [opponentSide]: 'JJ 对手',
    },
    result,
    source: { name: 'JJ 象棋本机联动', rights: '用户本机记录' },
    initialPosition: 'standard',
    moves,
    annotations: {},
    tags: ['JJ 联动', 'Pikafish 自动对弈'],
    userImported: true,
  };
}
