import { createHash } from 'node:crypto';
import { execFile } from 'node:child_process';
import { mkdir, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { validateAndReplay } from '../src/rules.js';
import { convertTextToRecord } from '../src/importer.js';
import { parseXqf, xqfMovesAsText } from '../src/xqf.js';

const projectRoot = dirname(dirname(fileURLToPath(import.meta.url)));
const revision = 'c89b333dc9999742c772ff43bcb1c16d8a290853';
const repository = 'zfdang/chinese-chess-fish-android';
const rawRoot = `https://raw.githubusercontent.com/${repository}/${revision}`;
const treeUrl = `https://api.github.com/repos/${repository}/git/trees/${revision}?recursive=1`;
const outputPath = join(projectRoot, 'data/records/ancient-games.json');
const execFileAsync = promisify(execFile);
const assetPrefix = 'app/src/main/assets/XQF/2.中国象棋大辞典-6655局/4、古谱/';
const selections = [
  {
    manual: '橘中秘',
    prefix: `${assetPrefix}全局/01 橘中秘/`,
    category: '开局',
    limit: 10,
  },
  {
    manual: '梅花谱',
    prefix: `${assetPrefix}全局/02 梅花谱/`,
    category: '开局',
    limit: 10,
  },
  {
    manual: '适情雅趣',
    prefix: `${assetPrefix}残局/适情雅趣/`,
    category: '残局',
    limit: 10,
  },
];

async function download(url, maxBuffer = 16 * 1024 * 1024) {
  const { stdout } = await execFileAsync(
    'curl',
    ['-fsSL', '--retry', '3', '--retry-all-errors', '--max-time', '30', '-A', 'chuhe-xiangqi-v1-data-curation', url],
    { encoding: 'buffer', maxBuffer },
  );
  return stdout;
}

function stableID(path) {
  return `ancient-${createHash('sha256').update(`${repository}:${revision}:${path}`).digest('hex').slice(0, 20)}`;
}

function annotationsFor(parsed) {
  const annotations = {};
  parsed.moves.forEach((item, index) => {
    const text = item.comment?.replace(/\s+/g, ' ').trim();
    if (text && [...text].length <= 50) annotations[index + 1] = text;
  });
  return annotations;
}

const tree = JSON.parse((await download(treeUrl, 32 * 1024 * 1024)).toString('utf8'));
if (tree.truncated) throw new Error('GitHub tree response is truncated');

const records = [];
const uniqueLines = new Set();
for (const selection of selections) {
  const files = tree.tree
    .filter((entry) => entry.type === 'blob' && entry.path.startsWith(selection.prefix) && entry.path.toUpperCase().endsWith('.XQF'))
    .sort((left, right) => left.path.localeCompare(right.path, 'zh-CN'));
  let accepted = 0;
  for (const file of files) {
    const url = `${rawRoot}/${file.path.split('/').map(encodeURIComponent).join('/')}`;
    const bytes = await download(url);
    let parsed;
    let converted;
    try {
      parsed = parseXqf(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength), file.path);
      converted = convertTextToRecord(xqfMovesAsText(parsed), { title: parsed.title, sourceName: file.path });
    } catch (error) {
      console.warn(`跳过 ${file.path}：${error.message}`);
      continue;
    }
    const lineKey = `${converted.initialPosition.fen ?? 'standard'}:${converted.moves.map((move) => `${move.from}${move.to}`).join('')}`;
    if (uniqueLines.has(lineKey)) continue;
    uniqueLines.add(lineKey);
    const record = {
      ...converted,
      id: stableID(file.path),
      title: `${selection.manual} · ${parsed.title || file.path.split('/').at(-1).replace(/\.xqf$/i, '')}`,
      category: ['古谱', selection.category],
      players: parsed.players,
      result: parsed.result,
      source: {
        name: `象棋鱼 XQF 古谱（${selection.manual}）`,
        url: `https://github.com/${repository}/blob/${revision}/${file.path.split('/').map(encodeURIComponent).join('/')}`,
        rights: 'MIT License；XQF 数据来自 zfdang/chinese-chess-fish-android 固定提交。见 data/ATTRIBUTION.md 和 data/licenses/chinese-chess-fish-MIT.txt',
      },
      annotations: annotationsFor(parsed),
      tags: ['古谱', selection.manual, 'XQF 主线'],
    };
    validateAndReplay(record);
    records.push(record);
    accepted += 1;
    if (accepted >= selection.limit) break;
  }
  if (accepted < selection.limit) {
    throw new Error(`${selection.manual} 只通过 ${accepted}/${selection.limit} 盘规则校验`);
  }
}

await mkdir(dirname(outputPath), { recursive: true });
await writeFile(outputPath, `${JSON.stringify(records, null, 2)}\n`, 'utf8');
console.log(JSON.stringify({
  output: outputPath,
  revision,
  total: records.length,
  byManual: Object.fromEntries(selections.map(({ manual }) => [manual, records.filter((record) => record.tags.includes(manual)).length])),
}, null, 2));
