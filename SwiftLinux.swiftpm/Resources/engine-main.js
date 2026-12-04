// engine-main.js
// Page script of the JIT engine. Starts the engine in a Web Worker (or, if
// that is not possible, in this page) and relays messages between it and the
// app (window.webkit.messageHandlers.engine).
'use strict';

(function () {
let worker = null;
let mode = 'worker';
let alive = false;
let pageLoaded = false;
const queue = [];
const harts = [];   // workers of the further harts (several CPUs)

function toApp(message) {
  const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.engine;
  if (h) h.postMessage(message);
  else if (window.__engineHost) window.__engineHost(message);   // tests outside the app
}

function fromEngine(m) {
  if (m.t === 'hello') {
    if (alive) return;
    if (!m.ok) {
      if (mode === 'worker') usePage('worker cannot reach the app');
      else toApp({ t: 'nofs' });
      return;
    }
    alive = true;
    toApp({ t: 'ready', mode, isolated: !!window.crossOriginIsolated });
    while (queue.length) toEngine(queue.shift());
    return;
  }
  if (m.t === 'spawn') { spawnHarts(m); return; }
  if (m.t === 'off') stopHarts();
  toApp(m);
}

/// Several CPUs: one more worker per hart, sharing the engine's memory.
function spawnHarts(m) {
  for (const h of m.harts) {
    let w;
    try {
      w = new Worker('engine-worker.js');
    } catch (e) {
      toApp({ t: 'log', text: 'hart ' + h.hart + ': no worker: ' + e });
      continue;
    }
    w.onmessage = (e) => { if (e.data.t === 'log') toApp(e.data); };
    w.onerror = (e) => toApp({ t: 'log', text: 'hart ' + h.hart + ' worker error: ' + (e.message || '') });
    const msg = { t: 'secondary', memory: m.memory, ctl: m.ctl, body: m.body, wasm: m.wasm, hart: h.hart, stack: h.stack, clock: m.clock };
    try {
      w.postMessage(Object.assign({ module: m.module }, msg));
    } catch (e) {
      w.postMessage(msg);   // (each worker compiles the engine)
    }
    harts.push(w);
  }
}

function stopHarts() {
  while (harts.length) harts.pop().terminate();
}

function toEngine(m) {
  if (!alive && m.t !== 'hello') { queue.push(m); return; }
  if (mode === 'worker') worker.postMessage(m);
  else window.__engineWorkerHandle(m);
}

function usePage(reason) {
  if (mode === 'page') return;
  toApp({ t: 'log', text: 'running the engine in the page: ' + reason });
  mode = 'page';
  if (worker) { worker.terminate(); worker = null; }
  window.__engineToPage = fromEngine;
  const s = document.createElement('script');
  s.src = 'engine-worker.js';
  s.onload = () => { pageLoaded = true; window.__engineWorkerHandle({ t: 'hello' }); };
  s.onerror = () => toApp({ t: 'log', text: 'cannot load engine-worker.js' });
  document.body.appendChild(s);
}

function useWorker() {
  try {
    worker = new Worker('engine-worker.js');
  } catch (e) {
    usePage(String(e));
    return;
  }
  worker.onmessage = (e) => fromEngine(e.data);
  worker.onerror = (e) => {
    if (!alive) usePage('worker error: ' + (e.message || 'load failed'));
    else toApp({ t: 'log', text: 'worker error: ' + e.message });
  };
  worker.postMessage({ t: 'hello' });
  setTimeout(() => { if (!alive && mode === 'worker') usePage('worker did not answer'); }, 5000);
}

window.engineStart = (config) => toEngine({ t: 'start', config });
window.engineInput = (b64) => toEngine({ t: 'input', b64 });
window.engineNet = (frames) => toEngine({ t: 'net', frames });
window.engineControl = (cmd, arg) => toEngine({ t: 'control', cmd, arg });
window.enginePointer = (x, y, button, down) => toEngine({ t: 'pointer', x, y, button, down });
window.engineStatus = () => toEngine({ t: 'status' });
window.engineFbAck = () => toEngine({ t: 'fbAck' });
window.enginePause = () => toEngine({ t: 'pause' });
window.engineResume = () => toEngine({ t: 'resume' });
window.engineStop = () => toEngine({ t: 'stop' });

if (new URLSearchParams(location.search).get('mode') === 'page') usePage('requested');
else useWorker();
})();
