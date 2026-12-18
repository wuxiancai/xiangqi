import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { EventEmitter } from 'node:events';
import vm from 'node:vm';
import path from 'node:path';

const main = readFileSync(new URL('../macos/desktop/main.cjs', import.meta.url), 'utf8');

test('opening desktop loads ordinary page and immediately checks permissions without starting linkage', async () => {
  const startup = main.match(/app\.whenReady\(\)\.then\((async\(\)=>\{[^\n]+\})\)\.catch/);
  assert.ok(startup);
  for (const smoke of [false, true]) {
    const calls = [];
    const run = vm.runInNewContext(startup[1], {
      smoke, installMenu: () => calls.push('menu'),
      showChess: async () => calls.push('page'),
      smokeTest: async () => calls.push('smoke'),
      checkStartupPermissions: async () => calls.push('permissions'),
      startJJ: () => calls.push('unexpected-linkage'),
    });
    await run();
    assert.deepEqual(calls, smoke ? ['menu','page','smoke'] : ['menu','page','permissions']);
  }
});

function harness() {
  const children = [], loads = [], states = [], errors = [], prompts = [], settings = [];
  const frame = {url:'http://localhost:8000/'};
  const wc = {mainFrame:frame,send:(_channel,state)=>states.push(state)};
  const win = {webContents:wc,isDestroyed:()=>false,loadURL:async url=>loads.push(url)};
  const baseUrl = frame.url;
  let handler;
  const code=main.slice(main.indexOf('async function reportLaunchFailure('),main.indexOf('function installMenu('));
  const ctx=vm.createContext({
    win,baseUrl,launcher:null,linkageState:'idle',quitting:false,URL,path,
    process:{platform:'darwin',execPath:'/Applications/楚河.app/Contents/MacOS/楚河'},app:{isPackaged:true},
    sameOrigin:url=>new URL(url).origin===new URL(baseUrl).origin,
    ipcMain:{handle:(_channel,fn)=>{handler=fn;}},
    ownedChild:(file,args,env)=>{
      const child=new EventEmitter();
      child.stdout={};child.stderr={};child.kills=[];
      child.kill=signal=>{child.kills.push(signal);return true;};
      children.push({file,args,env,child});return child;
    },
    lines:(stream,fn)=>{stream.line=fn;},log:()=>{},
    dialog:{showErrorBox:(_title,msg)=>errors.push(msg),showMessageBox:async options=>{prompts.push(options);return {response:0};}},
    shell:{openExternal:async url=>settings.push(url)},
  });
  vm.runInContext(code,ctx);
  const action=(name,event={sender:wc,senderFrame:frame})=>handler(event,name);
  const url='http://localhost:8000/?jjAutoConnect=1&jjSide=auto&launch=fixture';
  return {children,loads,states,errors,prompts,settings,action,url};
}
const tick=()=>new Promise(resolve=>setImmediate(resolve));

test('explicit start uses original auto-side launcher once; stop waits for its close then restores ordinary page',async()=>{
  const h=harness();
  assert.equal(h.action('status'),'idle');
  assert.equal(h.action('start'),'starting');
  assert.equal(h.action('start'),'starting');
  assert.equal(h.children.length,1);
  const {file,args,env,child}=h.children[0];
  assert.equal(file,'/bin/bash');
  assert.equal(JSON.stringify(args),'["start_jj.sh","auto"]');
  assert.equal(env.JJ_READ_ONLY,'0');
  assert.equal(env.JJ_DESKTOP_OPEN,'1');
  child.stdout.line('CHESS_DESKTOP_URL='+h.url);
  assert.equal(h.action('status'),'running');
  assert.deepEqual(h.loads,[h.url]);
  assert.equal(h.action('stop'),'stopping');
  assert.equal(h.action('start'),'stopping');
  assert.deepEqual(child.kills,['SIGTERM']);
  assert.deepEqual(h.loads,[h.url]);
  child.emit('close',143,null);
  await tick();
  assert.deepEqual(h.loads,[h.url,'http://localhost:8000/']);
  assert.equal(h.action('status'),'idle');
  assert.equal(h.action('start'),'starting');
  assert.equal(h.children.length,2);
  assert.deepEqual(h.errors,[]);
});

test('idle stop invokes explicit cleanup without starting a session', async()=>{
  const h=harness();
  assert.equal(h.action('stop',{sender:{},senderFrame:{url:'http://localhost:8000/'}}),'idle');
  assert.equal(h.children.length,0);
  assert.equal(h.action('stop'),'stopping');
  assert.equal(h.action('stop'),'stopping');
  assert.equal(h.action('start'),'stopping');
  assert.equal(h.children.length,1);
  assert.equal(JSON.stringify(h.children[0].args),'["start_jj.sh","stop"]');
  h.children[0].child.emit('close',0,null);
  assert.equal(h.action('status'),'idle');
  assert.deepEqual(h.errors,[]);
  assert.deepEqual(h.loads,[]);
});

test('stop during startup ignores a late linkage URL; foreign senders cannot launch or stop',async()=>{
  const h=harness();
  assert.equal(h.action('start',{sender:{},senderFrame:{url:'http://localhost:8000/'}}),'idle');
  assert.equal(h.children.length,0);
  h.action('start');
  const {child}=h.children[0];
  h.action('stop');
  child.stdout.line('CHESS_DESKTOP_URL='+h.url);
  assert.deepEqual(h.loads,[]);
  child.emit('close',143,null);
  await tick();
  assert.equal(h.action('status'),'idle');
  assert.deepEqual(h.errors,[]);
});

test('unexpected origin is reported even if the launcher exits with SIGTERM', async()=>{
  const h=harness();
  h.action('start');
  const {child}=h.children[0];
  child.stdout.line('CHESS_DESKTOP_URL='+h.url.replace(':8000',':8001'));
  assert.deepEqual(child.kills,['SIGTERM']);
  assert.deepEqual(h.loads,[]);
  child.emit('close',143,null);
  await tick();
  assert.equal(h.action('status'),'idle');
  assert.match(h.errors[0],/端口发生变化/);
});

test('permission failures open the specific settings pane instead of generic error', async()=>{
  for(const [marker,pane] of [
    ['SCREEN','Privacy_ScreenCapture'],['ACCESSIBILITY','Privacy_Accessibility'],['AUTOMATION','Privacy_Automation']
  ]){
    const h=harness();
    h.action('start');
    const {child}=h.children[0];
    child.stderr.line('错误：JJ_PERMISSION_'+marker+'：授权未完成');
    child.emit('close',1,null);
    await tick();
    assert.equal(h.action('status'),'idle');
    assert.equal(h.prompts.length,1);
    assert.equal(h.prompts[0].buttons[0],'打开系统设置');
    assert.match(h.prompts[0].detail,/系统设置 → 隐私与安全性/);
    assert.match(h.prompts[0].detail,/当前应用：\/Applications\/楚河.app/);
    assert.match(h.prompts[0].detail,/重新打包/);
    assert.deepEqual(h.settings,['x-apple.systempreferences:com.apple.preference.security?'+pane]);
    assert.deepEqual(h.errors,[]);
  }
});

test('startup permission probe is silent on success and combines missing permissions in one guidance dialog', async()=>{
  const code=main.slice(main.indexOf('async function checkStartupPermissions('),main.indexOf('function setLinkageState('));
  for(const [driver,stdout,stderr,exitCode,expected] of [
    ['applescript','JJ_PROBE_PERMISSIONS_OK','',0,[]],
    ['applescript','','JJ_PROBE_ERROR=screen_capture_permission_missing\nJJ_PROBE_ERROR=accessibility_permission_missing\nJJ_PROBE_ERROR=automation_permission_missing status=-1744',2,['JJ_PERMISSION_SCREEN JJ_PERMISSION_ACCESSIBILITY JJ_PERMISSION_AUTOMATION']],
    ['computer-use','JJ_PROBE_PERMISSIONS_OK','',0,[]],
    ['applescript','','JJ_PROBE_ERROR=automation_status_unavailable status=-600',3,[]],
  ]){
    const calls=[],errors=[],states=[];
    const context=vm.createContext({
      path,root:'/Applications/楚河.app/Contents/Resources/chess',env:{JJ_INPUT_DRIVER:driver},quitting:false,
      setTimeout,clearTimeout,log:()=>{},
      ownedChild:(file,args)=>{
        assert.ok(file.endsWith('/jj-visual-probe'));
        assert.deepEqual(Array.from(args),driver==='applescript'?['--check-permissions','--require-accessibility','--require-automation']:['--check-permissions']);
        const child=new EventEmitter();
        child.stdout=new EventEmitter();child.stderr=new EventEmitter();
        setImmediate(()=>{child.stdout.emit('data',stdout);child.stderr.emit('data',stderr);child.emit('close',exitCode);});
        return child;
      },
      reportLaunchFailure:async message=>calls.push(message),
      dialog:{showErrorBox:(_title,message)=>errors.push(message)},
      setLinkageState:state=>states.push(state),
    });
    vm.runInContext(code,context);
    await vm.runInContext('checkStartupPermissions()',context);
    assert.deepEqual(calls,expected);
    if(exitCode===3) assert.match(errors[0],/不代表未授权/);
    else assert.deepEqual(errors,[]);
    assert.deepEqual(states,['idle']);
  }
});

test('multiple missing permissions are described in one app dialog',async()=>{
  const h=harness();
  h.action('start');
  const {child}=h.children[0];
  child.stderr.line('JJ_PERMISSION_SCREEN JJ_PERMISSION_ACCESSIBILITY JJ_PERMISSION_AUTOMATION');
  child.emit('close',1,null);
  await tick();
  assert.equal(h.prompts.length,1);
  for(const name of ['录屏与系统录音','辅助功能','自动化']) assert.ok(h.prompts[0].detail.includes(name));
  assert.equal(h.settings.length,1);
});
