// Only supervise subprocesses launched by this desktop instance. A detached
// child owns a fresh process group; the desktop itself is never in that group.
const {spawn,execFileSync}=require('node:child_process');
const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms));

function snapshot(){
  return execFileSync('/bin/ps',['-axo','pid=,ppid=,pgid=,stat=,lstart='],{
    encoding:'utf8',env:{...process.env,LC_ALL:'en_US.UTF-8'}
  }).trim().split('\n').map(line=>{
    const match=line.trim().match(/^(\d+)\s+(\d+)\s+(\d+)\s+(\S+)\s+(.+)$/);
    return match&&{pid:Number(match[1]),parent:Number(match[2]),group:Number(match[3]),state:match[4],started:match[5]};
  }).filter(Boolean);
}

function createOwnedProcesses(){
  const groups=new Map();
  const remembered=new Map();
  let stopping=false;
  function launch(file,args,options){
    if(stopping)throw new Error('Desktop is shutting down');
    const child=spawn(file,args,{...options,detached:true});
    if(child.pid){
      const group=child.pid;
      groups.set(group,child);
      child.once('close',()=>{
        // A dead leader does not mean that its descendants have exited.
        try{if(!snapshot().some(p=>p.group===group&&!p.state.startsWith('Z')))groups.delete(group);}
        catch{/* Keep ownership until shutdown can verify it. */}
      });
    }
    return child;
  }
  async function stopAll({graceMs=3000,killMs=3000}={}){
    stopping=true;
    function members(){
      const rows=snapshot(), owned=new Set();
      for(const p of rows){
        if(groups.has(p.group)||remembered.get(p.pid)===p.started)owned.add(p.pid);
      }
      // Include children with a different process group (e.g. native workers).
      for(let changed=true;changed;){
        changed=false;
        for(const p of rows)if(owned.has(p.parent)&&!owned.has(p.pid)){
          owned.add(p.pid);changed=true;
        }
      }
      return rows.filter(p=>owned.has(p.pid)&&!p.state.startsWith('Z')).map(p=>{
        remembered.set(p.pid,p.started);return p;
      });
    }
    function signal(p,kind){
      try{process.kill(p.pid,kind);}catch(error){if(error.code!=='ESRCH')throw error;}
    }
    // Record descendants before sending TERM: a parent may exit immediately.
    let live=members();
    for(const child of groups.values())if(child.exitCode===null&&child.signalCode===null)child.kill('SIGTERM');
    let deadline=Date.now()+graceMs;
    while(live.length&&Date.now()<deadline){await sleep(100);live=members();}
    // Escalate only for verified owned processes, including reparented ones.
    for(const p of live)signal(p,'SIGTERM');
    deadline=Date.now()+1000;
    while(live.length&&Date.now()<deadline){await sleep(100);live=members();}
    deadline=Date.now()+killMs;
    while(live.length&&Date.now()<deadline){
      for(const p of live)signal(p,'SIGKILL');
      await sleep(100);live=members();
    }
    if(live.length)throw new Error('Owned processes still running: '+live.map(p=>p.pid).join(', '));
    groups.clear();remembered.clear();
  }
  return {launch,stopAll};
}
module.exports={createOwnedProcesses};
