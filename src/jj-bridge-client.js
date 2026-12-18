export const JJ_BRIDGE_PROTOCOL_VERSION = 1;
export const JJ_BRIDGE_MAX_MESSAGE_BYTES = 64 * 1024;

const pieceCodes = new Set([...'rheakcpRHEAKCP']);
const phases = new Set(['waiting', 'playing', 'finished', 'unknown']);
const encoder = new TextEncoder();

export function bridgeBoardHash(board, sideToMove) {
  return board.map((piece) => piece ?? '.').join('') + ':' + sideToMove;
}

export function normalizeBridgeSnapshot(payload) {
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) throw new Error('棋盘快照必须是对象');
  if (typeof payload.gameID !== 'string' || !payload.gameID.trim()) throw new Error('棋盘快照缺少 gameID');
  if (!Array.isArray(payload.board) || payload.board.length !== 90) throw new Error('棋盘快照必须包含 90 格');
  if (payload.board.some((piece) => piece !== null && !pieceCodes.has(piece))) throw new Error('棋盘快照包含无效棋子编码');
  if (payload.sideToMove !== 'red' && payload.sideToMove !== 'black') throw new Error('棋盘快照行棋方无效');
  if (!phases.has(payload.phase)) throw new Error('棋盘快照阶段无效');
  if (!Number.isSafeInteger(payload.observedAt) || payload.observedAt < 0) throw new Error('棋盘快照 observedAt 无效');
  const expectedHash = bridgeBoardHash(payload.board, payload.sideToMove);
  if (payload.boardHash !== expectedHash) throw new Error('棋盘快照摘要与内容不一致');
  return {
    gameID: payload.gameID,
    board: [...payload.board],
    sideToMove: payload.sideToMove,
    phase: payload.phase,
    observedAt: payload.observedAt,
    boardHash: expectedHash,
  };
}

function normalizeMapping(payload) {
  if (payload?.jjUserSide !== 'red' && payload?.jjUserSide !== 'black') throw new Error('JJ 执方映射无效');
  const expected = payload.jjUserSide === 'red'
    ? { jjUserSide: 'red', chessUserSide: 'black', chessAISide: 'red' }
    : { jjUserSide: 'black', chessUserSide: 'red', chessAISide: 'black' };
  if (payload.chessUserSide !== expected.chessUserSide || payload.chessAISide !== expected.chessAISide) {
    throw new Error('Chess 执方映射与 JJ 执方不一致');
  }
  return expected;
}

function loopbackWebSocketUrl(value) {
  let url;
  try { url = new URL(value); } catch { throw new Error('联动地址无效'); }
  if (url.protocol !== 'ws:' || !['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname)) {
    throw new Error('联动只允许连接本机回环 WebSocket');
  }
  if (!url.port || Number(url.port) < 1024 || Number(url.port) > 65535) throw new Error('联动端口必须在 1024–65535 之间');
  return url.toString();
}

function makeClientID() {
  return globalThis.crypto?.randomUUID?.() ?? `chess-web-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

function normalizeResumeState(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return null;
  if (typeof value.clientID !== 'string' || !value.clientID.trim()) return null;
  if (typeof value.sessionID !== 'string' || !value.sessionID) return null;
  if (!/^[0-9a-f]{64}$/.test(value.reconnectToken ?? '')) return null;
  if (!Number.isSafeInteger(value.nextClientSequence) || value.nextClientSequence < 1) return null;
  if (!Number.isSafeInteger(value.lastServerSequence) || value.lastServerSequence < 1) return null;
  if (typeof value.url !== 'string' || !value.url) return null;
  return {
    version: 1,
    clientID: value.clientID,
    sessionID: value.sessionID,
    reconnectToken: value.reconnectToken,
    nextClientSequence: value.nextClientSequence,
    lastServerSequence: value.lastServerSequence,
    url: value.url,
  };
}

export class JJBridgeClient {
  constructor({
    WebSocketImpl = globalThis.WebSocket,
    clientID = '',
    resumeState = null,
    onResumeState = () => {},
    handshakeTimeoutMs = 5000,
    syncTimeoutMs = 30000,
  } = {}) {
    if (typeof WebSocketImpl !== 'function') throw new Error('当前浏览器不支持 WebSocket');
    const restored = normalizeResumeState(resumeState);
    const canRestore = restored && (!clientID || clientID === restored.clientID);
    this.WebSocketImpl = WebSocketImpl;
    this.clientID = clientID || (canRestore ? restored.clientID : makeClientID());
    this.onResumeState = typeof onResumeState === 'function' ? onResumeState : () => {};
    this.handshakeTimeoutMs = handshakeTimeoutMs;
    this.syncTimeoutMs = syncTimeoutMs;
    this.listeners = new Map();
    this.socket = null;
    this.state = 'idle';
    this.url = canRestore ? restored.url : '';
    this.sessionID = canRestore ? restored.sessionID : null;
    this.reconnectToken = canRestore ? restored.reconnectToken : null;
    this.nextClientSequence = canRestore ? restored.nextClientSequence : 1;
    this.lastServerSequence = canRestore ? restored.lastServerSequence : 0;
    this.latestSnapshot = null;
    this.mapping = null;
    this.pendingFullSnapshot = null;
    this.pendingMapping = null;
    this.pendingMove = null;
    this.timeout = null;
    this.lastError = null;
  }

  resumeState() {
    return {
      version: 1,
      clientID: this.clientID,
      sessionID: this.sessionID,
      reconnectToken: this.reconnectToken,
      nextClientSequence: this.nextClientSequence,
      lastServerSequence: this.lastServerSequence,
      url: this.url,
    };
  }

  notifyResumeState() {
    try {
      this.onResumeState(this.resumeState());
    } catch { /* Persistence failures must not corrupt the protocol state. */ }
  }

  on(type, listener) {
    const listeners = this.listeners.get(type) ?? new Set();
    listeners.add(listener);
    this.listeners.set(type, listeners);
    return () => listeners.delete(listener);
  }

  emit(type, detail) {
    for (const listener of this.listeners.get(type) ?? []) {
      try { listener(detail); } catch { /* Listener failures must not corrupt protocol state. */ }
    }
  }

  setState(state, text, extra = {}) {
    this.state = state;
    this.emit('status', { state, text, ...extra });
  }

  connect({ url, pairingToken = '', reconnectToken = '' } = {}) {
    if (this.socket) throw new Error('联动连接已经打开');
    const normalizedUrl = loopbackWebSocketUrl(url);
    if (pairingToken) {
      this.sessionID = null;
      this.reconnectToken = null;
      this.nextClientSequence = 1;
      this.lastServerSequence = 0;
      this.latestSnapshot = null;
      this.mapping = null;
      this.pendingMove = null;
      this.notifyResumeState();
    }
    const token = reconnectToken || this.reconnectToken;
    if (!pairingToken && !token) throw new Error('请输入一次性配对令牌');
    this.url = normalizedUrl;
    this.lastError = null;
    this.notifyResumeState();
    this.pendingFullSnapshot = null;
    this.pendingMapping = null;
    this.setState('connecting', '正在连接本机联动服务…');

    let socket;
    try { socket = new this.WebSocketImpl(normalizedUrl); }
    catch (error) { this.fail(new Error(`无法打开联动连接：${error.message}`)); return; }
    this.socket = socket;
    this.armTimeout('handshake', this.handshakeTimeoutMs);
    socket.onopen = () => {
      if (this.socket !== socket) return;
      try {
        this.sendRaw({
          protocolVersion: JJ_BRIDGE_PROTOCOL_VERSION,
          type: 'hello',
          sequence: 0,
          payload: {
            role: 'chess',
            clientID: this.clientID,
            supportedVersions: [JJ_BRIDGE_PROTOCOL_VERSION],
            ...(pairingToken ? { pairingToken } : { reconnectToken: token }),
          },
        });
        this.setState('pairing', '已连接，正在验证联动身份…');
      } catch (error) { this.fail(error); }
    };
    socket.onmessage = (event) => {
      if (this.socket !== socket) return;
      try { this.receive(event.data); } catch (error) { this.fail(error); }
    };
    socket.onerror = () => {
      if (this.socket !== socket) return;
      this.lastError = new Error('本机联动 WebSocket 发生错误');
      this.emit('socket-error', this.lastError);
    };
    socket.onclose = (event) => {
      if (this.socket && this.socket !== socket) return;
      this.clearTimeout();
      this.socket = null;
      this.pendingFullSnapshot = null;
      this.pendingMapping = null;
      this.cancelPendingMove('connection-closed');
      if (this.state === 'error' || this.state === 'stopped') return;
      const code = Number.isInteger(event?.code) ? event.code : 0;
      const clean = event?.wasClean === true;
      const reason = event?.reason ? `，原因=${event.reason}` : '';
      const detail = `WebSocket close code=${code} wasClean=${clean}${reason}`;
      this.lastError = new Error(detail);
      this.setState('disconnected', `联动已断开（${detail}）；重连后必须重新同步`);
      this.emit('socket-closed', { code, wasClean: clean, reason: event?.reason ?? '' });
    };
  }

  disconnect(reason = 'user-disconnect') {
    this.clearTimeout();
    const socket = this.socket;
    this.socket = null;
    const closeReason = typeof reason === 'string' && /^[a-z0-9-]{1,40}$/i.test(reason)
      ? reason : 'user-disconnect';
    if (socket && socket.readyState < 2) socket.close(1000, closeReason);
    this.pendingFullSnapshot = null;
    this.pendingMapping = null;
    this.cancelPendingMove(closeReason);
    this.setState('disconnected', '联动已断开；重连后必须重新同步');
    this.notifyResumeState();
  }

  pause(reason = 'adapter-fault') {
    if (this.state !== 'ready') throw new Error('只有完成全量同步的联动会话才能暂停');
    const normalized = typeof reason === 'string' ? reason.trim() : '';
    const safeReason = normalized.length > 0
      && normalized.length <= 200
      && !/[\u0000-\u001f\u007f]/u.test(normalized)
      ? normalized : 'adapter-fault';
    this.sendBusiness('session.pause', { reason: safeReason });
    this.setState('pausing', '联动校验未通过，正在暂停会话；WebSocket 保持连接');
  }

  sendBusiness(type, payload) {
    if (!this.socket || this.socket.readyState !== 1) throw new Error('联动连接尚未打开');
    if (!this.sessionID) throw new Error('联动会话尚未建立');
    if (!Number.isSafeInteger(this.nextClientSequence) || this.nextClientSequence > Number.MAX_SAFE_INTEGER) {
      throw new Error('联动客户端序号已耗尽');
    }
    const sequence = this.nextClientSequence;
    this.sendRaw({
      protocolVersion: JJ_BRIDGE_PROTOCOL_VERSION,
      type,
      sessionID: this.sessionID,
      sequence,
      ...(payload ? { payload } : {}),
    });
    this.nextClientSequence += 1;
    this.notifyResumeState();
  }

  sendChessMove({ requestId, gameID, mover, from, to, beforeHash, expectedAfterHash }) {
    if (this.state !== 'ready') throw new Error('联动尚未完成全量同步');
    if (this.pendingMove) throw new Error('上一着尚未完成 JJ 同步确认');
    for (const value of [requestId, gameID, mover, from, to, beforeHash, expectedAfterHash]) {
      if (typeof value !== 'string' || !value.trim()) throw new Error('联动着法字段不完整');
    }
    const payload = { requestId, gameID, mover, from, to, beforeHash, expectedAfterHash };
    this.sendBusiness('chess.move', payload);
    this.pendingMove = payload;
  }

  sendRaw(message) {
    const text = JSON.stringify(message);
    if (encoder.encode(text).byteLength > JJ_BRIDGE_MAX_MESSAGE_BYTES) throw new Error('联动消息超过 64 KiB');
    this.socket.send(text);
  }

  receive(raw) {
    if (typeof raw !== 'string') throw new Error('联动消息必须是文本 JSON');
    if (encoder.encode(raw).byteLength > JJ_BRIDGE_MAX_MESSAGE_BYTES) throw new Error('联动消息超过 64 KiB');
    let message;
    try { message = JSON.parse(raw); } catch { throw new Error('联动消息不是有效 JSON'); }
    if (message?.protocolVersion !== JJ_BRIDGE_PROTOCOL_VERSION) throw new Error('联动协议版本不受支持');
    if (message.type !== 'hello' && message.sessionID !== this.sessionID) throw new Error('联动消息不属于当前会话');
    if (!Number.isSafeInteger(message.sequence) || message.sequence <= 0) throw new Error('联动服务端序号无效');
    if (message.sequence !== this.lastServerSequence + 1) throw new Error('联动服务端序号重复或跳跃');
    this.lastServerSequence = message.sequence;

    let response;
    switch (message.type) {
      case 'hello': response = this.receiveHello(message); break;
      case 'session.start': response = this.receiveSessionStart(message); break;
      case 'jj.snapshot': response = this.receiveSnapshot(message); break;
      case 'jj.recheck.status': this.emit('recheck-status', message.payload); break;
      case 'session.ready': response = this.receiveReady(message); break;
      case 'chess.move.accepted': response = this.receiveMoveAccepted(message); break;
      case 'session.paused': response = this.receivePaused(message); break;
      case 'session.stopped': response = this.receiveStopped(message); break;
      case 'error': throw new Error(message.payload?.reason || '联动服务报告错误');
      default: throw new Error(`不支持的联动消息：${message.type}`);
    }
    this.notifyResumeState();
    return response;
  }

  receiveHello(message) {
    if (this.state !== 'pairing') throw new Error('联动握手状态无效');
    if (message.payload?.selectedVersion !== JJ_BRIDGE_PROTOCOL_VERSION) throw new Error('联动协议版本协商失败');
    if (message.payload?.clientID !== this.clientID) throw new Error('联动客户端身份不一致');
    if (typeof message.sessionID !== 'string' || !message.sessionID) throw new Error('联动会话标识缺失');
    if (this.sessionID && message.sessionID !== this.sessionID) throw new Error('联动重连会话标识变化');
    if (!/^[0-9a-f]{64}$/.test(message.payload?.reconnectToken ?? '')) throw new Error('联动重连令牌无效');
    if (message.payload?.nextClientSequence !== this.nextClientSequence) throw new Error('联动客户端起始序号不一致');
    this.sessionID = message.sessionID;
    this.reconnectToken = message.payload.reconnectToken;
    this.clearTimeout();
    this.armTimeout('sync', this.syncTimeoutMs);
    this.setState('awaiting-sync', '已配对，等待完整棋盘同步');
    this.emit('paired', { sessionID: this.sessionID, nextClientSequence: this.nextClientSequence });
  }

  receiveSessionStart(message) {
    if (this.state !== 'awaiting-sync' || this.pendingMapping) throw new Error('联动会话开始消息顺序无效');
    this.pendingMapping = normalizeMapping(message.payload);
    this.setState('awaiting-sync', `已确认 JJ ${this.pendingMapping.jjUserSide === 'red' ? '红方' : '黑方'}执方，等待棋盘`);
  }

  receiveSnapshot(message) {
    const snapshot = normalizeBridgeSnapshot(message.payload);
    if (message.payload.full === true) {
      if (this.state !== 'awaiting-sync' || !this.pendingMapping || this.pendingFullSnapshot) {
        throw new Error('联动全量棋盘消息顺序无效');
      }
      this.pendingFullSnapshot = snapshot;
      this.pendingFullSnapshot.mapping = this.pendingMapping;
      this.sendBusiness('sync.ack', { boardHash: snapshot.boardHash });
      this.setState('awaiting-ready', '完整棋盘已校验，等待会话就绪');
      return;
    }
    if (message.payload.full !== false) throw new Error('联动棋盘消息缺少 full 标记');
    if (this.state !== 'ready' || !this.latestSnapshot) throw new Error('联动增量棋盘到达时尚未完成全量同步');
    if (snapshot.gameID !== this.latestSnapshot.gameID) throw new Error('对局身份变化时必须重新全量同步');
    if (snapshot.observedAt < this.latestSnapshot.observedAt) throw new Error('联动增量棋盘时间戳倒退');
    if (this.pendingMove) {
      if (snapshot.boardHash === this.pendingMove.beforeHash) return;
      if (snapshot.boardHash !== this.pendingMove.expectedAfterHash) {
        throw new Error('JJ 棋盘摘要与 Chess AI 着法预期不一致');
      }
      const confirmed = this.pendingMove;
      this.pendingMove = null;
      this.emit('move-confirmed', {
        requestId: confirmed.requestId,
        beforeHash: confirmed.beforeHash,
        afterHash: snapshot.boardHash,
      });
    }
    this.latestSnapshot = snapshot;
    this.emit('snapshot', { snapshot, mapping: this.mapping, full: false });
  }

  receiveReady(message) {
    if (this.state !== 'awaiting-ready' || !this.pendingFullSnapshot) throw new Error('联动会话就绪消息顺序无效');
    if (message.payload?.boardHash !== this.pendingFullSnapshot.boardHash) throw new Error('联动会话就绪摘要不一致');
    this.latestSnapshot = {
      gameID: this.pendingFullSnapshot.gameID,
      board: [...this.pendingFullSnapshot.board],
      sideToMove: this.pendingFullSnapshot.sideToMove,
      phase: this.pendingFullSnapshot.phase,
      observedAt: this.pendingFullSnapshot.observedAt,
      boardHash: this.pendingFullSnapshot.boardHash,
    };
    this.mapping = this.pendingFullSnapshot.mapping;
    this.pendingFullSnapshot = null;
    this.pendingMapping = null;
    this.pendingMove = null;
    this.clearTimeout();
    this.setState('ready', `已同步 · JJ ${this.mapping.jjUserSide === 'red' ? '红方' : '黑方'} / Chess ${this.mapping.chessUserSide === 'red' ? '红方' : '黑方'}`);
    this.emit('ready', { snapshot: this.latestSnapshot, mapping: this.mapping });
  }

  receivePaused(message) {
    this.clearTimeout();
    this.cancelPendingMove('session-paused');
    const reason = message.payload?.reason || 'session-paused';
    this.setState('paused', `联动会话已暂停（${reason}）；WebSocket 保持连接，重新同步前请先核对棋盘`);
    this.emit('paused', { reason });
  }

  receiveStopped() {
    this.clearTimeout();
    this.pendingFullSnapshot = null;
    this.pendingMapping = null;
    this.cancelPendingMove('session-stopped');
    this.sessionID = null;
    this.reconnectToken = null;
    this.nextClientSequence = 1;
    this.lastServerSequence = 0;
    this.setState('stopped', '联动已停止');
  }

  receiveMoveAccepted(message) {
    if (this.state !== 'ready' || !this.pendingMove) throw new Error('联动着法确认消息顺序无效');
    const payload = message.payload;
    if (payload?.requestId !== this.pendingMove.requestId
      || payload?.gameID !== this.pendingMove.gameID
      || payload?.mover !== this.pendingMove.mover
      || payload?.from !== this.pendingMove.from
      || payload?.to !== this.pendingMove.to
      || payload?.beforeHash !== this.pendingMove.beforeHash
      || payload?.expectedAfterHash !== this.pendingMove.expectedAfterHash) {
      throw new Error('联动着法确认内容不一致');
    }
    this.emit('move-accepted', { ...this.pendingMove });
  }

  armTimeout(kind, delay) {
    this.clearTimeout();
    this.timeout = setTimeout(() => {
      this.fail(new Error(kind === 'handshake' ? '联动握手超时' : '联动全量同步超时'));
    }, delay);
  }

  clearTimeout() {
    if (this.timeout) clearTimeout(this.timeout);
    this.timeout = null;
  }

  cancelPendingMove(reason) {
    const pending = this.pendingMove;
    this.pendingMove = null;
    if (pending) this.emit('move-interrupted', { ...pending, reason });
  }

  fail(error) {
    const normalized = error instanceof Error ? error : new Error(String(error));
    this.lastError = normalized;
    this.clearTimeout();
    this.cancelPendingMove('protocol-error');
    this.setState('error', normalized.message);
    this.notifyResumeState();
    this.emit('error', normalized);
    const socket = this.socket;
    this.socket = null;
    if (socket && socket.readyState < 2) {
      try { socket.close(1002, 'protocol-error'); } catch { /* The state is already failed. */ }
    }
  }
}
