/* Pikafish browser UCI worker. The generated Emscripten module reuses this
 * script URL for its pthread workers through mainScriptUrlOrBlob.
 *
 * init: { type: 'init', jsUrl, wasmUrl, netUrl }
 *   Fetches the NNUE net first (progress messages carry loaded/total bytes),
 *   writes it into the module's in-memory filesystem as /pikafish.nnue, then
 *   builds the engine, whose default EvalFile resolves to that path.
 * command: { type: 'command', command } — one UCI line. */

let command = null;

async function verifySha256(bytes, expected, label) {
  if (!expected) return;
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  const actual = [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, '0')).join('');
  if (actual !== expected) throw new Error(`${label} SHA-256 校验失败`);
}

async function verifiedCache(enabled) {
  try { return enabled ? await self.caches?.open('chuhe-pikafish-verified-v1') : null; }
  catch { return null; }
}

async function checkedResource(url, digest, kind, remember) {
  const cache = await verifiedCache(remember);
  const cached = await cache?.match(url);
  const response = cached ?? await fetch(url, { cache: 'force-cache', redirect: 'error' });
  if (!response.ok) throw new Error(`${kind} 下载失败：HTTP ${response.status}`);
  const asset = kind === 'NNUE' ? 'nnue' : 'wasm';
  const total = Number(response.headers.get('content-length')) || 0;
  let bytes;
  if (!response.body) {
    bytes = new Uint8Array(await response.arrayBuffer());
    self.postMessage({ type: 'asset-progress', asset, loaded: bytes.byteLength, total });
  } else {
    const reader = response.body.getReader();
    const chunks = [];
    let loaded = 0;
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      chunks.push(value);
      loaded += value.byteLength;
      self.postMessage({ type: 'asset-progress', asset, loaded, total });
    }
    bytes = new Uint8Array(loaded);
    let offset = 0;
    for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
  }
  self.postMessage({ type: 'status', text: asset === 'nnue' ? '正在校验棋力网络…' : '正在校验 WebAssembly 文件…' });
  try {
    await verifySha256(bytes, digest, kind);
    if (asset === 'wasm' && !(bytes[0] === 0 && bytes[1] === 97 && bytes[2] === 115 && bytes[3] === 109)) throw new Error('WebAssembly 文件头无效');
  } catch (error) {
    await cache?.delete(url).catch(() => {});
    throw error;
  }
  if (cache && !cached) await cache.put(url, new Response(bytes, {headers: {'content-type': 'application/octet-stream'}})).catch(() => {});
  return asset === 'nnue' ? bytes : bytes.buffer;
}

self.addEventListener('message', async (event) => {
  const message = event.data;
  if (message?.type === 'init') {
    try {
      self.postMessage({ type: 'status', text: '正在下载 Pikafish 棋力网络和 WebAssembly 文件…' });
      const [net, wasmBinary] = await Promise.all([
        checkedResource(message.netUrl, message.netSha256, 'NNUE', message.useVerifiedCache),
        checkedResource(message.wasmUrl, message.wasmSha256, 'WASM', message.useVerifiedCache),
      ]);
      importScripts(message.jsUrl);
      const factory = self.Pikafish;
      if (typeof factory !== 'function') {
        throw new Error('Pikafish factory missing after script load');
      }
      self.postMessage({ type: 'status', text: '下载完成，正在初始化 Pikafish…' });
      const module = await factory({
        wasmBinary,
        locateFile: (file) => (file.endsWith('.wasm') ? message.wasmUrl : file),
        mainScriptUrlOrBlob: message.jsUrl,
        print: (line) => self.postMessage({ type: 'line', line: String(line) }),
        printErr: (line) => self.postMessage({ type: 'stderr', line: String(line) }),
      });
      module.FS.writeFile('/pikafish.nnue', net);
      self.postMessage({ type: 'net-written', bytes: net.byteLength });
      const initialize = module.cwrap('pikafish_initialize', null, []);
      command = module.cwrap('pikafish_command', null, ['string']);
      initialize();
      self.postMessage({ type: 'ready' });
    } catch (error) {
      self.postMessage({
        type: 'error',
        message: error instanceof Error ? error.message : String(error),
      });
    }
    return;
  }

  if (message?.type === 'command' && typeof message.command === 'string') {
    if (!command) {
      self.postMessage({ type: 'error', message: 'Pikafish worker is not ready' });
      return;
    }
    try {
      const result = command(message.command);
      if (result && typeof result.then === 'function') {
        result.catch((error) => {
          const details = error?.status == null ? '' : `（退出码 ${error.status}）`;
          self.postMessage({ type: 'error', message: `执行 UCI 命令“${message.command}”失败${details}：${error?.message || String(error)}` });
        });
      }
    } catch (error) {
      const details = error?.status == null ? '' : `（退出码 ${error.status}）`;
      self.postMessage({ type: 'error', message: `执行 UCI 命令“${message.command}”失败${details}：${error?.message || String(error)}` });
    }
  }
});
