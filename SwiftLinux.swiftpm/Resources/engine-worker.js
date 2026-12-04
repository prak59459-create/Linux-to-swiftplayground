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
//
// Several CPUs: on a cross-origin isolated page the engine's memory is a
// shared WebAssembly memory and every further hart runs on its own worker
// (started by the page, role "secondary"), all instances of the same module.
// Only one worker at a time runs the emulator's Swift code: a lock in the
// shared memory (the GIL, see WorkerSMP in JIT.swift) that the translated
// code releases while it runs, so guest code runs on all harts in parallel.
'use strict';

(function () {
const inWorker = typeof WorkerGlobalScope !== 'undefined' && self instanceof WorkerGlobalScope;
const BASE = self.location.href.replace(/[^/]*$/, '');

let ex = null, mem = null, table = null;
let running = false, paused = false, timer = 0, scheduled = false;
let consoleBuf = [], consoleLen = 0;
let netOut = [];
let jitBlocks = 0, jitBytes = 0, tableFree = 0, tableNext = 0;
const freeSlots = [];   // [base, count] of table ranges whose modules were freed (jit_free)
const moduleBytes = new Map();  // base -> module size, for the statistics
const moduleInstances = new Map();  // base -> instance (until jit_free)
let liveBlocks = 0, liveBytes = 0, jitFreed = 0;
// Freed modules stay in memory (with their machine code) until the browser's
// garbage collector frees them, which can take a long time: their bytes are
// counted until then (jit_garbage), and the emulator stops compiling while
// there are too many (so the memory used for translated code stays bounded).
let garbageBytes = 0;
const collected = typeof FinalizationRegistry === 'function'
  ? new FinalizationRegistry((n) => { garbageBytes -= n; }) : null;

// The browser collects garbage only after allocating about as much memory as
// a worker's heap holds, and that includes the engine's memory: with a large
// guest memory, gigabytes, which the process may not have to spare. So the
// workers have it collect now and then: moving an ArrayBuffer to a new
// ArrayBuffer object counts as allocating its size, and costs no memory (the
// buffer is never touched). They do so while dropped modules wait to be
// freed (every 2 s at most), or every 10 s (other garbage).
let gcBuf = null, gcBroken = false, gcAsked = 0, gcSeen = 0, gcCanary = false;
const gcWatch = typeof FinalizationRegistry === 'function'
  ? new FinalizationRegistry(() => { gcSeen = performance.now(); gcCanary = false; }) : null;
function nudgeGC(now) {
  if (!gcWatch || gcBroken || now - gcAsked < 50) return;
  if (now - gcSeen < (garbageBytes >= (1 << 20) ? 2000 : 10000)) return;
  gcAsked = now;
  try {
    if (!gcCanary) { gcWatch.register({}, 0); gcCanary = true; }   // (collected: the collector ran)
    if (!gcBuf) gcBuf = new ArrayBuffer(64 << 20);
    for (let i = 0; i < 8; i++) {
      gcBuf = typeof gcBuf.transfer === 'function' ? gcBuf.transfer() : structuredClone(gcBuf, { transfer: [gcBuf] });
    }
  } catch (e) {
    gcBroken = true;
    gcBuf = null;
  }
}
let lastStats = 0;
let display = null;     // { w, h, shadow: Uint32Array, busy, interval, timer, sent }
let bodyMode = 'post';  // how writes reach the app: 'post' (binary body) or 'query'

// Several workers (see above).
let multi = false;      // the GIL is in use
let hartId = 0;         // the hart this worker runs (0: the boot hart, this worker drives the machine)
let I32 = null;         // the shared memory as Int32Array
let F64 = null;         // the shared memory as Float64Array (the clock)
let gil = 0;            // index of the lock word in I32 (+1: the hart holding it)
let wakeAt = 0;         // index of this worker's wake counter in I32
let clockAt = 0;        // index in F64 of the last time handed out (one clock for all harts)
let clockLock = 0;      // index in I32 of its lock
let jitW = null;        // the dispatcher's exports: w_tlb, w_step, w_fp take the GIL
let jitD = null;        // the dispatcher's exports (tlb_slow)
let lastSeen = 0;       // wake counter before the last run
let compiling = 0;      // modules being compiled in the background
const STACK = 2 << 20;  // the Swift stack of each further hart

// The GIL is a ticket lock (the same one as in the dispatcher module, see
// WorkerSMP in JIT.swift): words [gil] next ticket, [gil + 4] ticket being
// served, [gil + 5] workers sleeping on it. Workers get it in the order they
// asked for it, so none can be kept out by the others taking it again and
// again. Every sleep has a time limit: nothing waits forever, even if a
// wake-up got lost.
const SERVING = 4, SLEEPERS = 5;
let lockWarned = 0;

/// Take the GIL (spin a little, then sleep until it is this worker's turn).
function lock() {
  if (!multi) return;
  const t = Atomics.add(I32, gil, 1);
  if (Atomics.load(I32, gil + SERVING) !== t) waitTurn(t);
  Atomics.store(I32, gil + 1, hartId);
}

function waitTurn(t) {
  const at = gil + SERVING;
  for (let i = 0; i < 20000; i++) if (Atomics.load(I32, at) === t) return;
  const t0 = performance.now();
  for (;;) {
    const s = Atomics.load(I32, at);
    if (s === t) return;
    Atomics.add(I32, gil + SLEEPERS, 1);
    Atomics.wait(I32, at, s, 2);
    Atomics.sub(I32, gil + SLEEPERS, 1);
    const waited = performance.now() - t0;
    if (waited > 10000 && performance.now() - lockWarned > 10000) {
      lockWarned = performance.now();
      log('multi-core: hart ' + hartId + ' has waited ' + Math.round(waited / 1000) + ' s for the lock (held by hart ' + I32[gil + 1] + ')');
    }
  }
}

function unlock() {
  if (!multi) return;
  Atomics.add(I32, gil + SERVING, 1);
  if (Atomics.load(I32, gil + SLEEPERS) !== 0) Atomics.notify(I32, gil + SERVING);
}

/// Whether other workers are waiting for the GIL (call holding it).
function contended() {
  return ((Atomics.load(I32, gil) - Atomics.load(I32, gil + SERVING)) | 0) > 1;
}

/// Run fn holding the GIL.
function locked(fn) {
  lock();
  try { return fn(); } finally { unlock(); }
}

function wakeHart(h) {
  const i = gil + 16 * (h + 1);
  Atomics.add(I32, i, 1);
  Atomics.notify(I32, i);
}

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
let nextFD = 4;   // (each worker numbers its files apart: see startSecondary)

const u8 = () => new Uint8Array(mem.buffer);
let dvCache = null;
// One DataView for the memory (a new one is made only after the memory grew).
const dv = () => (dvCache && dvCache.buffer === mem.buffer) ? dvCache : (dvCache = new DataView(mem.buffer));
const str = (p, n) => new TextDecoder().decode(new Uint8Array(mem.buffer, p, n).slice());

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

// The clock of the emulator (host_clock) and of translated code (the
// dispatcher's time, for rdtime): nanoseconds since clockOrigin (ms since
// 1970: the boot hart's worker's time origin), a plain number that never goes
// back (exact for months, then to a few ns). The guest reads it all the time,
// so it makes no garbage (no BigInt): garbage of a worker is freed late (see
// unsigned). With several workers all harts see one clock (the workers'
// clocks may differ a little): the last time handed out is in the shared
// memory, under a small lock (translated code reads it without the GIL, and
// 8-byte stores may tear).
let clockOrigin = performance.timeOrigin;
let clockOffset = 0;    // performance.timeOrigin - clockOrigin
let lastNs = 0;
function nowNs() {
  let ns = Math.round((clockOffset + performance.now()) * 1e6);
  if (!multi) {
    if (ns < lastNs) return lastNs;
    lastNs = ns;
    return ns;
  }
  // The lock is held for a moment only. If it stays taken (its worker was
  // stopped holding it), take it anyway: nothing waits for good.
  for (let i = 0; i < 20000; i++) {
    if (Atomics.compareExchange(I32, clockLock, 0, 1) === 0) break;
    if (i === 19999) Atomics.store(I32, clockLock, 1);
  }
  const last = F64[clockAt];
  if (ns <= last) ns = last;
  else F64[clockAt] = ns;
  Atomics.store(I32, clockLock, 0);
  if (ns < lastNs) ns = lastNs;
  lastNs = ns;
  return ns;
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
    // (Seldom: the emulator reads host_clock.) Clock 0 is the time of day.
    const ns = id === 0 ? (performance.timeOrigin + performance.now()) * 1e6 : nowNs();
    dv().setBigUint64(p, BigInt(Math.round(ns)), true);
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
    // Compile in the background; the emulator keeps interpreting meanwhile
    // (and returns to the event loop sooner, where the module arrives).
    const bytes = new Uint8Array(mem.buffer, p, n).slice();
    compiling++;
    WebAssembly.compile(bytes).then((m) => {
      compiling--;
      let base = 0;
      try { base = installModule(m, n, count); } catch (e) { log('jit: ' + e); }
      locked(() => ex.engine_jit_done(token, base));
    }, (e) => {
      compiling--;
      log('jit: ' + e);
      locked(() => ex.engine_jit_done(token, 0));
    });
    return 1;
  },
  jit_install(p, n, count) {
    try {
      return installModule(new WebAssembly.Module(new Uint8Array(mem.buffer, p, n).slice()), n, count);
    } catch (e) {
      log('jit: ' + e);
      return 0;
    }
  },
  jit_free(base, count) {
    // The emulator dropped a module of this worker's hart (its translation
    // cache is full, or the code changed): clear its table slots, so that
    // the browser can free the module and its compiled code, and reuse them.
    for (let i = 0; i < count; i++) table.set(base + i, null);
    freeSlots.push([base, count]);
    const n = moduleBytes.get(base) || 0, inst = moduleInstances.get(base);
    liveBlocks -= count;
    liveBytes -= n;
    moduleBytes.delete(base);
    moduleInstances.delete(base);
    if (collected && inst) { garbageBytes += n; collected.register(inst, n); }
    jitFreed++;
  },
  jit_garbage() { return Math.max(0, Math.round(garbageBytes / 1024)); },
  host_clock() { return nowNs(); },
  host_wake(h) { if (multi) wakeHart(h); },
  host_yield() {
    // Let the other workers run Swift code: those waiting for the GIL get it
    // first (they hold earlier tickets). With none waiting, pause a moment so
    // that harts in translated code can get there.
    if (!multi) return;
    const queued = contended();
    unlock();
    if (!queued) Atomics.wait(I32, wakeAt, Atomics.load(I32, wakeAt), 0.05);
    lock();
  },
};

/// Add the functions f0... of a compiled module to the function table;
/// returns the index of the first.
function installModule(m, n, count) {
  // Translated code runs without the GIL: with several workers it calls the
  // emulator through the dispatcher's wrappers, which take it (the
  // dispatcher is the first module and gets the plain exports).
  // Blocks also call the dispatcher's tlb_slow (the rest of their TLB lookups).
  const w = jitW || ex;
  const inst = new WebAssembly.Instance(m, { env: { memory: mem, table, jit_tlb: jitW ? w.w_tlb : ex.jit_tlb, jit_step: jitW ? w.w_step : ex.jit_step, jit_fp: jitW ? w.w_fp : ex.jit_fp, jit_tlbslow: jitD ? jitD.tlb_slow : undefined, jit_time: jitD ? jitD.time : undefined, host_clock: nowNs } });
  if (!jitD && inst.exports.tlb_slow) {
    jitD = inst.exports;
    if (multi) jitW = inst.exports;
  }
  const base = tableSlots(count);
  for (let i = 0; i < count; i++) table.set(base + i, inst.exports['f' + i]);
  moduleBytes.set(base, n);
  moduleInstances.set(base, inst);
  liveBlocks += count;
  liveBytes += n;
  jitBlocks += count;
  jitBytes += n;
  return base;
}

/// `count` consecutive free table slots: from a freed module, or new ones.
function tableSlots(count) {
  for (let i = 0; i < freeSlots.length; i++) {
    const r = freeSlots[i];
    if (r[1] < count) continue;
    const base = r[0];
    if (r[1] === count) { freeSlots[i] = freeSlots[freeSlots.length - 1]; freeSlots.pop(); } else { r[0] += count; r[1] -= count; }
    return base;
  }
  if (tableFree < count) {
    const grow = Math.max(1024, count);
    tableNext = table.grow(grow);
    tableFree = grow;
  }
  const base = tableNext;
  tableNext += count;
  tableFree -= count;
  return base;
}

function withBytes(bytes, fn) {
  lock();
  try {
    const p = ex.engine_alloc(bytes.length) >>> 0;
    u8().set(bytes, p);
    fn(p, bytes.length);
    ex.engine_free(p);
  } finally {
    unlock();
  }
}

// ---------------------------------------------------------------- run loop

const yieldChannel = new MessageChannel();
yieldChannel.port1.onmessage = () => { scheduled = false; if (hartId === 0) loop(); else hartLoop(); };

function schedule(delay) {
  if (!running || paused) return;
  if (timer) { clearTimeout(timer); timer = 0; }
  if (delay > 0 && multi) {
    idleWait(delay);
  } else if (delay > 0) {
    timer = setTimeout(() => { timer = 0; loop(); }, delay);
  } else if (!scheduled) {
    scheduled = true;
    yieldChannel.port2.postMessage(0);
  }
}

/// Several workers: the boot hart idles until the time is up or another
/// worker wakes it (host_wake: an interrupt, or disk requests of other harts).
/// It blocks for a few milliseconds at most (host_wake ends that at once) and
/// then lets the messages of the page in. Atomics.waitAsync is not used: in
/// WebKit workers its promise can resolve late or never (the timeout too),
/// which stopped the boot hart for good.
function idleWait(ms) {
  Atomics.wait(I32, wakeAt, lastSeen, Math.min(ms, 4));
  schedule(0);
}

/// Input arrived: run now instead of waiting for the idle timer.
function wake() {
  if (multi) { wakeHart(0); return; }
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
    if (multi) lastSeen = Atomics.load(I32, wakeAt);
    lock();
    try {
      r = ex.engine_run(1000000);
    } catch (e) {
      unlock();
      stopped('engine stopped: ' + e + '\n' + (e.stack || ''));
      return;
    }
    const now = performance.now();
    if (now - lastStats > 1000) {
      lastStats = now;
      const per = [];
      const locks = [];
      if (multi) {
        for (let k = 0, n = ex.engine_cpus(); k < n; k++) {
          per.push(ex.engine_hart_instructions(k));
          // Times the translated code of hart k took the GIL: all, after spinning, after sleeping.
          const at = gil + 16 * (k + 1);
          locks.push([I32[at + 1], I32[at + 2], I32[at + 3], I32[at + 4], I32[at + 5], I32[at + 6], I32[at + 7]]);
        }
      }
      post({ t: 'stats', mips: ex.engine_mips(), blocks: jitBlocks, kb: Math.round(jitBytes / 1024), status: ex.engine_status(), cpus: multi ? per.length : 1, harts: per, locks,
             live: [liveBlocks, Math.round(liveBytes / 1024), jitFreed, Math.round(garbageBytes / 1024), Math.round((now - gcSeen) / 1000)], memMB: Math.round(mem.buffer.byteLength / 1048576) });
    }
    unlock();
    if (r < 0) { stopped(); return; }
    if (r > 0) { flushOutput(); nudgeGC(now); schedule(r); return; }
    if (now - t0 > (compiling ? 1 : 12)) { flushOutput(); nudgeGC(now); schedule(0); return; }
  }
}

/// The run loop of a further hart (role "secondary").
function hartLoop() {
  if (!running) return;
  const t0 = performance.now();
  for (;;) {
    const seen = Atomics.load(I32, wakeAt);
    lock();
    let r;
    try {
      r = ex.engine_run_hart(hartId, 1000000);
    } catch (e) {
      unlock();
      running = false;
      log('hart ' + hartId + ' stopped: ' + e + '\n' + (e.stack || ''));
      return;
    }
    unlock();
    if (r < 0) { running = false; return; }
    // Nothing to do: sleep until woken (an interrupt, IPI or start) or the time is up.
    if (r > 0) Atomics.wait(I32, wakeAt, seen, Math.min(r, 20));
    // Return to the event loop now and then: compiled modules arrive there.
    const now = performance.now();
    if (now - t0 > (compiling ? 1 : 10)) { nudgeGC(now); schedule(0); return; }
  }
}

// ---------------------------------------------------------------- display

function displayTick() {
  const d = display;
  d.timer = 0;
  if (!running) return;
  // (An answer of the app that never came must not stop the screen for good.)
  if (d.busy && performance.now() - d.busySince > 3000) d.busy = false;
  if (d.busy || paused) { scheduleDisplay(); return; }
  const p = locked(() => ex.engine_fb()) >>> 0;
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
  // (No copy: the Blob, or b64encode, copies the rows before they change.)
  const rows = new Uint8Array(sh.buffer, y0 * w * 4, (y1 - y0 + 1) * w * 4);
  d.busy = true;
  d.busySince = performance.now();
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

// Pointers arrive as signed 32-bit numbers: above 2 GB (a large guest
// memory) they would be negative. Pass every number on as unsigned.
// The wrappers make no garbage (rest parameters would make two arrays per
// call): a worker's heap includes the engine's memory, so its garbage
// collector waits until about that much more was allocated, which with a
// large guest memory is gigabytes. Calls that make garbage in quantity must
// not run often in the workers.
function unsigned(o) {
  const u = (x) => (typeof x === 'number' ? x >>> 0 : x);
  const r = {};
  for (const k of Object.keys(o)) {
    const f = o[k];
    switch (f.length) {
      case 0: r[k] = () => f(); break;
      case 1: r[k] = (a) => f(u(a)); break;
      case 2: r[k] = (a, b) => f(u(a), u(b)); break;
      case 3: r[k] = (a, b, c) => f(u(a), u(b), u(c)); break;
      case 4: r[k] = (a, b, c, d) => f(u(a), u(b), u(c), u(d)); break;
      case 5: r[k] = (a, b, c, d, e) => f(u(a), u(b), u(c), u(d), u(e)); break;
      default: r[k] = (...a) => f(...a.map(u));
    }
  }
  return r;
}

function imports() {
  const e = unsigned(env);
  if (mem) e.memory = mem;
  return { env: e, wasi_snapshot_preview1: unsigned(wasi) };
}

/// The engine's memory import (env.memory): { at (offset of its flags
/// byte), flags, min, max }, or null when the module has its own memory.
function memoryImport(b) {
  const leb = (i) => { let r = 0, s = 0, c; do { c = b[i++]; r += (c & 0x7F) * 2 ** s; s += 7; } while (c & 0x80); return [r, i]; };
  let i = 8;
  while (i < b.length) {
    const id = b[i++];
    let n;
    [n, i] = leb(i);
    if (id === 2) {
      let j = i, count, len;
      [count, j] = leb(j);
      for (let k = 0; k < count; k++) {
        [len, j] = leb(j); const mod = String.fromCharCode(...b.subarray(j, j + len)); j += len;
        [len, j] = leb(j); const name = String.fromCharCode(...b.subarray(j, j + len)); j += len;
        const kind = b[j++];
        if (kind === 0) { [, j] = leb(j); continue; }
        if (kind === 3) { j += 2; continue; }
        if (kind === 1) { j++; const fl = b[j++]; [, j] = leb(j); if (fl & 1) [, j] = leb(j); continue; }
        if (kind !== 2) return null;
        const at = j, flags = b[j++];
        let min, max = 0;
        [min, j] = leb(j);
        if (flags & 1) [max, j] = leb(j);
        if (mod === 'env' && name === 'memory') return { at, flags, min, max };
      }
      return null;
    }
    i += n;
  }
  return null;
}

/// A shared memory as large as the browser reserves (all of it is reserved up front).
function sharedMemory(min) {
  for (const max of [65536, 49152, 32768, 24576, 16384, 12288, 8192]) {
    if (max < min) break;
    try {
      const m = new WebAssembly.Memory({ initial: min, maximum: max, shared: true });
      sharedMax.set(m, max);
      return m;
    } catch (e) { /* try less */ }
  }
  return null;
}
const sharedMax = new WeakMap();
/// Maximum size of a memory in 64 KB pages.
function memoryPages(m) { return sharedMax.get(m) || 65536; }

async function start(config) {
  if (typeof WebAssembly === 'undefined') {
    post({ t: 'nowasm' });
    return;
  }
  try {
    const wasmName = config.wasm || 'engine.wasm';
    const res = await fetch(BASE + wasmName);
    if (!res.ok) throw new Error('engine.wasm: HTTP ' + res.status);
    let bytes = new Uint8Array(await res.arrayBuffer());
    const want = Math.max(1, Math.min(7, (config.cpus | 0) || 1));
    const imp = memoryImport(bytes);
    let shared = false, why = '';
    if (imp && (imp.flags & 2)) {
      if (want > 1) {
        if (!inWorker) why = 'the engine runs in the page';
        else if (!self.crossOriginIsolated) why = 'the page is not cross-origin isolated';
        else if (typeof SharedArrayBuffer === 'undefined') why = 'no SharedArrayBuffer';
        else if (!(mem = sharedMemory(imp.min))) why = 'no shared memory';
        else shared = true;
      }
      if (!shared) {
        // One worker: the same engine with an ordinary memory.
        bytes = bytes.slice();
        bytes[imp.at] = imp.flags & ~2;
        mem = new WebAssembly.Memory({ initial: imp.min, maximum: imp.max || 65536 });
      }
    } else if (want > 1) {
      why = 'this engine has no shared memory';
    }
    if (why) log('multi-core: ' + why + ', running 1 CPU');
    if (shared) {
      // All of a shared memory is reserved up front: the browser may give
      // less than 4 GB. Keep the guest's RAM within it (with room for the
      // emulator's own data).
      const limitMB = Math.floor(memoryPages(mem) * 64 / 1024) - Math.ceil(imp.min * 64 / 1024) - 256;
      if ((config.memoryMB || 512) > limitMB) {
        log('multi-core: memory limited to ' + limitMB + ' MB (shared memory of ' + Math.floor(memoryPages(mem) / 16) + ' MB)');
        config = Object.assign({}, config, { memoryMB: limitMB });
      }
    }
    const module = await WebAssembly.compile(bytes);
    const instance = await WebAssembly.instantiate(module, imports());
    ex = instance.exports;
    if (!mem) mem = ex.memory;
    table = ex.__indirect_function_table;
    ex._initialize();
    const cfg = Object.assign({ jitAsync: true }, config, { sharedMemory: shared, cpus: shared ? want : 1 });
    const json = new TextEncoder().encode(JSON.stringify(cfg));
    let rc = -1;
    withBytes(json, (p, n) => { rc = ex.engine_init(p, n); });
    if (rc !== 0) { stopped('engine_init failed (' + rc + ')'); return; }
    const cpus = shared ? ex.engine_cpus() : 1;
    if (cpus > 1) {
      const ctl = ex.engine_smp_ctl() >>> 0;
      I32 = new Int32Array(mem.buffer);
      F64 = new Float64Array(mem.buffer);
      gil = ctl >>> 2;
      wakeAt = gil + 16;
      clockAt = (ctl + 8) / 8;
      clockLock = gil + 6;
      const harts = [];
      for (let k = 1; k < cpus; k++) {
        const top = (ex.engine_alloc(STACK) >>> 0) + STACK;
        harts.push({ hart: k, stack: top - (top % 16) });
      }
      multi = true;
      const m = { t: 'spawn', memory: mem, ctl, body: bodyMode, harts, wasm: wasmName, clock: clockOrigin };
      try {
        post(Object.assign({ module }, m));
      } catch (e) {
        post(m);   // (the module cannot be sent: each worker compiles it)
      }
      log('multi-core: ' + cpus + ' CPUs, one worker each');
    }
    if (config.display) {
      const [w, h] = config.display;
      display = { w, h, shadow: new Uint32Array(w * h), busy: false, busySince: 0, timer: 0, interval: 50, sent: 0 };
    }
    running = true;
    post({ t: 'running', mode: inWorker ? 'worker' : 'page', body: bodyMode, cpus });
    schedule(0);
    scheduleDisplay();
  } catch (e) {
    stopped('start failed: ' + e + '\n' + (e.stack || ''));
  }
}

/// Run hart m.hart on this worker (sent by the page for the boot hart's worker).
async function startSecondary(m) {
  try {
    hartId = m.hart;
    mem = m.memory;
    bodyMode = m.body;
    nextFD = 4 + hartId * 100000;
    let module = m.module;
    if (!(module instanceof WebAssembly.Module)) {
      const res = await fetch(BASE + m.wasm);
      module = await WebAssembly.compile(await res.arrayBuffer());
    }
    // The memory is initialised already (its start function only runs once).
    const instance = await WebAssembly.instantiate(module, imports());
    ex = instance.exports;
    table = ex.__indirect_function_table;
    ex.__stack_pointer.value = m.stack;
    I32 = new Int32Array(mem.buffer);
    F64 = new Float64Array(mem.buffer);
    gil = m.ctl >>> 2;
    wakeAt = gil + 16 * (hartId + 1);
    clockAt = (m.ctl + 8) / 8;
    clockLock = gil + 6;
    if (typeof m.clock === 'number') { clockOrigin = m.clock; clockOffset = performance.timeOrigin - clockOrigin; }
    multi = true;
    running = true;
    schedule(0);
  } catch (e) {
    log('hart ' + m.hart + ': start failed: ' + e + '\n' + (e.stack || ''));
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
    case 'secondary':
      startSecondary(m);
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
      if (ex && running) { locked(() => ex.engine_control(m.cmd, m.arg | 0)); wake(); }
      break;
    case 'pointer':
      if (ex && running) {
        locked(() => {
          ex.engine_pointer(m.x, m.y);
          if (m.button !== undefined && m.button !== null) ex.engine_control(m.down ? 7 : 8, m.button);
        });
        wake();
      }
      break;
    case 'status':
      post({ t: 'status', value: ex ? locked(() => ex.engine_status()) : 0 });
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
      if (multi) locked(() => ex.engine_set_paused(1));
      post({ t: 'paused' });
      break;
    case 'resume':
      if (paused) {
        paused = false;
        if (multi) locked(() => ex.engine_set_paused(0));
        post({ t: 'resumed' });
        schedule(0);
      }
      break;
    case 'stop':
      if (ex && running) {
        paused = false;
        locked(() => { if (multi) ex.engine_set_paused(0); ex.engine_control(2, 0); });
        schedule(0);
      } else stopped();
      break;
  }
}

if (inWorker) {
  self.onmessage = (e) => handle(e.data);
} else {
  self.__engineWorkerHandle = handle;
}
})();
