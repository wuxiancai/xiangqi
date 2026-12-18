#!/usr/bin/env node
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { clickComputerUse } from './jj-computer-use-click.mjs';

function prepareSocketPath(socketPath) {
  const absolute = path.resolve(socketPath);
  fs.mkdirSync(path.dirname(absolute), { recursive: true, mode: 0o700 });
  try {
    const stat = fs.lstatSync(absolute);
    if (!stat.isSocket() || (typeof process.getuid === 'function' && stat.uid !== process.getuid())) {
      throw new Error(`拒绝覆盖非本进程拥有的 Unix socket：${absolute}`);
    }
    fs.unlinkSync(absolute);
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
  }
  return absolute;
}

export function createComputerUseDaemon({
  socketPath,
  app = 'com.tencent.xinWeChat',
  click = clickComputerUse,
  diagnostic = (message) => process.stderr.write(`${message}\n`),
} = {}) {
  if (!socketPath) throw new Error('socketPath 不能为空');
  const absoluteSocketPath = prepareSocketPath(socketPath);
  let queue = Promise.resolve();
  const server = net.createServer((connection) => {
    let pending = Buffer.alloc(0);
    connection.on('data', (chunk) => {
      pending = Buffer.concat([pending, chunk]);
      if (pending.length > 64 * 1024) {
        connection.destroy();
        return;
      }
      let newline;
      while ((newline = pending.indexOf(0x0a)) >= 0) {
        const line = pending.subarray(0, newline).toString('utf8').trim();
        pending = pending.subarray(newline + 1);
        if (!line) continue;
        queue = queue.then(async () => {
          let response;
          try {
            const request = JSON.parse(line);
            if (!Number.isSafeInteger(request.x) || request.x < 0
              || !Number.isSafeInteger(request.y) || request.y < 0) {
              throw new Error('点击坐标必须是非负整数');
            }
            const requestApp = typeof request.app === 'string' && request.app.trim()
              ? request.app.trim()
              : app;
            if (requestApp !== app) throw new Error(`拒绝操作未授权应用：${requestApp}`);
            await click({ app, x: request.x, y: request.y });
            response = { ok: true };
            diagnostic(`JJ_CUA_CLICK_OK app=${app} x=${request.x} y=${request.y}`);
          } catch (error) {
            response = { ok: false, error: error.message };
            diagnostic(`JJ_CUA_CLICK_REJECT reason=${error.message}`);
          }
          if (!connection.destroyed) connection.write(`${JSON.stringify(response)}\n`);
        });
      }
    });
    connection.on('error', (error) => diagnostic(`JJ_CUA_CLIENT_ERROR ${error.message}`));
  });
  const ready = new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(absoluteSocketPath, () => {
      try { fs.chmodSync(absoluteSocketPath, 0o600); } catch {}
      diagnostic(`JJ_CUA_DAEMON_READY socket=${absoluteSocketPath}`);
      resolve();
    });
  });
  const close = () => {
    server.close();
    try { fs.unlinkSync(absoluteSocketPath); } catch {}
  };
  return { server, ready, close };
}

function parseArgs(argv) {
  const options = {
    socketPath: '.runtime/jj-computer-use.sock',
    app: 'com.tencent.xinWeChat',
  };
  for (let index = 0; index < argv.length; index += 1) {
    if (argv[index] === '--socket') options.socketPath = argv[++index];
    else if (argv[index] === '--app') options.app = argv[++index];
    else if (argv[index] === '--help' || argv[index] === '-h') options.help = true;
    else throw new Error(`未知参数：${argv[index]}`);
  }
  return options;
}

async function main(argv) {
  const options = parseArgs(argv);
  if (options.help) {
    process.stdout.write('Usage: node scripts/jj-computer-use-daemon.mjs [--socket PATH] [--app BUNDLE_ID]\n');
    return;
  }
  const daemon = createComputerUseDaemon(options);
  await daemon.ready;
  const shutdown = () => {
    daemon.close();
    process.exit(0);
  };
  process.once('SIGINT', shutdown);
  process.once('SIGTERM', shutdown);
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  main(process.argv.slice(2)).catch((error) => {
    process.stderr.write(`JJ computer-use daemon failed: ${error.message}\n`);
    process.exitCode = 1;
  });
}
