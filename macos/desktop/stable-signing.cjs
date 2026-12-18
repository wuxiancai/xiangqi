const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { execFileSync } = require('node:child_process');

const APP_ID = 'cn.wuxiancai.chuhe.desktop';
const HELPER_ROOT = 'Resources/chess/macos/JJBridge/.build/release';
const NATIVE_RUNTIME = [
  [HELPER_ROOT + '/jj-bridge', APP_ID + '.jj-bridge'],
  [HELPER_ROOT + '/jj-visual-probe', APP_ID + '.jj-visual-probe'],
  [HELPER_ROOT + '/JJBridge_JJBridgeCore.bundle/paddi-recognizer', APP_ID + '.paddi'],
  ['Resources/python/bin/python3', APP_ID + '.python'],
];

function requireDevelopmentIdentity(profile, identities) {
  const fingerprint = String(profile?.fingerprint ?? '').toUpperCase();
  const teamIdentifier = String(profile?.teamIdentifier ?? '').toUpperCase();
  if (!/^[A-F0-9]{40}$/.test(fingerprint) || !/^[A-Z0-9]{10}$/.test(teamIdentifier)) {
    throw new Error('缺少有效的楚河开发签名配置；不会改用临时签名。');
  }
  const available = [...identities.matchAll(/^\s*\d+\)\s+([A-F0-9]{40})\s+"Apple Development:[^"]+"/gm)];
  if (!available.some((entry) => entry[1] === fingerprint)) {
    throw new Error('原 Apple Development 签名身份已不在钥匙串或已失效；未生成新包。');
  }
  return { fingerprint, teamIdentifier };
}

function readConfiguredIdentity(runtime, env = process.env) {
  const configPaths = [path.join(runtime, 'signing-identity.json'), path.join(os.homedir(), '.config', 'chuhe', 'desktop-signing.json')];
  const configPath = configPaths.find((file) => fs.existsSync(file));
  let profile;
  if (env.CHESS_CODESIGN_CERT_SHA1 || env.CHESS_CODESIGN_TEAM) {
    profile = { fingerprint: env.CHESS_CODESIGN_CERT_SHA1, teamIdentifier: env.CHESS_CODESIGN_TEAM };
  } else if (configPath) {
    profile = JSON.parse(fs.readFileSync(configPath, 'utf8'));
  }
  return requireDevelopmentIdentity(profile, execFileSync('/usr/bin/security', ['find-identity', '-v', '-p', 'codesigning'], {
    encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
  }));
}

function requireStableSignature(details, requirement, identifier, team) {
  const lines = details.split(/\r?\n/);
  if (!lines.includes('Identifier=' + identifier) || !lines.includes('TeamIdentifier=' + team)
    || !lines.some((line) => line.startsWith('Authority=Apple Development:'))
    || lines.includes('Signature=adhoc')
    || !requirement.includes('identifier "' + identifier + '"')
    || !requirement.includes('anchor apple generic') || /\bcdhash\b/.test(requirement)) {
    throw new Error('楚河签名身份不稳定或与配置不符：' + identifier);
  }
}

function output(cmd, args) {
  const result = require('node:child_process').spawnSync(cmd, args, { encoding: 'utf8' });
  if (result.error || result.status !== 0) throw new Error('代码签名检查失败：' + path.basename(args[args.length - 1]));
  return result.stdout + '\n' + result.stderr;
}

function signedIdentity(file) {
  const details = output('/usr/bin/codesign', ['-d', '--verbose=4', file]);
  const requirement = /^designated => (.+)$/m.exec(output('/usr/bin/codesign', ['-d', '-r-', file]))?.[1] ?? '';
  return { details, requirement };
}

function validateReleaseSignature(bundle, profile) {
  execFileSync('/usr/bin/codesign', ['--verify', '--deep', '--strict', bundle], { stdio: 'inherit' });
  const artifacts = [[bundle, APP_ID], ...NATIVE_RUNTIME.map(([relative, identifier]) =>
    [path.join(bundle, 'Contents', relative), identifier])];
  return artifacts.map(([file, identifier]) => {
    const {details, requirement} = signedIdentity(file);
    requireStableSignature(details, requirement, identifier, profile.teamIdentifier);
    return {file, requirement};
  });
}

function checkCompatibleReleases(before, after, profile) {
  const a = validateReleaseSignature(before, profile);
  const b = validateReleaseSignature(after, profile);
  for (let i = 0; i < a.length; i++) {
    execFileSync('/usr/bin/codesign', ['--verify', '-R=' + a[i].requirement, b[i].file], {stdio: 'pipe'});
    execFileSync('/usr/bin/codesign', ['--verify', '-R=' + b[i].requirement, a[i].file], {stdio: 'pipe'});
  }
}

function signRelease(bundle, profile) {
  function sign(file, id) {
    const options = ['--force', '--sign', profile.fingerprint, '--timestamp=none', '--preserve-metadata=entitlements'];
    if (id) options.push('--identifier', id);
    execFileSync('/usr/bin/codesign', [...options, file], {stdio: 'inherit', timeout: 30000});
  }
  function signLibraries(dir) {
    for (const item of fs.readdirSync(dir, {withFileTypes:true})) {
      const candidate = path.join(dir, item.name);
      if (item.isDirectory()) signLibraries(candidate);
      else if (item.isFile() && /\.(?:dylib|so|node)$/.test(item.name)) sign(candidate);
    }
  }
  const contents = path.join(bundle, 'Contents');
  const frameworks = path.join(contents, 'Frameworks');
  signLibraries(frameworks);
  for (const entry of fs.readdirSync(frameworks, {withFileTypes:true})) {
    if (entry.isDirectory() && /\.(?:app|framework|xpc)$/.test(entry.name)) sign(path.join(frameworks, entry.name));
  }
  signLibraries(path.join(contents, 'Resources/python/lib'));
  for (const [relative, identifier] of NATIVE_RUNTIME) sign(path.join(contents, relative), identifier);
  sign(bundle);
  validateReleaseSignature(bundle, profile);
}

module.exports = { APP_ID, readConfiguredIdentity, requireDevelopmentIdentity, requireStableSignature, signRelease, validateReleaseSignature, checkCompatibleReleases };
