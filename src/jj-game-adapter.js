import {
  applyMove,
  gameStatus,
  legalMoves,
  otherSide,
  positionKey,
  sameMove,
  sideOf,
  toICCS,
} from './rules.js';

function requestID() {
  return globalThis.crypto?.randomUUID?.() ?? `jj-move-${Date.now()}-${Math.random().toString(36).slice(2, 9)}`;
}

export function inferBridgeMove(previousSnapshot, currentSnapshot) {
  if (!previousSnapshot || !currentSnapshot) throw new Error('缺少联动前后棋盘');
  if (previousSnapshot.gameID !== currentSnapshot.gameID) throw new Error('联动对局身份已经变化');
  if (currentSnapshot.sideToMove !== otherSide(previousSnapshot.sideToMove)) throw new Error('联动棋盘行棋方没有按单步切换');
  if (previousSnapshot.phase !== 'playing' || currentSnapshot.phase !== 'playing') throw new Error('联动对局阶段不允许确认着法');
  if (gameStatus(previousSnapshot.board, previousSnapshot.sideToMove).over) throw new Error('联动前一局面已经结束');

  const changed = [];
  for (let square = 0; square < 90; square += 1) {
    if (previousSnapshot.board[square] !== currentSnapshot.board[square]) changed.push(square);
  }
  if (changed.length !== 2) throw new Error(`联动棋盘变化格数为 ${changed.length}，无法识别单步着法`);
  const from = changed.find((square) => previousSnapshot.board[square] && currentSnapshot.board[square] === null);
  const to = changed.find((square) => currentSnapshot.board[square] && currentSnapshot.board[square] !== previousSnapshot.board[square]);
  if (from === undefined || to === undefined || sideOf(previousSnapshot.board[from]) !== previousSnapshot.sideToMove) {
    throw new Error('联动棋盘变化无法形成当前行棋方的起点和落点');
  }
  const move = { from, to };
  if (!legalMoves(previousSnapshot.board, previousSnapshot.sideToMove).some((candidate) => sameMove(candidate, move))) {
    throw new Error('联动棋盘差分对应的着法不合法');
  }
  const expectedBoard = applyMove(previousSnapshot.board, move);
  if (expectedBoard.some((piece, square) => piece !== currentSnapshot.board[square])) {
    throw new Error('联动棋盘差分与规则结果不一致');
  }
  return {
    move,
    iccs: { from: toICCS(from), to: toICCS(to) },
    mover: previousSnapshot.sideToMove,
    beforeHash: previousSnapshot.boardHash,
    afterHash: currentSnapshot.boardHash,
  };
}

export class JJGameAdapter {
  constructor({
    getGame,
    getMode,
    getUserSide,
    sendChessMove,
    applyExternalMove,
    scheduleAiMove,
    adoptPosition = null,
    onFault = () => {},
    makeRequestID = requestID,
  }) {
    this.getGame = getGame;
    this.getMode = getMode;
    this.getUserSide = getUserSide;
    this.sendChessMove = sendChessMove;
    this.applyExternalMove = applyExternalMove;
    this.scheduleAiMove = scheduleAiMove;
    this.adoptPosition = adoptPosition;
    this.onFault = onFault;
    this.makeRequestID = makeRequestID;
    this.autoPaused = false;
    this.mapping = null;
    this.lastSnapshot = null;
    this.pendingMove = null;
    this.ready = false;
    this.applyingExternal = false;
  }

  reset() {
    this.mapping = null;
    this.lastSnapshot = null;
    this.pendingMove = null;
    this.ready = false;
    this.applyingExternal = false;
  }

  pauseAutoPlay() {
    this.autoPaused = true;
  }

  resumeAutoPlay() {
    if (!this.ready || this.pendingMove || this.applyingExternal
      || this.lastSnapshot?.boardHash !== positionKey(this.getGame().board, this.getGame().side)) return false;
    this.autoPaused = false;
    this.scheduleNextAiMove();
    return true;
  }

  scheduleNextAiMove() {
    const game = this.getGame();
    if (this.ready && !this.autoPaused && !this.pendingMove && !game.gameOver
      && game.side === this.mapping?.chessAISide) this.scheduleAiMove();
  }

  fault(error) {
    this.ready = false;
    this.pendingMove = null;
    this.onFault(error instanceof Error ? error : new Error(String(error)));
  }

  validateGameContext(mapping) {
    if (this.getMode() !== 'ai') throw new Error('JJ 联动只用于用户 vs AI 对弈');
    if (this.getUserSide() !== mapping.chessUserSide) throw new Error('Chess 用户执方与 JJ 映射不一致');
    const game = this.getGame();
    if (game.gameOver) throw new Error('Chess 对局已经结束');
    return game;
  }

  async onReady({ snapshot, mapping, previousSnapshot = null }) {
    try {
      if (snapshot?.phase !== 'playing') throw new Error('JJ 棋盘数据源尚未确认正在进行的有效对局');
      const game = this.validateGameContext(mapping);
      this.reset();
      this.mapping = { ...mapping };
      this.lastSnapshot = snapshot;
      const currentHash = positionKey(game.board, game.side);
      if (currentHash === snapshot.boardHash) {
        this.ready = true;
        this.scheduleNextAiMove();
        return { matched: true, sentMove: false };
      }

      const last = game.history.at(-1);
      if (!this.autoPaused && last
        && positionKey(last.previousBoard, last.previousSide) === snapshot.boardHash
        && last.previousSide === mapping.chessAISide
        && currentHash === positionKey(applyMove(last.previousBoard, last.move), otherSide(last.previousSide))) {
        this.ready = true;
        this.sendAiMove({
          move: last.move,
          mover: last.previousSide,
          beforeHash: snapshot.boardHash,
          afterHash: currentHash,
        });
        return { matched: true, sentMove: true };
      }

      // A short WebSocket interruption can occur immediately after the AI
      // move while the JJ user is already moving. On reconnect the server
      // correctly sends a fresh full snapshot. Recover exactly one missed
      // legal user move only when the retained last-good snapshot matches
      // the current Chess board; never guess across multiple missed plies.
      if (previousSnapshot
        && previousSnapshot.gameID === snapshot.gameID
        && currentHash === previousSnapshot.boardHash) {
        let inferred = null;
        try {
          inferred = inferBridgeMove(previousSnapshot, snapshot);
        } catch {
          // A stale reconnect snapshot may be several plies behind JJ. The
          // current complete JJ position below is authoritative in that case.
        }
        if (inferred && (this.autoPaused || inferred.mover === mapping.chessUserSide)) {
          await this.applyExternalMove(inferred.move, {
            snapshot,
            mapping: this.mapping,
            inferred,
            recoveredAfterReconnect: true,
          });
          const recoveredHash = positionKey(this.getGame().board, this.getGame().side);
          if (recoveredHash !== snapshot.boardHash) {
            throw new Error('重连补发的 JJ 用户着法应用后，Chess 局面与 JJ 不一致');
          }
          this.lastSnapshot = snapshot;
          this.ready = true;
          this.scheduleNextAiMove();
          return { matched: true, sentMove: false, recoveredUserMove: true };
        }
      }

      // JJ is the source of truth for the live position. Whether this is the
      // first connection or a reconnect after a stale snapshot, adopt the
      // complete position currently visible there instead of replaying from
      // the standard opening.
      if (typeof this.adoptPosition === 'function') {
        await this.adoptPosition({ snapshot });
        const adoptedGame = this.validateGameContext(mapping);
        if (positionKey(adoptedGame.board, adoptedGame.side) !== snapshot.boardHash) {
          throw new Error('采用 JJ 当前局面后 Chess 摘要不一致');
        }
        this.lastSnapshot = snapshot;
        this.ready = true;
        this.scheduleNextAiMove();
        return { matched: true, sentMove: false, adoptedPosition: true };
      }
      throw new Error('Chess 当前局面与 JJ 快照不一致；请重开对局后再连接');
    } catch (error) {
      this.fault(error);
      return { matched: false, sentMove: false };
    }
  }

  async onSnapshot({ snapshot, mapping }) {
    if (!this.ready || !this.mapping) return;
    if (this.applyingExternal) return;
    try {
      if (mapping?.jjUserSide !== this.mapping.jjUserSide || snapshot.gameID !== this.lastSnapshot.gameID) {
        throw new Error('联动执方或对局身份变化');
      }
      if (snapshot.phase !== 'playing') throw new Error('JJ 棋盘数据源已暂停或不再处于有效对局');
      if (snapshot.boardHash === this.lastSnapshot.boardHash) return;
      const currentHash = positionKey(this.getGame().board, this.getGame().side);
      if (this.pendingMove) {
        if (snapshot.boardHash === this.pendingMove.beforeHash) return;
        if (snapshot.boardHash !== this.pendingMove.expectedAfterHash) throw new Error('JJ 棋盘未达到 Chess AI 着法预期');
        if (currentHash !== snapshot.boardHash) throw new Error('Chess 棋盘与 JJ AI 着法确认结果不一致');
        this.pendingMove = null;
        this.lastSnapshot = snapshot;
        return;
      }
      if (currentHash !== this.lastSnapshot.boardHash) throw new Error('Chess 本地局面已偏离上一次联动快照');
      const inferred = inferBridgeMove(this.lastSnapshot, snapshot);
      if (!this.autoPaused && inferred.mover !== this.mapping.chessUserSide) throw new Error('JJ 对手着法执方与映射不一致');
      this.applyingExternal = true;
      this.lastSnapshot = snapshot;
      await this.applyExternalMove(inferred.move, { snapshot, mapping: this.mapping, inferred });
      const appliedHash = positionKey(this.getGame().board, this.getGame().side);
      if (appliedHash !== snapshot.boardHash) throw new Error('外部着法应用后的 Chess 局面与 JJ 不一致');
      this.scheduleNextAiMove();
    } catch (error) {
      this.fault(error);
    } finally {
      this.applyingExternal = false;
    }
  }

  onLocalMove({ move, mover, beforeHash, afterHash, origin }) {
    if (!this.ready || this.autoPaused || !this.mapping || origin !== 'ai') return;
    if (mover !== this.mapping.chessAISide) {
      this.fault(new Error('只有 Chess AI 实际着法可以发送到 JJ'));
      return;
    }
    this.sendAiMove({ move, mover, beforeHash, afterHash });
  }

  sendAiMove({ move, mover, beforeHash, afterHash }) {
    if (this.autoPaused) return;
    if (this.pendingMove) {
      this.fault(new Error('上一着尚未完成 JJ 同步确认'));
      return;
    }
    const request = {
      requestId: this.makeRequestID(),
      gameID: this.lastSnapshot.gameID,
      mover,
      from: toICCS(move.from),
      to: toICCS(move.to),
      beforeHash,
      expectedAfterHash: afterHash,
    };
    try {
      this.sendChessMove(request);
      this.pendingMove = request;
    } catch (error) {
      this.fault(error);
    }
  }
}
