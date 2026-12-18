// Desktop-only controls. No Electron or arbitrary process API is exposed to Web code.
const { ipcRenderer } = require('electron');
window.addEventListener('DOMContentLoaded', () => {
  const restart = document.getElementById('restart-button');
  const resume = document.getElementById('jj-continue');
  if (!restart || !resume) return;
  const button = (id, label) => {
    const el = document.createElement('button');
    el.type = 'button';
    el.className = 'secondary-button';
    el.id = id;
    el.textContent = label;
    el.disabled = true;
    return el;
  };
  const start = button('desktop-jj-start', '启动');
  const stop = button('desktop-jj-stop', '停止');
  start.title = '启动 JJ 联动（自动识别执方）';
  stop.title = '停止 JJ 联动，恢复普通对弈';
  restart.after(start, resume, stop);
  function render(state) {
    start.disabled = state !== 'idle';
    stop.disabled = state === 'checking' || state === 'stopping';
    start.textContent = state === 'starting' ? '启动中…' : '启动';
    stop.textContent = state === 'stopping' ? '停止中…' : '停止';
  }
  ipcRenderer.on('chuhe:linkage-state', (_event, state) => render(state));
  ipcRenderer.invoke('chuhe:linkage', 'status').then(render);
  for (const [el, action] of [[start,'start'],[stop,'stop']]) {
    el.addEventListener('click', async event => {
      if (!event.isTrusted || el.disabled) return;
      render(await ipcRenderer.invoke('chuhe:linkage', action));
    });
  }
}, { once: true });
