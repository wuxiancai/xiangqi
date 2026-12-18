import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
const require = createRequire(import.meta.url);

test('release signing requires an explicitly selected available Apple Development identity', () => {
  const signing = require('../macos/desktop/stable-signing.cjs');
  const fingerprint = 'A'.repeat(40);
  const identities = '  1) ' + fingerprint + ' "Apple Development: Local developer"\n';
  assert.equal(signing.requireDevelopmentIdentity({fingerprint, teamIdentifier: 'ABCD123456'}, identities).fingerprint, fingerprint);
  assert.throws(() => signing.requireDevelopmentIdentity({fingerprint: '-', teamIdentifier: 'ABCD123456'}, identities), /签名/);
  assert.throws(() => signing.requireDevelopmentIdentity({fingerprint: 'B'.repeat(40), teamIdentifier: 'ABCD123456'}, identities), /钥匙串/);
});

test('release identity validation forbids ad hoc, an unexpected team, or an unstable requirement', () => {
  const signing = require('../macos/desktop/stable-signing.cjs');
  const id = signing.APP_ID;
  const expected = 'ABCD123456';
  const valid = 'Identifier='+id+'\nAuthority=Apple Development: Local developer\nTeamIdentifier='+expected;
  const dr = 'identifier "'+id+'" and anchor apple generic and certificate leaf[subject.CN] = "Apple Development: Local developer"';
  assert.doesNotThrow(() => signing.requireStableSignature(valid, dr, id, expected));
  assert.throws(() => signing.requireStableSignature(valid+'\nSignature=adhoc', dr, id, expected), /签名/);
  assert.throws(() => signing.requireStableSignature(valid, dr, id, 'ZZZZ987654'), /签名/);
  assert.throws(() => signing.requireStableSignature(valid, 'cdhash H"abcd"', id, expected), /签名/);
});
