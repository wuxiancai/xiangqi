#!/usr/bin/env node
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const API_VERSION = 'CodexComputerUseIPC-5';
const MAX_FRAME_BYTES = 8 * 1024 * 1024;

export function encodeFrame(value) {
  const payload = Buffer.from(JSON.stringify(value), 'utf8');
  if (payload.length > MAX_FRAME_BYTES) throw new Error('computer-use frame is too large');
  const header = Buffer.alloc(4);
  header.writeUInt32LE(payload.length, 0);
  return Buffer.concat([header, payload]);
}

export function decodeFrames(buffer) {
  const messages = [];
  let remaining = buffer;
  while (remaining.length >= 4) {
    const length = remaining.readUInt32LE(0);
    if (length > MAX_FRAME_BYTES) throw new Error('computer-use frame is too large');
    if (remaining.length < length + 4) break;
    messages.push(remaining.subarray(4, length + 4).toString('utf8'));
    remaining = remaining.subarray(length + 4);
  }
  return { messages, remaining };
}

export function defaultComputerUseSocketPath() {
  return path.join(
    os.homedir(),
    'Library',
    'Group Containers',
    '2DC432GLL2.com.openai.sky.CUAService',
    'IPC',
    'computeruse.sock',
  );
}

function parsePositiveInteger(value, name) {
  const number = Number(value);
  if (!Number.isSafeInteger(number) || number < 0) throw new Error(`${name} 必须是非负整数`);
  return number;
}

function createClient(socket) {
  let pending = Buffer.alloc(0);
  let nextID = 1;
  const requests = new Map();

  const call = (method, params, timeoutMs) => new Promise((resolve, reject) => {
    const id = nextID++;
    const timer = setTimeout(() => {
      requests.delete(id);
      reject(new Error(`computer-use ${method} 超时`));
      socket.destroy();
    }, timeoutMs);
    requests.set(id, { resolve, reject, timer });
    socket.write(encodeFrame({ id, jsonrpc: '2.0', method, params }));
  });

  socket.on('data', (chunk) => {
    pending = Buffer.concat([pending, chunk]);
    let decoded;
    try {
      decoded = decodeFrames(pending);
    } catch (error) {
      for (const request of requests.values()) {
        clearTimeout(request.timer);
        request.reject(error);
      }
      requests.clear();
      socket.destroy();
      return;
    }
    pending = decoded.remaining;
    for (const raw of decoded.messages) {
      const message = JSON.parse(raw);
      const request = requests.get(message.id);
      if (!request) continue;
      requests.delete(message.id);
      clearTimeout(request.timer);
      if (message.error) request.reject(new Error(message.error.message || 'computer-use request failed'));
      else request.resolve(message.result);
    }
  });
  socket.on('error', (error) => {
    for (const request of requests.values()) {
      clearTimeout(request.timer);
      request.reject(error);
    }
    requests.clear();
  });

  return { call };
}

export async function clickComputerUse({
  socketPath = defaultComputerUseSocketPath(),
  app = 'com.tencent.xinWeChat',
  x,
  y,
  timeoutMs = 15_000,
} = {}) {
  if (typeof app !== 'string' || !app.trim()) throw new Error('app 不能为空');
  const appID = app.trim();
  const localX = parsePositiveInteger(x, 'x');
  const localY = parsePositiveInteger(y, 'y');
  const socket = net.createConnection(socketPath);
  await new Promise((resolve, reject) => {
    socket.once('connect', resolve);
    socket.once('error', reject);
  });
  const { call } = createClient(socket);
  const request = (requestType, requestPayload) => call('request', {
    clientApiVersion: API_VERSION,
    deadlineUnixMilliseconds: Date.now() + timeoutMs,
    requestType,
    request: requestPayload,
  }, timeoutMs);

  try {
    const ping = await call('ping', { clientApiVersion: API_VERSION }, timeoutMs);
    if (ping?.serverApiVersion !== API_VERSION) {
      throw new Error(`computer-use API 版本不匹配：${ping?.serverApiVersion || 'unknown'}`);
    }
    await request('ComputerUseIPCAppStartRequest', { app: appID });
    const skyshot = await request('ComputerUseIPCAppGetSkyshotRequest', { app: appID });
    if (typeof skyshot?.skyshot?.text !== 'string' || !skyshot.skyshot.text.includes('JJ象棋')) {
      throw new Error('Computer Use 当前画面未确认 JJ 象棋窗口，拒绝点击');
    }
    return await request('ComputerUseIPCAppPerformActionRequest', {
      app: appID,
      action: {
        click: {
          at: { coordinate: { _0: [localX, localY] } },
          clickCount: 1,
          mouseButton: 0,
        },
      },
    });
  } finally {
    socket.end();
  }
}

function parseArgs(argv) {
  const options = {
    socketPath: defaultComputerUseSocketPath(),
    app: 'com.tencent.xinWeChat',
    timeoutMs: 15_000,
  };
  for (let index = 0; index < argv.length; index += 1) {
    const name = argv[index];
    const value = argv[index + 1];
    if (name === '--app') options.app = value;
    else if (name === '--x') options.x = value;
    else if (name === '--y') options.y = value;
    else if (name === '--socket') options.socketPath = value;
    else if (name === '--timeout-ms') options.timeoutMs = parsePositiveInteger(value, '--timeout-ms');
    else if (name === '--help' || name === '-h') options.help = true;
    else throw new Error(`未知参数：${name}`);
    index += 1;
  }
  return options;
}

async function main(argv) {
  const options = parseArgs(argv);
  if (options.help) {
    process.stdout.write('Usage: node scripts/jj-computer-use-click.mjs --x N --y N [--app BUNDLE_ID] [--socket PATH]\n');
    return;
  }
  await clickComputerUse(options);
  process.stdout.write(`${JSON.stringify({ ok: true, app: options.app, x: Number(options.x), y: Number(options.y) })}\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  main(process.argv.slice(2)).catch((error) => {
    process.stderr.write(`jj computer-use click failed: ${error.message}\n`);
    process.exitCode = 1;
  });
}
