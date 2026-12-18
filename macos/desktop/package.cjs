const packager = require('@electron/packager').packager;
const fs = require('node:fs');
const path = require('node:path');
const {execFileSync} = require('node:child_process');
const {createHash}=require('node:crypto');
const {APP_ID,readConfiguredIdentity,signRelease,checkCompatibleReleases}=require('./stable-signing.cjs');
const root=path.resolve(__dirname,'../..');
const runtime=path.join(root,'.runtime','desktop-build');
fs.mkdirSync(runtime,{recursive:true,mode:0o700});
const signing = readConfiguredIdentity(runtime);
const stage=path.join(runtime,'standalone');
fs.rmSync(stage,{recursive:true,force:true});
fs.mkdirSync(stage,{recursive:true,mode:0o700});
const chess=path.join(stage,'chess');
fs.mkdirSync(chess);
const copy=(src,dst)=>fs.cpSync(src,dst,{recursive:true,dereference:true});
for(const name of ['index.html','styles.css','styles-import.css','manifest.webmanifest','mobile-app-update.json','service-worker.js','package.json','start_jj.sh','src','icons']) copy(path.join(root,name),path.join(chess,name));
for(const name of ['records','licenses','ATTRIBUTION.md']) copy(path.join(root,'data',name),path.join(chess,'data',name));
for(const name of ['app_server.py','stop-orphaned-session.py','jj-computer-use-click.mjs','jj-computer-use-daemon.mjs']) copy(path.join(root,'scripts',name),path.join(chess,'scripts',name));
for(const name of ['engine.js','worker.js','dist','NOTICE.md','NNUE-License.md']) copy(path.join(root,'engine','pikafish',name),path.join(chess,'engine','pikafish',name));
// The standalone app must always work without fetching a network on first launch.
const engineDist=path.join(chess,'engine','pikafish','dist');
const nnue=path.join(engineDist,'pikafish.nnue');
if(!fs.existsSync(nnue)&&process.env.CHESS_PIKAFISH_NNUE)copy(process.env.CHESS_PIKAFISH_NNUE,nnue);
const expectedNet=JSON.parse(fs.readFileSync(path.join(engineDist,'version.json'),'utf8')).net_sha256;
if(!fs.existsSync(nnue)||!expectedNet||createHash('sha256').update(fs.readFileSync(nnue)).digest('hex')!==expectedNet){
 throw new Error('Missing/mismatched offline Pikafish NNUE; set CHESS_PIKAFISH_NNUE to the verified network');
}
// Resolve the same public, pinned CPython for build tools and runtime packaging.
const pythonVersion='3.12.13';
const pythonSource=process.env.CHESS_PORTABLE_PYTHON || (() => {
  try {
    const python=execFileSync('uv',['python','find','--managed-python',pythonVersion],{encoding:'utf8',stdio:['ignore','pipe','pipe']}).trim();
    return path.dirname(path.dirname(python));
  } catch {
    return path.join(require('node:os').homedir(),'.local','share','uv','python','cpython-'+pythonVersion+'-macos-aarch64-none');
  }
})();
const pythonBinary=path.join(pythonSource,'bin','python3.12');
if(!fs.existsSync(pythonBinary))throw new Error('Install portable Python '+pythonVersion+' with uv, or set CHESS_PORTABLE_PYTHON.');
execFileSync('/bin/bash',[path.join(root,'scripts/build-paddi-recognizer.sh')],{
  env:{...process.env,JJ_PADDICHESS_BUILD_PYTHON:process.env.JJ_PADDICHESS_BUILD_PYTHON || pythonBinary},stdio:'inherit',
});
execFileSync(pythonBinary,[path.join(root,'scripts/prepare-jj-release.py'),path.join(root,'macos/JJBridge')],{stdio:'inherit'});
const release=path.join(root,'macos/JJBridge/.build/release');
const target=path.join(chess,'macos/JJBridge/.build/release');
for(const name of ['jj-bridge','jj-visual-probe','JJBridge_JJBridgeCore.bundle']) copy(path.join(release,name),path.join(target,name));
const bundled=path.join(target,'JJBridge_JJBridgeCore.bundle');
for(const name of ['paddi-recognizer','xiangqi-nano-v3.onnx']) if(!fs.existsSync(path.join(bundled,name)))throw new Error('Missing packaged resource '+name);
const pythonDir=path.join(stage,'python');
fs.mkdirSync(path.join(pythonDir,'bin'),{recursive:true});
copy(pythonBinary,path.join(pythonDir,'bin/python3'));
// Packaged scripts need Python's standard library, not its package installer,
// Tk desktop tooling, duplicate executables, or an embedding-only libpython.
const pythonStdlib='python3.12';
const skippedPython=new Set(['site-packages','ensurepip','idlelib','tkinter','turtle.py','turtledemo','lib2to3','pydoc_data','test','tests']);
const libSource=path.join(pythonSource,'lib',pythonStdlib);
fs.cpSync(libSource,path.join(pythonDir,'lib',pythonStdlib),{
 recursive:true,dereference:true,filter(file){
   const parts=path.relative(libSource,file).split(path.sep);
   return !skippedPython.has(parts[0])&&!parts.includes('__pycache__')
     &&!path.basename(file).startsWith('_tkinter.')&&!parts[0].startsWith('config-');
 },
});
for(const file of ['LICENSE','LICENSE.txt','COPYING']){
 const from=path.join(pythonSource,file);
 if(fs.existsSync(from))copy(from,path.join(pythonDir,file));
}
function assertNoLinks(dir) {
  for(const entry of fs.readdirSync(dir,{withFileTypes:true})) {
    const child=path.join(dir,entry.name);
    if(entry.isSymbolicLink())throw new Error('Unexpected runtime symbolic link: '+child);
    if(entry.isDirectory())assertNoLinks(child);
  }
}
assertNoLinks(stage);
const nodeDir=path.join(stage,'node');
fs.mkdirSync(path.join(nodeDir,'bin'),{recursive:true});
// Electron already carries Node. A launcher wrapper reuses it without loading the GUI.
fs.writeFileSync(path.join(nodeDir,'bin/node'),[
 '#!/bin/sh',
 'exec env ELECTRON_RUN_AS_NODE=1 "$(dirname "$0")/../../../MacOS/楚河" "$@"',
 '',
].join('\n'),{mode:0o755});
const isolatedEnv={...process.env,PATH:[path.join(pythonDir,'bin'),path.join(nodeDir,'bin'),'/usr/bin','/bin','/usr/sbin','/sbin'].join(':'),PYTHONNOUSERSITE:'1',PYTHONDONTWRITEBYTECODE:'1'};
delete isolatedEnv.PYTHONPATH;delete isolatedEnv.PYTHONHOME;
execFileSync(path.join(pythonDir,'bin/python3'),['-c','import http.server, hashlib, secrets, json, ssl, sys; print(sys.version, sys.prefix)'],{env:isolatedEnv,stdio:'inherit'});
const iconset=path.join(runtime,'chuhe.iconset');
fs.mkdirSync(iconset,{recursive:true});
for(const n of [16,32,128,256,512]){
 for(const scale of [1,2]){
  const size=n*scale;
  execFileSync('/usr/bin/sips',['-z',String(size),String(size),path.join(root,'icons/icon-512.png'),'--out',path.join(iconset,'icon_'+n+'x'+n+(scale===2?'@2x':'')+'.png')],{stdio:'ignore'});
 }
}
const icon=path.join(runtime,'chuhe.icns');
execFileSync('/usr/bin/iconutil',['-c','icns',iconset,'-o',icon]);
(async()=>{
 const electronVersion=require('electron/package.json').version;
 const zipDir=path.join(runtime,'electron');
 const zipName='electron-v'+electronVersion+'-darwin-'+process.arch+'.zip';
 const zip=path.join(zipDir,zipName);
 const zipOptions={};
 if(fs.existsSync(zip)){
  const expected=JSON.parse(fs.readFileSync(path.join(__dirname,'node_modules/electron/checksums.json'),'utf8'))[zipName];
  const actual=createHash('sha256').update(fs.readFileSync(zip)).digest('hex');
  if(!expected||actual!==expected)throw new Error('Electron ZIP SHA-256 mismatch');
  zipOptions.electronZipDir=zipDir;
 }
 const output=fs.mkdtempSync(path.join(runtime,'output-'));
 const results=await packager({...zipOptions,dir:__dirname,name:'楚河',platform:'darwin',arch:process.arch,
   electronVersion,appBundleId:APP_ID,buildVersion:process.env.CHESS_BUILD_NUMBER || undefined,
   extendInfo:{NSAppleEventsUsageDescription:'楚河需要通过 System Events 读取 JJ 象棋窗口并执行用户启用的联动操作。'},
   out:output,overwrite:false,asar:true,prune:true,
   icon,extraResource:[chess,pythonDir,nodeDir],ignore:[/^\/node_modules(?:\/|$)/,/^\/package-lock\.json$/,/^\/(?:package|stable-signing)\.cjs$/]});
 for(const result of results){
  const bundle=path.join(result,'楚河.app');
  signRelease(bundle,signing);
  const bundledNode=path.join(bundle,'Contents/Resources/node/bin/node');
  execFileSync(bundledNode,['--input-type=module','-e',"if(typeof WebSocket!=='function'||typeof fetch!=='function')process.exit(1); console.log('Bundled Node '+process.versions.node)"],{cwd:bundle,env:isolatedEnv,stdio:'inherit'});
  if(process.env.CHESS_APP_STAGE_ONLY==='1'){
   console.log(bundle);
   continue;
  }
  // Publish only a completed, signed bundle. Keep the previous build if
  // packaging or signing fails, and leave Finder metadata outside the app.
  const destination=path.join(root,'macos','dist',path.basename(result),'楚河.app');
  fs.mkdirSync(path.dirname(destination),{recursive:true});
  const backup=path.join(output,'previous.app');
  if(fs.existsSync(destination)){
   // After the one-time migration from a legacy local build, refusal to
   // inherit the previous signed identity must not silently publish a new one.
   const prior= require('node:child_process').spawnSync('/usr/bin/codesign',['-d','--verbose=4',destination],{encoding:'utf8'});
   if(!/^Signature=adhoc$/m.test(prior.stderr || ''))checkCompatibleReleases(destination,bundle,signing);
   fs.renameSync(destination,backup);
  }
  try { fs.renameSync(bundle,destination); }
  catch(error) { if(fs.existsSync(backup))fs.renameSync(backup,destination); throw error; }
  fs.rmSync(backup,{recursive:true,force:true});
  console.log(destination);
 }
 if(process.env.CHESS_APP_STAGE_ONLY!=='1')fs.rmSync(output,{recursive:true,force:true});
 fs.rmSync(stage,{recursive:true,force:true});
})().catch(e=>{console.error(e);process.exitCode=1});
