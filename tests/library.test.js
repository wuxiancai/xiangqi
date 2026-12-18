import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { validateAndReplay } from '../src/rules.js';

test('built-in records are licensed, attributed, and all moves are legal', async () => {
  const [modern, ancient] = await Promise.all([
    readFile(new URL('../data/records/modern-games.json', import.meta.url), 'utf8').then(JSON.parse),
    readFile(new URL('../data/records/ancient-games.json', import.meta.url), 'utf8').then(JSON.parse),
  ]);
  const records = [...modern, ...ancient];
  for (const record of records) {
    assert.match(record.source.rights, /CC BY 4\.0|MIT License/);
    assert.ok(record.source.url);
    validateAndReplay(record);
  }
  assert.ok(records.length >= 100);
  assert.ok(records.filter((record) => record.category.includes('现代对局')).length >= 30);
  assert.ok(records.filter((record) => record.category.includes('残局')).length >= 40);
  assert.ok(records.filter((record) => record.category.includes('古谱')).length >= 30);
  for (const title of ['橘中秘', '梅花谱', '适情雅趣']) {
    assert.ok(records.some((record) => record.title.includes(title)));
  }
});
