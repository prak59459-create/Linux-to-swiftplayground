// engine-worker.js
// Runs the WebAssembly build of the emulator. WebKit compiles WebAssembly with
// its JIT, and the emulator translates hot guest code into new WebAssembly
// modules at run time (jit_install), so guest code runs as native code.
//
// Normally this runs in a Web Worker. If workers are unavailable it is loaded
// into the page itself (engine-main.js decides).
//
// Files (disks, kernels, NVRAM) are read and written with synchronous
// requests to fs/... URLs that the app serves.
'use strict';

(function () {
const inWorker = typeof WorkerGlobalScope !== 'undefined' && self instanceof WorkerGlobalScope;
const BASE = self.location.href.replace(/[^/]*$/, '');

let ex = null, mem = null, table = null;
let running = false, paused = false, timer = 0, scheduled = false;
let consoleBuf = [], consoleLen = 0;
let netOut = [];
let jitBlocks = 0, jitBytes = 0, tableFree = 0, tableNext = 0;
let lastStats = 0;
let display = null;     // { w, h, shadow: Uint32Array, busy, interval, timer, sent }
let bodyMode = 'post';  // how writes reach the app: 'post' (binary body) or 'query'

function post(m) {
  if (inWorker) self.postMessage(m); else self.__engineToPage(m);
}

function log(text) { post({ t: 'log', text }); }

function b64encode(bytes) {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) {
    s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  }
  return btoa(s);
}

function b64decode(str) {
  const s = atob(str);
  const out = new Uint8Array(s.length);
  for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i);
  return out;
}

// ---------------------------------------------------------------- app requests

function url(op, params) {
  return BASE + 'fs/' + op + '?' + new URLSearchParams(params).toString();
}

/// Synchronous request; returns { text } or { bytes }, or null on failure.
function request(method, op, params, body, binary) {
  const x = new XMLHttpRequest();
  x.open(method, url(op, params), false);
  if (binary) {
    if (inWorker) x.responseType = 'arraybuffer';
    else x.overrideMimeType('text/plain; charset=x-user-defined');
  }
  try {
    x.send(body === undefined ? null : body);
  } catch (e) {
    return null;
  }
  if (x.status !== 200) return null;
  if (!binary) return { text: x.responseText };
  if (inWorker) return { bytes: new Uint8Array(x.response) };
  const t = x.responseText;
  const b = new Uint8Array(t.length);
  for (let i = 0; i < t.length; i++) b[i] = t.charCodeAt(i) & 0xFF;
  return { bytes: b };
}

function requestJSON(op, params, body) {
  const r = request(body === undefined ? 'GET' : 'POST', op, params, body);
  if (!r) return null;
  try { return JSON.parse(r.text); } catch (e) { return null; }
}

/// Check that the app answers synchronous requests and receives request bodies.
function probe() {
  const r = requestJSON('ping', {});
  if (!r || !r.ok) return false;
  const sample = new Uint8Array([1, 2, 3, 250, 251, 252, 0, 7]);
  const e = requestJSON('echo', {}, sample);
  bodyMode = (e && e.n === sample.length && e.sum === 766) ? 'post' : 'query';
  return true;
}

// ---------------------------------------------------------------- WASI

const E = { SUCCESS: 0, BADF: 8, EXIST: 20, INVAL: 28, IO: 29, NOENT: 44, NOSYS: 52 };
const fds = new Map();   // fd -> { h, pos, size }
let nextFD = 4;

const u8 = () => new Uint8Array(mem.buffer);
let dvCache = null;
// One DataView for the memory (a new one is made only after the memory grew).
const dv = () => (dvCache && dvCache.buffer === mem.buffer) ? dvCache : (dvCache = new DataView(mem.buffer));
const str = (p, n) => new TextDecoder().decode(new Uint8Array(mem.buffer, p, n));

function iovs(ptr, count) {
  const d = dv();
  const out = [];
  for (let i = 0; i < count; i++) {
    out.push([d.getUint32(ptr + 8 * i, true), d.getUint32(ptr + 8 * i + 4, true)]);
  }
  return out;
}

function gather(ptr, count) {
  const list = iovs(ptr, count);
  let total = 0;
  for (const [, n] of list) total += n;
  const out = new Uint8Array(total);
  let o = 0;
  const m = u8();
  for (const [p, n] of list) { out.set(m.subarray(p, p + n), o); o += n; }
  return out;
}

// Read cache: small reads are served from 256 KB chunks fetched once, which
// saves most round trips to the app (it is the only writer of these files).
const CHUNK = 256 * 1024;
const MAX_CHUNKS = 64;
const chunks = new Map();   // "h:index" -> Uint8Array (insertion order = age)

function chunk(f, index) {
  const key = f.h + ':' + index;
  let c = chunks.get(key);
  if (c) {
    chunks.delete(key);
    chunks.set(key, c);
    return c;
  }
  const start = index * CHUNK;
  const len = Math.min(CHUNK, f.size - start);
  if (len <= 0) return new Uint8Array(0);
  const r = request('GET', 'read', { h: f.h, off: start, len }, undefined, true);
  if (!r) return null;
  c = r.bytes;
  chunks.set(key, c);
  if (chunks.size > MAX_CHUNKS) chunks.delete(chunks.keys().next().value);
  return c;
}

function dropChunks(f, offset, length) {
  const first = Math.floor(offset / CHUNK), last = Math.floor((offset + Math.max(length, 1) - 1) / CHUNK);
  for (let i = first; i <= last; i++) chunks.delete(f.h + ':' + i);
}

function readInto(f, offset, ptr, count) {
  const list = iovs(ptr, count);
  let total = 0;
  for (const [, n] of list) total += n;
  const want = Math.max(0, Math.min(total, f.size - offset));
  if (want === 0) return 0;
  let data;
  if (want <= 65536) {
    data = new Uint8Array(want);
    let o = 0;
    while (o < want) {
      const pos = offset + o;
      const c = chunk(f, Math.floor(pos / CHUNK));
      if (!c) return -1;
      const at = pos % CHUNK;
      const k = Math.min(want - o, c.length - at);
      if (k <= 0) break;
      data.set(c.subarray(at, at + k), o);
      o += k;
    }
    data = data.subarray(0, o);
  } else {
    const r = request('GET', 'read', { h: f.h, off: offset, len: want }, undefined, true);
    if (!r) return -1;
    data = r.bytes;
  }
  const m = u8();
  let o = 0;
  for (const [p, n] of list) {
    if (o >= data.length) break;
    const k = Math.min(n, data.length - o);
    m.set(data.subarray(o, o + k), p);
    o += k;
  }
  return data.length;
}

function writeFrom(f, offset, data) {
  dropChunks(f, offset, data.length);
  let done = 0;
  if (bodyMode === 'post') {
    const r = requestJSON('write', { h: f.h, off: offset }, data);
    if (!r) return -1;
    done = r.n;
  } else {
    const CH = 49152;
    for (let o = 0; o < data.length; o += CH) {
      const part = data.subarray(o, Math.min(data.length, o + CH));
      const r = requestJSON('write', { h: f.h, off: offset + o, b64: b64encode(part) });
      if (!r) return -1;
      done += r.n;
    }
  }
  if (offset + done > f.size) f.size = offset + done;
  return done;
}

function filestat(ptr, size, type) {
  const d = dv();
  for (let i = 0; i < 64; i += 8) d.setBigUint64(ptr + i, 0n, true);
  d.setUint8(ptr + 16, type);
  d.setBigUint64(ptr + 24, 1n, true);
  d.setBigUint64(ptr + 32, BigInt(size), true);
}

const wasi = {
  args_sizes_get(a, b) { const d = dv(); d.setUint32(a, 0, true); d.setUint32(b, 0, true); return E.SUCCESS; },
  args_get() { return E.SUCCESS; },
  environ_sizes_get(a, b) { const d = dv(); d.setUint32(a, 0, true); d.setUint32(b, 0, true); return E.SUCCESS; },
  environ_get() { return E.SUCCESS; },
  clock_res_get(id, p) { dv().setBigUint64(p, 1000n, true); return E.SUCCESS; },
  clock_time_get(id, precision, p) {
    // Called very often (the emulator's clock): no BigInt.
    const ms = id === 0 ? performance.timeOrigin + performance.now() : performance.now();
    const ns = Math.round(ms * 1e6), hi = Math.floor(ns / 4294967296), d = dv();
    d.setUint32(p, ns - hi * 4294967296, true);
    d.setUint32(p + 4, hi, true);
    return E.SUCCESS;
  },
  fd_write(fd, ptr, count, nwritten) {
    const data = gather(ptr, count);
    if (fd === 1 || fd === 2) {
      log(new TextDecoder().decode(data));
    } else {
      const f = fds.get(fd);
      if (!f) return E.BADF;
      const n = writeFrom(f, f.pos, data);
      if (n < 0) return E.IO;
      f.pos += n;
    }
    dv().setUint32(nwritten, data.length, true);
    return E.SUCCESS;
  },
  fd_read(fd, ptr, count, nread) {
    const f = fds.get(fd);
    if (!f) { dv().setUint32(nread, 0, true); return fd === 0 ? E.SUCCESS : E.BADF; }
    const n = readInto(f, f.pos, ptr, count);
    if (n < 0) return E.IO;
    f.pos += n;
    dv().setUint32(nread, n, true);
    return E.SUCCESS;
  },
  fd_pread(fd, ptr, count, offset, nread) {
    const f = fds.get(fd);
    if (!f) return E.BADF;
    const n = readInto(f, Number(offset), ptr, count);
    if (n < 0) return E.IO;
    dv().setUint32(nread, n, true);
    return E.SUCCESS;
  },
  fd_pwrite(fd, ptr, count, offset, nwritten) {
    const f = fds.get(fd);
    if (!f) return E.BADF;
    const n = writeFrom(f, Number(offset), gather(ptr, count));
    if (n < 0) return E.IO;
    dv().setUint32(nwritten, n, true);
    return E.SUCCESS;
  },
  fd_seek(fd, offset, whence, newOffset) {
    const f = fds.get(fd);
    if (!f) return E.BADF;
    const o = Number(offset);
    if (whence === 0) f.pos = o; else if (whence === 1) f.pos += o; else f.pos = f.size + o;
    dv().setBigUint64(newOffset, BigInt(f.pos), true);
    return E.SUCCESS;
  },
  fd_tell(fd, p) {
    const f = fds.get(fd);
    if (!f) return E.BADF;
    dv().setBigUint64(p, BigInt(f.pos), true);
    return E.SUCCESS;
  },
  fd_close(fd) {
    const f = fds.get(fd);
    if (f) { dropChunks(f, 0, f.size); request('GET', 'close', { h: f.h }); fds.delete(fd); }
    return E.SUCCESS;
  },
  fd_sync(fd) {
    const f = fds.get(fd);
    if (f) request('GET', 'sync', { h: f.h });
    return E.SUCCESS;
  },
  fd_datasync(fd) { return wasi.fd_sync(fd); },
  fd_advise() { return E.SUCCESS; },
  fd_allocate() { return E.SUCCESS; },
  fd_fdstat_get(fd, p) {
    const d = dv();
    let type;
    if (fd <= 2) type = 2; else if (fd === 3) type = 3; else if (fds.has(fd)) type = 4; else return E.BADF;
    d.setUint8(p, type);
    d.setUint16(p + 2, 0, true);
    d.setBigUint64(p + 8, 0xFFFFFFFFn, true);
    d.setBigUint64(p + 16, 0xFFFFFFFFn, true);
    return E.SUCCESS;
  },
  fd_fdstat_set_flags() { return E.SUCCESS; },
  fd_fdstat_set_rights() { return E.SUCCESS; },
  fd_filestat_get(fd, p) {
    if (fd === 3) { filestat(p, 0, 3); return E.SUCCESS; }
    const f = fds.get(fd);
    if (!f) { if (fd <= 2) { filestat(p, 0, 2); return E.SUCCESS; } return E.BADF; }
    filestat(p, f.size, 4);
    return E.SUCCESS;
  },
  fd_filestat_set_size(fd, size) {
    const f = fds.get(fd);
    if (!f) return E.BADF;
    if (!request('GET', 'truncate', { h: f.h, size: Number(size) })) return E.IO;
    dropChunks(f, 0, Math.max(f.size, Number(size)));
    f.size = Number(size);
    return E.SUCCESS;
  },
  fd_filestat_set_times() { return E.SUCCESS; },
  fd_prestat_get(fd, p) {
    if (fd !== 3) return E.BADF;
    const d = dv();
    d.setUint8(p, 0);
    d.setUint32(p + 4, 1, true);
    return E.SUCCESS;
  },
  fd_prestat_dir_name(fd, p, n) {
    if (fd !== 3) return E.BADF;
    u8()[p] = 0x2F;
    return E.SUCCESS;
  },
  fd_readdir() { return E.NOSYS; },
  fd_renumber() { return E.NOSYS; },
  path_open(dirfd, dirflags, p, n, oflags, rightsBase, rightsInh, fdflags, fdOut) {
    const path = str(p, n);
    const write = (BigInt(rightsBase) & 64n) !== 0n;
    const r = requestJSON('open', {
      path, write: write ? 1 : 0, create: (oflags & 1) ? 1 : 0, excl: (oflags & 4) ? 1 : 0,
      trunc: (oflags & 8) ? 1 : 0,
    });
    if (!r) return E.NOENT;
    if (r.error) return r.error;
    const fd = nextFD++;
    fds.set(fd, { h: r.h, pos: 0, size: r.size });
    dv().setUint32(fdOut, fd, true);
    return E.SUCCESS;
  },
  path_filestat_get(dirfd, flags, p, n, out) {
    const r = requestJSON('stat', { path: str(p, n) });
    if (!r || r.error) return E.NOENT;
    filestat(out, r.size, r.dir ? 3 : 4);
    return E.SUCCESS;
  },
  path_create_directory() { return E.EXIST; },
  path_filestat_set_times() { return E.SUCCESS; },
  path_link() { return E.NOSYS; },
  path_readlink() { return E.INVAL; },
  path_remove_directory() { return E.NOSYS; },
  path_rename(fd1, p1, n1, fd2, p2, n2) {
    const r = requestJSON('rename', { from: str(p1, n1), to: str(p2, n2) });
    return r && r.ok ? E.SUCCESS : E.IO;
  },
  path_symlink() { return E.NOSYS; },
  path_unlink_file(fd, p, n) {
    const r = requestJSON('unlink', { path: str(p, n) });
    return r && r.ok ? E.SUCCESS : E.NOENT;
  },
  poll_oneoff() { return E.NOSYS; },
  proc_exit(code) { throw new Error('exit ' + code); },
  proc_raise() { return E.NOSYS; },
  sched_yield() { return E.SUCCESS; },
  random_get(p, n) {
    const tmp = new Uint8Array(Math.min(n, 65536));
    for (let o = 0; o < n; o += tmp.length) {
      const k = Math.min(tmp.length, n - o);
      crypto.getRandomValues(tmp.subarray(0, k));
      u8().set(tmp.subarray(0, k), p + o);
    }
    return E.SUCCESS;
  },
  sock_accept() { return E.NOSYS; },
  sock_recv() { return E.NOSYS; },
  sock_send() { return E.NOSYS; },
  sock_shutdown() { return E.NOSYS; },
};

// ---------------------------------------------------------------- engine imports

function flushOutput() {
  if (consoleLen > 0) {
    const all = new Uint8Array(consoleLen);
    let o = 0;
    for (const c of consoleBuf) { all.set(c, o); o += c.length; }
    consoleBuf = [];
    consoleLen = 0;
    post({ t: 'console', b64: b64encode(all) });
  }
  if (netOut.length > 0) {
    post({ t: 'net', frames: netOut });
    netOut = [];
  }
}

const env = {
  host_console(p, n) {
    consoleBuf.push(new Uint8Array(mem.buffer, p, n).slice());
    consoleLen += n;
    if (consoleLen > 65536) flushOutput();
  },
  host_log(p, n) { log(str(p, n)); },
  host_event(p, n) {
    try { post({ t: 'event', event: JSON.parse(str(p, n)) }); } catch (e) { /* ignore */ }
  },
  host_net_tx(p, n) {
    netOut.push(b64encode(new Uint8Array(mem.buffer, p, n)));
    if (netOut.length >= 64) flushOutput();
  },
  jit_install_async(p, n, count, token) {
    // Compile in the background; the emulator keeps interpreting meanwhile.
    const bytes = new Uint8Array(mem.buffer, p, n).slice();
    WebAssembly.compile(bytes).then((m) => {
      const inst = new WebAssembly.Instance(m, { env: { memory: mem, table, jit_tlb: ex.jit_tlb, jit_step: ex.jit_step, jit_fp: ex.jit_fp } });
      if (tableFree < count) {
        const grow = Math.max(1024, count);
        tableNext = table.grow(grow);
        tableFree = grow;
      }
      const base = tableNext;
      for (let i = 0; i < count; i++) table.set(base + i, inst.exports['f' + i]);
      tableNext += count;
      tableFree -= count;
      jitBlocks += count;
      jitBytes += n;
      ex.engine_jit_done(token, base);
    }, (e) => {
      log('jit: ' + e);
      ex.engine_jit_done(token, 0);
    });
    return 1;
  },
  jit_install(p, n, count) {
    try {
      const m = new WebAssembly.Module(new Uint8Array(mem.buffer, p, n).slice());
      const inst = new WebAssembly.Instance(m, { env: { memory: mem, table, jit_tlb: ex.jit_tlb, jit_step: ex.jit_step, jit_fp: ex.jit_fp } });
      if (tableFree < count) {
        const grow = Math.max(1024, count);
        tableNext = table.grow(grow);
        tableFree = grow;
      }
      const base = tableNext;
      for (let i = 0; i < count; i++) table.set(base + i, inst.exports['f' + i]);
      tableNext += count;
      tableFree -= count;
      jitBlocks += count;
      jitBytes += n;
      return base;
    } catch (e) {
      log('jit: ' + e);
      return 0;
    }
  },

};

function withBytes(bytes, fn) {
  const p = ex.engine_alloc(bytes.length) >>> 0;
  u8().set(bytes, p);
  fn(p, bytes.length);
  ex.engine_free(p);
}

// ---------------------------------------------------------------- run loop

const yieldChannel = new MessageChannel();
yieldChannel.port1.onmessage = () => { scheduled = false; loop(); };

function schedule(delay) {
  if (!running || paused) return;
  if (timer) { clearTimeout(timer); timer = 0; }
  if (delay > 0) {
    timer = setTimeout(() => { timer = 0; loop(); }, delay);
  } else if (!scheduled) {
    scheduled = true;
    yieldChannel.port2.postMessage(0);
  }
}

/// Input arrived: run now instead of waiting for the idle timer.
function wake() {
  if (timer) { clearTimeout(timer); timer = 0; schedule(0); }
}

function stopped(reason) {
  running = false;
  if (timer) { clearTimeout(timer); timer = 0; }
  flushOutput();
  if (reason) log(reason);
  post({ t: 'off' });
}

function loop() {
  if (!running || paused) return;
  const t0 = performance.now();
  for (;;) {
    let r;
    try {
      r = ex.engine_run(1000000);
    } catch (e) {
      stopped('engine stopped: ' + e + '\n' + (e.stack || ''));
      return;
    }
    const now = performance.now();
    if (now - lastStats > 1000) {
      lastStats = now;
      post({ t: 'stats', mips: ex.engine_mips(), blocks: jitBlocks, kb: Math.round(jitBytes / 1024), status: ex.engine_status() });
    }
    if (r < 0) { stopped(); return; }
    if (r > 0) { flushOutput(); schedule(r); return; }
    if (now - t0 > 12) { flushOutput(); schedule(0); return; }
  }
}

// ---------------------------------------------------------------- display

function displayTick() {
  const d = display;
  d.timer = 0;
  if (!running) return;
  if (d.busy || paused) { scheduleDisplay(); return; }
  const p = ex.engine_fb() >>> 0;
  if (!p) { scheduleDisplay(); return; }
  const w = d.w, h = d.h;
  const fb = new Uint32Array(mem.buffer, p, w * h);
  const sh = d.shadow;
  let y0 = -1, y1 = -1;
  for (let y = 0; y < h; y++) {
    const o = y * w;
    for (let x = 0; x < w; x++) {
      if (fb[o + x] !== sh[o + x]) {
        if (y0 < 0) y0 = y;
        y1 = y;
        break;
      }
    }
  }
  if (y0 < 0) { scheduleDisplay(); return; }
  sh.set(fb.subarray(y0 * w, (y1 + 1) * w), y0 * w);
  const rows = new Uint8Array(sh.buffer, y0 * w * 4, (y1 - y0 + 1) * w * 4).slice();
  d.busy = true;
  const send = (bytes, z) => {
    post({ t: 'fb', y: y0, rows: y1 - y0 + 1, z, b64: b64encode(bytes) });
    d.sent += bytes.length;
  };
  if (typeof CompressionStream !== 'undefined') {
    new Response(new Blob([rows]).stream().pipeThrough(new CompressionStream('deflate-raw')))
      .arrayBuffer()
      .then((buf) => send(new Uint8Array(buf), true))
      .catch(() => send(rows, false));
  } else {
    send(rows, false);
  }
  scheduleDisplay();
}

function scheduleDisplay() {
  if (display && !display.timer && running) display.timer = setTimeout(displayTick, display.interval);
}

// ---------------------------------------------------------------- start

async function start(config) {
  if (typeof WebAssembly === 'undefined') {
    post({ t: 'nowasm' });
    return;
  }
  try {
    const res = await fetch(BASE + (config.wasm || 'engine.wasm'));
    if (!res.ok) throw new Error('engine.wasm: HTTP ' + res.status);
    const bytes = await res.arrayBuffer();
    const module = await WebAssembly.compile(bytes);
    // Pointers arrive as signed 32-bit numbers: above 2 GB (a large guest
    // memory) they would be negative. Pass every number on as unsigned.
    const unsigned = (o) => {
      const r = {};
      for (const k of Object.keys(o)) {
        const f = o[k];
        r[k] = (...a) => f(...a.map((x) => (typeof x === 'number' ? x >>> 0 : x)));
      }
      return r;
    };
    const instance = await WebAssembly.instantiate(module, { env: unsigned(env), wasi_snapshot_preview1: unsigned(wasi) });
    ex = instance.exports;
    mem = ex.memory;
    table = ex.__indirect_function_table;
    ex._initialize();
    const json = new TextEncoder().encode(JSON.stringify(Object.assign({ jitAsync: true }, config)));
    let rc = -1;
    withBytes(json, (p, n) => { rc = ex.engine_init(p, n); });
    if (rc !== 0) { stopped('engine_init failed (' + rc + ')'); return; }
    if (config.display) {
      const [w, h] = config.display;
      display = { w, h, shadow: new Uint32Array(w * h), busy: false, timer: 0, interval: 50, sent: 0 };
    }
    running = true;
    post({ t: 'running', mode: inWorker ? 'worker' : 'page', body: bodyMode });
    schedule(0);
    scheduleDisplay();
  } catch (e) {
    stopped('start failed: ' + e + '\n' + (e.stack || ''));
  }
}

function handle(m) {
  switch (m.t) {
    case 'hello':
      post({ t: 'hello', ok: probe() });
      break;
    case 'start':
      start(m.config);
      break;
    case 'input':
      if (ex && running) { withBytes(b64decode(m.b64), (p, n) => ex.engine_input(p, n)); wake(); }
      break;
    case 'net':
      if (ex && running) {
        for (const f of m.frames) withBytes(b64decode(f), (p, n) => ex.engine_net_rx(p, n));
        wake();
      }
      break;
    case 'control':
      if (ex && running) { ex.engine_control(m.cmd, m.arg | 0); wake(); }
      break;
    case 'pointer':
      if (ex && running) {
        ex.engine_pointer(m.x, m.y);
        if (m.button !== undefined && m.button !== null) ex.engine_control(m.down ? 7 : 8, m.button);
        wake();
      }
      break;
    case 'status':
      post({ t: 'status', value: ex ? ex.engine_status() : 0 });
      break;
    case 'fbAck':
      if (display) {
        display.busy = false;
        // Spend at most ~6 MB/s on screen updates.
        display.interval = Math.max(50, Math.min(500, display.sent / 6000));
        display.sent = 0;
      }
      break;
    case 'pause':
      paused = true;
      if (timer) { clearTimeout(timer); timer = 0; }
      post({ t: 'paused' });
      break;
    case 'resume':
      if (paused) { paused = false; post({ t: 'resumed' }); schedule(0); }
      break;
    case 'stop':
      if (ex && running) { paused = false; ex.engine_control(2, 0); schedule(0); } else stopped();
      break;
  }
}

if (inWorker) {
  self.onmessage = (e) => handle(e.data);
} else {
  self.__engineWorkerHandle = handle;
}
})();
