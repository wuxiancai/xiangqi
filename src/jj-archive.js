import {
  applyMove,
  fromICCS,
  gameStatus,
  legalMoves,
  otherSide,
  parseFEN,
  positionKey,
  sameMove,
  sideOf,
  toICCS,
} from './rules.js';

const JJ_ARCHIVE_SIDE_TO_MOVE = Object.freeze({ w: 'black', b: 'red' });

export function parseJJArchive(archive) {
  if (typeof archive !== 'string' || !archive.trim()) throw new Error('JJ 棋局归档必须是非空文本');

  const tokens = archive.trim().split(/\s+/);
  if (tokens.length < 4 || tokens[0] !== 'fen' || tokens[3] !== 'moves') {
    throw new Error('JJ 棋局归档格式必须为 fen <局面> <w|b> moves <ICCS 着法...>');
  }

  const fenActiveColor = tokens[2];
  const initialSide = JJ_ARCHIVE_SIDE_TO_MOVE[fenActiveColor];
  if (!initialSide) throw new Error(`JJ 棋局归档行棋方标记无效：${fenActiveColor}`);

  const fen = `${tokens[1]} ${fenActiveColor}`;
  const initialPosition = parseFEN(fen);
  let board = initialPosition.board.slice();
  let sideToMove = initialSide;
  const positions = [board.slice()];
  const moves = [];
  const moveTokens = tokens.slice(4);

  if (moveTokens.length && gameStatus(board, sideToMove).over) {
    throw new Error('第 1 着开始时棋局已经结束');
  }

  for (let index = 0; index < moveTokens.length; index += 1) {
    const token = moveTokens[index];
    if (!/^[a-i][0-9][a-i][0-9]$/.test(token)) {
      throw new Error(`第 ${index + 1} 着坐标无效：${token}`);
    }

    const move = { from: fromICCS(token.slice(0, 2)), to: fromICCS(token.slice(2, 4)) };
    if (sideOf(board[move.from]) !== sideToMove) {
      throw new Error(`第 ${index + 1} 着起点没有当前行棋方棋子：${token}`);
    }
    if (!legalMoves(board, sideToMove).some((candidate) => sameMove(candidate, move))) {
      throw new Error(`第 ${index + 1} 着不符合中国象棋规则：${token}`);
    }

    board = applyMove(board, move);
    moves.push({ from: toICCS(move.from), to: toICCS(move.to) });
    sideToMove = otherSide(sideToMove);
    positions.push(board.slice());

    if (index < moveTokens.length - 1 && gameStatus(board, sideToMove).over) {
      throw new Error(`第 ${index + 2} 着开始时棋局已经结束`);
    }
  }

  return {
    fen,
    fenActiveColor,
    initialSide,
    initialBoard: initialPosition.board.slice(),
    board,
    sideToMove,
    moves,
    positions,
    positionKey: positionKey(board, sideToMove),
    status: gameStatus(board, sideToMove),
  };
}
