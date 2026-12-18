import test from 'node:test';
import assert from 'node:assert/strict';
import {spawn,execFileSync} from 'node:child_process';
import {once} from 'node:events';
import {createRequire} from 'node:module';
const require=createRequire(import.meta.url);
const {createOwnedProcesses}=require('../macos/desktop/owned-processes.cjs');

function alive(pid){
  try{return !/^Z/.test(execFileSync('/bin/ps',['-p',String(pid),'-o','stat='],{encoding:'utf8',stdio:['ignore','pipe','ignore']}).trim());}
  catch{return false;}
}
const options={stdio:['ignore','pipe','pipe']};

test('desktop shutdown reaps its service and descendants, preserving unrelated processes',{skip:process.platform!=='darwin',timeout:15000},async()=>{
  const supervisor=createOwnedProcesses();
  const unrelated=spawn('/bin/sleep',['60'],{...options,detached:true});
  let worker;
  try{
    const root=supervisor.launch(process.execPath,['-e',`
      const {spawn}=require('node:child_process');
      const child=spawn(process.execPath,['-e',"process.on('SIGTERM',()=>{});setInterval(()=>{},1000)"],{detached:true,stdio:'ignore'});
      console.log(child.pid);setInterval(()=>{},1000);
    `],options);
    const [data]=await once(root.stdout,'data');
    worker=Number(String(data).trim());
    assert.ok(worker>1);assert.ok(alive(worker));
    await supervisor.stopAll({graceMs:100,killMs:3000});
    assert.equal(alive(root.pid),false);
    assert.equal(alive(worker),false);
    assert.ok(alive(unrelated.pid));
    assert.throws(()=>supervisor.launch('/bin/sleep',['60'],options),/shutting down/);
  }finally{
    if(worker&&alive(worker))try{process.kill(worker,'SIGKILL');}catch{}
    await supervisor.stopAll({graceMs:100,killMs:1000});
    unrelated.kill('SIGKILL');
  }
});

test('desktop shutdown catches a surviving worker after its launcher exits',{skip:process.platform!=='darwin',timeout:15000},async()=>{
  const supervisor=createOwnedProcesses();
  let worker;
  try{
    const root=supervisor.launch('/bin/bash',['-c','/bin/sleep 60 </dev/null >/dev/null 2>&1 & echo $!'],options);
    const [data]=await once(root.stdout,'data');
    worker=Number(String(data).trim());
    if(root.exitCode===null)await once(root,'exit');
    assert.ok(worker>1&&alive(worker));
    await supervisor.stopAll({graceMs:100,killMs:3000});
    assert.equal(alive(worker),false);
  }finally{
    if(worker&&alive(worker))try{process.kill(worker,'SIGKILL');}catch{}
    await supervisor.stopAll({graceMs:100,killMs:1000});
  }
});
