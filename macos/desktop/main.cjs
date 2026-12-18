const { app, BrowserWindow, Menu, dialog, shell, ipcMain } = require('electron');
const { execFileSync } = require('node:child_process');
const { createOwnedProcesses } = require('./owned-processes.cjs');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const readline = require('node:readline');

const root = app.isPackaged ? path.join(process.resourcesPath,'chess') : path.resolve(__dirname,'../..');
const smoke = process.argv.includes('--smoke-test');
const smokeOffline = smoke && process.argv.includes('--engine-offline');
if (smoke) app.setPath('userData', fs.mkdtempSync(path.join(os.tmpdir(), 'chuhe-desktop-smoke-')));
const runtime = app.isPackaged ? path.join(app.getPath('userData'),'runtime') : path.join(root,'.runtime');
const importedData = app.isPackaged ? path.join(app.getPath('userData'),'imported') : path.join(root,'data','imported');
const env = { ...process.env };
const python = app.isPackaged ? path.join(process.resourcesPath,'python','bin','python3') : 'python3';
if(app.isPackaged) {
  // Never use an interpreter or developer tool installed on the host Mac.
  env.PATH = [path.join(process.resourcesPath,'python','bin'),path.join(process.resourcesPath,'node','bin'),'/usr/bin','/bin','/usr/sbin','/sbin'].join(':');
  Object.assign(env,{JJ_PACKAGED:'1',JJ_RUNTIME_DIR:runtime,JJ_IMPORTED_DATA_DIR:importedData,PYTHONDONTWRITEBYTECODE:'1',PYTHONNOUSERSITE:'1'});
  delete env.PYTHONHOME;
  delete env.PYTHONPATH;
} else {
  const nodeBins = path.join(os.homedir(), '.nvm/versions/node');
  const versions = fs.existsSync(nodeBins) ? fs.readdirSync(nodeBins).sort((a,b)=>b.localeCompare(a,undefined,{numeric:true})) : [];
  env.PATH = [...versions.map(v=>path.join(nodeBins,v,'bin')), '/opt/homebrew/bin', '/usr/local/bin',
    '/usr/bin', '/bin', '/usr/sbin', '/sbin', env.PATH || ''].join(':');
}

let win, server, launcher, baseUrl, quitting = false;
let linkageState = smoke ? "idle" : "checking";
const desktopLayout = fs.readFileSync(path.join(__dirname,'board-fit.css'),'utf8');
const sleep = ms => new Promise(r => setTimeout(r, ms));
const ownedProcesses=createOwnedProcesses();

function existingServer() {
  const first = Number(env.JJ_APP_PORT || 8000);
  for (let port=first; port<=first+10; port++) {
    let pids;
    try { pids = execFileSync('/usr/sbin/lsof',['-nP','-t','-iTCP:'+port,'-sTCP:LISTEN'],{encoding:'utf8',stdio:['ignore','pipe','ignore']}).trim().split(/\s+/); }
    catch { continue; }
    for (const pid of pids) {
      try {
        const cmd = execFileSync('/bin/ps',['-ww','-p',pid,'-o','command='],{encoding:'utf8',env:{...env,LC_ALL:'en_US.UTF-8'}});
        if (cmd.includes(path.join(root,'scripts/app_server.py')) || cmd.includes(path.join(root,'scripts/run_server.py'))) return 'http://localhost:'+port+'/';
      } catch { /* process exited */ }
    }
  }
  return null;
}

function ownedChild(file, args, extraEnv = {}) {
  return ownedProcesses.launch(file,args,{cwd:root,env:{...env,...extraEnv},stdio:['ignore','pipe','pipe']});
}

function lines(stream, callback) {
  readline.createInterface({input:stream,crlfDelay:Infinity}).on('line',callback);
}

function log(line) {
  const dest = path.join(runtime,'chess-desktop.log');
  // The existing launcher carries a short-lived pairing nonce in its URL.
  fs.appendFileSync(dest, line.replace(/(launch|nonce)=[0-9a-f]{32}/g,'$1=[redacted]')+'\n');
}

async function startServer() {
  if (!smoke) {
    execFileSync(python,[path.join(root,'scripts/stop-orphaned-session.py'),root,runtime],{env,stdio:'pipe'});
    const existing = existingServer();
    if (existing) return existing;
  }
  fs.mkdirSync(runtime,{recursive:true,mode:0o700});
  fs.mkdirSync(importedData,{recursive:true,mode:0o700});
  const port=smoke?String(41000+Math.floor(Math.random()*10000)):String(env.JJ_APP_PORT||8000);
  const child = app.isPackaged
    ? ownedChild(python,[path.join(root,'scripts/app_server.py')],{PORT:port})
    : ownedChild(python,[path.join(root,'scripts/run_server.py'),'--port',port]);
  server=child;
  return await new Promise((resolve,reject)=>{
    const timer=setTimeout(()=>reject(new Error('Chess 本地服务启动超时')),15000);
    const finish=(fn,value)=>{clearTimeout(timer);fn(value);};
    child.once('error',e=>finish(reject,e));
    child.once('exit',code=>{if(server===child) server=null;finish(reject,new Error('Chess 本地服务退出：'+code));});
    lines(child.stderr,log);
    lines(child.stdout,line=>{
      log(line);
      const m=line.match(/http:\/\/(?:127\.0\.0\.1|0\.0\.0\.0):(\d+)/);
      if(m) {
        if(app.isPackaged&&!smoke&&m[1]!==port) {
          child.kill('SIGTERM');
          finish(reject,new Error('端口 '+port+' 已被占用。请先关闭旧 Chess 服务，以保留现有棋局和设置。'));
        } else finish(resolve,'http://localhost:'+m[1]+'/');
      }
    });
  });
}

function sameOrigin(url) {
  try { return Boolean(baseUrl) && new URL(url).origin===new URL(baseUrl).origin; }
  catch { return false; }
}

function external(url) {
  if (/^https?:\/\//i.test(url)) void shell.openExternal(url);
}

async function showChess() {
  if (win && !win.isDestroyed()) { win.show(); win.focus(); return; }
  win=new BrowserWindow({width:1280,height:900,minWidth:760,minHeight:600,show:!smoke,
    webPreferences:{nodeIntegration:false,contextIsolation:true,sandbox:true,backgroundThrottling:false,preload:path.join(__dirname,'controls.cjs')}});
  if (smokeOffline) win.webContents.session.webRequest.onBeforeRequest({urls:['<all_urls>']}, (request, done) => {
    const url = new URL(request.url);
    done({cancel: ['https:', 'http:'].includes(url.protocol) && !['localhost', '127.0.0.1', '[::1]'].includes(url.hostname)});
  });
  let layoutReady = Promise.resolve();
  win.webContents.on('dom-ready',()=>{
    layoutReady=win.webContents.insertCSS(desktopLayout);
    void layoutReady.catch(e=>log(e.message));
  });
  win.webContents.on('will-navigate',(event,url)=>{if(!sameOrigin(url)){event.preventDefault();external(url);}});
  win.webContents.setWindowOpenHandler(({url})=>{if(!sameOrigin(url)) external(url); return {action:'deny'};});
  win.on('closed',()=>{win=null;});
  if(!baseUrl) baseUrl=await startServer();
  await win.loadURL(baseUrl);
  await layoutReady;
}

async function reportLaunchFailure(message) {
  const permissions = [
    ['JJ_PERMISSION_SCREEN','屏幕与系统音频录制','Privacy_ScreenCapture',
      '1. 按 Command + Q 完全退出楚河（不要只关闭窗口）。\n2. 打开苹果菜单 → 系统设置 → 隐私与安全性 → 录屏与系统录音（部分系统称屏幕与系统音频录制）。\n3. 找到楚河.app，打开右侧开关。如果已开启仍失败，关闭再开启；若仍失败，移除旧条目后点击 +，选择当前实际使用的楚河.app，再开启开关。\n4. 按系统要求验证身份，完成后重新打开楚河，再点击启动。'],
    ['JJ_PERMISSION_ACCESSIBILITY','辅助功能','Privacy_Accessibility',
      '1. 按 Command + Q 完全退出楚河。\n2. 打开苹果菜单 → 系统设置 → 隐私与安全性 → 辅助功能。\n3. 找到楚河.app 并开启开关。若没有条目，点击 + 选择当前实际使用的楚河.app；若已开启仍失败，移除旧条目并重新添加。\n4. 按系统要求验证身份，重新打开楚河，再点击启动。'],
    ['JJ_PERMISSION_AUTOMATION','自动化','Privacy_Automation',
      '1. 打开苹果菜单 → 系统设置 → 隐私与安全性 → 自动化。\n2. 展开楚河.app，开启 System Events（系统事件）的开关。\n3. 若已有条目但仍失败，确认正在使用的是当前版本，完全退出楚河再重新打开。\n4. 若没有楚河或 System Events 条目，macOS 不支持在此页面手动新增自动化授权；需由用户明确发起系统授权后才会出现。本版启动不会主动触发授权。授权未完成时可继续使用普通对弈。']
  ];
  const missing=permissions.filter(([code])=>message.includes(code));
  if(!missing.length) { dialog.showErrorBox('JJ 联动未启动或已结束',message); return; }
  const pane=missing[0][2];
  const name=missing.map(item=>item[1]).join('、');
  const detail=missing.map(item=>item[1]+'：\n'+item[3]).join('\n\n');
  const result=await dialog.showMessageBox({type:'warning',title:'楚河需要授权',message:'macOS '+name+'权限检查未通过',detail:detail+'\n\n当前应用：'+(process.platform==='darwin'&&app.isPackaged?path.dirname(path.dirname(path.dirname(process.execPath))):'楚河.app')+'\n\n如果这是第一次换用稳定签名的新版，即使旧开关显示开启，macOS 也可能需要重新授权。',buttons:['打开系统设置','取消'],defaultId:0,cancelId:1});
  if(result.response===0) await shell.openExternal('x-apple.systempreferences:com.apple.preference.security?'+pane);
}

async function checkStartupPermissions() {
  try {
    const probe=path.join(root,'macos/JJBridge/.build/release/jj-visual-probe');
    const args=['--check-permissions'];
    if((env.JJ_INPUT_DRIVER||'applescript')==='applescript') args.push('--require-accessibility','--require-automation');
    // Run the exact native probe used by the launcher, without capture,
    // consent requests, AppleEvents, or starting a linkage session.
    const output=await new Promise(resolve=>{
      const child=ownedChild(probe,args);
      let stdout='',stderr='';
      child.stdout.on('data',chunk=>{stdout+=chunk.toString();});
      child.stderr.on('data',chunk=>{stderr+=chunk.toString();});
      const timer=setTimeout(()=>{child.kill('SIGTERM');resolve({code:null,stdout,stderr:'权限检查超时'});},15000);
      child.once('error',e=>{clearTimeout(timer);resolve({code:null,stdout,stderr:e.message});});
      child.once('close',code=>{clearTimeout(timer);resolve({code,stdout,stderr});});
    });
    if(output.code===0&&output.stdout.includes('JJ_PROBE_PERMISSIONS_OK')) return;
    log('JJ_STARTUP_PERMISSION_CHECK code='+output.code+' '+output.stderr.trim());
    const markers=[];
    for(const [native,marker] of [['screen_capture_permission_missing','SCREEN'],['accessibility_permission_missing','ACCESSIBILITY'],['automation_permission_missing','AUTOMATION']]){
      if(output.stderr.includes(native)) markers.push('JJ_PERMISSION_'+marker);
    }
    if(!quitting){
      if(markers.length) await reportLaunchFailure(markers.join(' '));
      else if(output.stderr.includes('automation_status_unavailable')) dialog.showErrorBox('自动化权限暂时无法确认','System Events 状态检查未完成，不代表未授权。请重新打开楚河后再检查。\n'+output.stderr);
      else dialog.showErrorBox('楚河权限检查未完成','无法确认权限状态，请检查当前应用是否完整，再重新打开。\n'+output.stderr);
    }
  } finally {
    if(!quitting) setLinkageState('idle');
  }
}

function setLinkageState(next) {
  linkageState=next;
  if(win&&!win.isDestroyed()) win.webContents.send('chuhe:linkage-state',next);
}

function stopJJ() {
  if(quitting||linkageState==='stopping'||linkageState==='checking')return;
  if(!launcher){
    const child=ownedChild('/bin/bash',['start_jj.sh','stop']);
    launcher=child;
    setLinkageState('stopping');
    let errorText='';
    lines(child.stdout,log);
    lines(child.stderr,line=>{log(line);errorText=line;});
    child.once('error',error=>{errorText=error.message;});
    child.once('close',code=>{
      if(launcher!==child)return;
      launcher=null;
      if(quitting)return;
      setLinkageState('idle');
      if(code!==0) dialog.showErrorBox('停止未完成',errorText||'请查看本地服务日志。');
    });
    return;
  }
  setLinkageState('stopping');
  launcher.kill('SIGTERM');
}

ipcMain.handle('chuhe:linkage', (event, action) => {
  if(!win||event.sender!==win.webContents||event.senderFrame!==win.webContents.mainFrame||!sameOrigin(event.senderFrame.url)) return 'idle';
  if(action==='start') startJJ('auto');
  if(action==='stop') stopJJ();
  return linkageState;
});

function startJJ(side='auto',readOnly=false) {
  if (launcher || linkageState!=='idle' || quitting || !baseUrl) return;
  const child=ownedChild('/bin/bash',['start_jj.sh',side],{
    JJ_APP_PORT:new URL(baseUrl).port, JJ_DESKTOP_OPEN:'1', JJ_READ_ONLY:readOnly?'1':'0'
  });
  launcher=child;
  setLinkageState('starting');
  let opened=false;
  let errorText='';
  let rejectedOrigin=false;
  lines(child.stderr,line=>{log(line);errorText=line;});
  lines(child.stdout,line=>{
    const m=line.match(/^CHESS_DESKTOP_URL=(https?:\/\/[^\s]+)$/);
    if(!m){log(line);return;}
    if(linkageState==='stopping'||quitting||launcher!==child)return;
    const url=new URL(m[1]);
    if(url.hostname!=='localhost'||url.protocol!=='http:'||url.searchParams.get('jjAutoConnect')!=='1') return;
    if(url.origin!==new URL(baseUrl).origin){
      // Different origins have separate IndexedDB stores. Do not silently switch.
      rejectedOrigin=true;
      errorText='JJ 启动端口发生变化，请检查原有服务。';
      log('JJ_DESKTOP_ORIGIN_REJECT expected='+new URL(baseUrl).origin+' actual='+url.origin);
      child.kill('SIGTERM');
      return;
    }
    log('JJ_DESKTOP_ORIGIN_ACCEPT '+url.origin);
    opened=true;
    setLinkageState('running');
    if(win&&!win.isDestroyed()) void win.loadURL(url.href).catch(e=>log(e.message));
  });
  child.once('error',e=>{errorText=e.message;});
  child.once('close',async(code,signal)=>{
    if(launcher!==child)return;
    const stopped=linkageState==='stopping';
    launcher=null;
    if(quitting)return;
    try {
      // A new ordinary page has no auto-connect parameters or reconnect loop.
      if(opened&&win&&!win.isDestroyed()) await win.loadURL(baseUrl);
    } catch(e) { log(e.message); }
    finally { setLinkageState('idle'); }
    log('JJ_DESKTOP_LAUNCH_EXIT code='+code+' signal='+signal+' stopped='+stopped);
    if(!stopped && (rejectedOrigin || (code!==0 && signal!=='SIGTERM' && code!==143 && code!==130))) await reportLaunchFailure(errorText||'请查看原有 JJ Bridge 日志。');
  });
}

function installMenu() {
  Menu.setApplicationMenu(Menu.buildFromTemplate([
    {label:'楚河',submenu:[{role:'about'},{type:'separator'},{role:'quit',label:'退出楚河'}]},
    {label:'编辑',submenu:[{role:'undo'},{role:'redo'},{type:'separator'},{role:'cut'},{role:'copy'},{role:'paste'},{role:'selectAll'}]},
    {label:'JJ 联动',submenu:[
      {label:'启动联动（自动识别执方）',click:()=>startJJ()},
      {label:'启动联动（红方）',click:()=>startJJ('red')},
      {label:'启动联动（黑方）',click:()=>startJJ('black')},
      {label:'只读联动',click:()=>startJJ('auto',true)},
      {label:'停止本 App 启动的联动',click:()=>stopJJ()}
    ]},
    {label:'显示',submenu:[{role:'reload'},{role:'resetZoom'},{role:'zoomIn'},{role:'zoomOut'},{role:'togglefullscreen'}]},
    {label:'窗口',submenu:[{role:'minimize'},{role:'zoom'},{role:'close'}]}
  ]));
}

async function smokeTest() {
  const wc=win.webContents;
  const engineNotice=await wc.executeJavaScript(`(()=>{
    const original=document.querySelector('#engine-download-banner');
    const probe=original.cloneNode(true);
    original.removeAttribute('id');
    probe.hidden=false;
    document.body.append(probe);
    try {
      const states={};
      for(const state of ['loading','ready','error']){
        probe.dataset.state=state;
        states[state]=getComputedStyle(probe).display!=='none';
      }
      return states;
    } finally {probe.remove();original.id='engine-download-banner';}
  })()`);
  if(engineNotice.loading||engineNotice.ready||!engineNotice.error)process.exitCode=1;
  console.log('DESKTOP_ENGINE_NOTICE '+JSON.stringify(engineNotice));
  const result=await wc.executeJavaScript(`(async()=>{
    const {recordRepository}=await import('/src/storage.js');
    await recordRepository.putState('desktop-smoke',{verified:true});
    const state=await recordRepository.getState('desktop-smoke');
    const db=await new Promise((resolve,reject)=>{const r=indexedDB.open('chuhe-xiangqi-v1',2);r.onsuccess=()=>{const names=[...r.result.objectStoreNames];r.result.close();resolve(names)};r.onerror=()=>reject(r.error)});
    const records=await recordRepository.projectStorageAvailable();
    const start=document.querySelector('#desktop-jj-start'),resume=document.querySelector('#jj-continue'),stop=document.querySelector('#desktop-jj-stop');
    const controls=!!start&&!!resume&&!!stop&&document.querySelector('#restart-button').nextElementSibling===start
      &&start.nextElementSibling===resume&&resume.nextElementSibling===stop&&!start.disabled&&resume.disabled&&!stop.disabled;
    return {title:document.title,isolated:crossOriginIsolated,secure:isSecureContext,sharedArrayBuffer:typeof SharedArrayBuffer==='function',webLocks:!!navigator.locks,nodeIntegration:typeof require!=='undefined',controls,ordinary:!new URLSearchParams(location.search).has('jjAutoConnect'),stores:db,storageRoundTrip:state?.verified===true,records,board:!!document.querySelector('svg')};
  })()`);
  // Engine status is allowed to initialize in the unchanged Web code.
  let engineStatus='';
  for(let i=0;i<60;i++){
    engineStatus=await wc.executeJavaScript("document.querySelector('#pikafish-status')?.textContent||''");
    if(/已就绪|分析完成|启动失败|加载失败|不可用/.test(engineStatus))break;
    await sleep(1000);
  }
  const simplified = await wc.executeJavaScript(`(() => {
    const panel=document.querySelector('#jj-bridge-panel');
    const upgrade=document.querySelector('#pikafish-upgrade');
    const prefs=document.querySelector('#settings-dialog');
    const results=document.querySelector('#pikafish-lines');
    const empty=results.cloneNode(false);
    empty.removeAttribute('id');
    results.after(empty);
    const noEmptySpace=getComputedStyle(empty).display==='none'&&empty.getBoundingClientRect().height===0;
    empty.remove();
    return !!panel&&!!upgrade&&prefs.contains(document.querySelector('#jj-bridge-port'))
      &&prefs.contains(document.querySelector('#jj-bridge-connect'))&&!panel.querySelector('.jj-bridge-controls')
      &&noEmptySpace&&!document.querySelector('#jj-new-game-hint, #red-evaluation, .engine-footnote, #pikafish-lines .black, .engine-side-heading');
  })()`);
  if(!simplified)process.exitCode=1;
  console.log('DESKTOP_SIMPLIFIED_UI '+simplified);
  if(smokeOffline && /^(已就绪|分析完成)/.test(engineStatus)){
    const kept = await wc.executeJavaScript(`(async()=>{
      const button=document.querySelector('#pikafish-upgrade');
      button.click();
      for(let i=0;i<100&&button.disabled;i++)await new Promise(r=>setTimeout(r,50));
      return !button.disabled&&/当前引擎未更改/.test(document.querySelector('#toast').textContent)
        &&/^(已就绪|分析完成)/.test(document.querySelector('#pikafish-status').textContent)
        &&!document.querySelector('#pikafish-analyze').disabled;
    })()`);
    if(!kept)process.exitCode=1;
    console.log('DESKTOP_OFFLINE_UPGRADE_KEPT_ENGINE '+kept);
  }
  const layouts=[];
  for (const [width,height] of [[1280,869],[1024,690],[800,570],[1440,950]]) {
    win.setContentSize(width,height);
    for(let attempt=0;attempt<40;attempt++){
      const size=await wc.executeJavaScript('[innerWidth,innerHeight]');
      if(size[0]===width&&size[1]===height)break;
      await sleep(50);
    }
    const layout=await wc.executeJavaScript(`(()=>{
      window.scrollTo(0,0);
      const board=document.querySelector('#play-board').getBoundingClientRect();
      const controls=document.querySelector('.play-actions').getBoundingClientRect();
      const buttons=['restart-button','desktop-jj-start','jj-continue','desktop-jj-stop'].map(id=>document.getElementById(id).getBoundingClientRect());
      return {width:innerWidth,height:innerHeight,boardWidth:board.width,boardHeight:board.height,
        boardTop:board.top,boardBottom:board.bottom,controlsBottom:controls.bottom,
        fits:board.width>0&&board.left>=0&&board.right<=innerWidth+1&&board.top>=0&&board.bottom<=innerHeight+1&&controls.bottom<=innerHeight+1,
        buttonsInRow:buttons.every(b=>Math.abs(b.top-buttons[0].top)<1&&b.left>=0&&b.right<=innerWidth+1),
        ratio:Math.abs(board.width/board.height-500/550)<.002};
    })()`);
    layouts.push({...layout,requestedSize:layout.width===width&&layout.height===height});
  }
  const responsive=layouts.every(x=>x.requestedSize&&x.fits&&x.ratio&&x.buttonsInRow)&&layouts[0].boardWidth>layouts[1].boardWidth&&layouts[1].boardWidth>layouts[2].boardWidth;
  console.log('DESKTOP_LAYOUT '+JSON.stringify(layouts));
  console.log('DESKTOP_SMOKE '+JSON.stringify({...result,engineStatus,responsive}));
  if(!responsive)process.exitCode=1;
  if(!result.controls||!result.ordinary||!result.isolated||!result.secure||!result.sharedArrayBuffer||!result.webLocks||result.nodeIntegration||!result.records||!result.board||!result.stores.includes('state')||!result.stores.includes('records')||!result.storageRoundTrip||!(/^(已就绪|分析完成)/.test(engineStatus))) process.exitCode=1;
  app.quit();
}

app.on('before-quit',event=>{
  event.preventDefault();
  if(quitting)return;
  quitting=true;
  void ownedProcesses.stopAll().then(()=>{
    if(smoke)console.log('DESKTOP_SHUTDOWN ownedProcesses=0');
    app.exit(process.exitCode||0);
  }).catch(error=>{
    quitting=false;
    log('DESKTOP_SHUTDOWN_FAILED '+error.message);
    if(smoke){process.exitCode=1;app.exit(1);}
    else dialog.showErrorBox('退出清理未完成',error.message+'。请重试退出。');
  });
});
app.on('window-all-closed',()=>app.quit());
app.on('activate',()=>{if(!quitting&&!win)void showChess();});
if(!smoke&&!app.requestSingleInstanceLock()){app.quit();}
else {
  app.on('second-instance',()=>{if(win&&!win.isDestroyed()){win.show();win.focus();}});
  app.whenReady().then(async()=>{installMenu();await showChess();if(smoke)await smokeTest();else await checkStartupPermissions();}).catch(e=>{
    console.error(e.message);
    if(!smoke)dialog.showErrorBox('楚河启动失败',e.message);
    process.exitCode=1;app.quit();
  });
}
