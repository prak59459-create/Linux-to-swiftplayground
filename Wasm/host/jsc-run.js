// jsc-run.js - run the WebAssembly engine under JavaScriptCore's shell (the
// engine family of WKWebView on iPad), for testing the JIT with JSC.
//   jsc Wasm/host/jsc-run.js -- <WasmEngine.wasm> '<json config>' [seconds] [input]
// Files are read whole with read(); writes are not supported (use a kernel +
// initramfs boot).
'use strict';

const [wasmPath, configJSON, secondsArg, inputArg] = arguments;
const limit = Number(secondsArg || 300);
const now = () => (typeof preciseTime === 'function' ? preciseTime() : Date.now() / 1000);
let jitD = null;   // the dispatcher's exports (tlb_slow)
let mem, table, ex;
let jitCount = 0, jitBytes = 0, tableFree = 0, tableNext = 0;
let line = '';
// The shell has no TextDecoder/TextEncoder.
const dec = {
  decode(bytes) {
    let s = '';
    for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    try { return decodeURIComponent(escape(s)); } catch (e) { return s; }
  },
};
const encode = (s) => {
  const t = unescape(encodeURIComponent(s));
  const b = new Uint8Array(t.length);
  for (let i = 0; i < t.length; i++) b[i] = t.charCodeAt(i);
  return b;
};

let markInst = 0, markJit = 0, markTime = 0;
function consoleOut(bytes) {
  line += dec.decode(bytes);
  let i;
  while ((i = line.indexOf('\n')) >= 0) {
    const text = line.slice(0, i).replace(/\r$/, '');
    print(text);
    line = line.slice(i + 1);
    if (/BENCH-START|^  [a-z0-9]+ +[0-9.]+ s/.test(text) && typeof ex !== 'undefined' && ex.engine_instructions) {
      // Instructions since the previous mark: per-run MIPS and the share run as translated code.
      const n = ex.engine_instructions(), j = ex.engine_jit_stat(1), t = now();
      if (markTime) printErr(`[run] ${((n - markInst) / 1e6).toFixed(1)} M instructions, ${((j - markJit) / Math.max(1, n - markInst) * 100).toFixed(1)}% translated, ${((n - markInst) / (t - markTime) / 1e6).toFixed(0)} MIPS`);
      markInst = n; markJit = j; markTime = t;
    }
  }
}

const u8 = () => new Uint8Array(mem.buffer);
let dvCache = null;
const dv = () => (dvCache && dvCache.buffer === mem.buffer) ? dvCache : (dvCache = new DataView(mem.buffer));
const str = (p, n) => dec.decode(new Uint8Array(mem.buffer, p, n));
const files = new Map();
let nextFD = 4;

function iovs(ptr, count) {
  const d = dv(), out = [];
  for (let i = 0; i < count; i++) out.push([d.getUint32(ptr + 8 * i, true), d.getUint32(ptr + 8 * i + 4, true)]);
  return out;
}
function readAt(f, off, ptr, count) {
  let o = off, total = 0;
  const m = u8();
  for (const [p, n] of iovs(ptr, count)) {
    const k = Math.max(0, Math.min(n, f.data.length - o));
    m.set(f.data.subarray(o, o + k), p);
    o += k; total += k;
    if (k < n) break;
  }
  return total;
}
function filestat(ptr, size, type) {
  const d = dv();
  for (let i = 0; i < 64; i += 8) d.setBigUint64(ptr + i, 0n, true);
  d.setUint8(ptr + 16, type);
  d.setBigUint64(ptr + 24, 1n, true);
  d.setBigUint64(ptr + 32, BigInt(size), true);
}

const wasi = {
  args_sizes_get(a, b) { dv().setUint32(a, 0, true); dv().setUint32(b, 0, true); return 0; },
  args_get() { return 0; },
  environ_sizes_get(a, b) { dv().setUint32(a, 0, true); dv().setUint32(b, 0, true); return 0; },
  environ_get() { return 0; },
  clock_res_get(id, p) { dv().setBigUint64(p, 1000n, true); return 0; },
  clock_time_get(id, prec, p) { const ns = Math.round(now() * 1e9), hi = Math.floor(ns / 4294967296), d = dv(); d.setUint32(p, ns - hi * 4294967296, true); d.setUint32(p + 4, hi, true); return 0; },
  fd_write(fd, ptr, count, nw) {
    let total = 0;
    for (const [p, n] of iovs(ptr, count)) { if (fd <= 2) printErr(str(p, n)); total += n; }
    dv().setUint32(nw, total, true);
    return fd <= 2 ? 0 : 8;
  },
  fd_read(fd, ptr, count, nr) {
    const f = files.get(fd);
    if (!f) { dv().setUint32(nr, 0, true); return fd === 0 ? 0 : 8; }
    const n = readAt(f, f.pos, ptr, count); f.pos += n;
    dv().setUint32(nr, n, true);
    return 0;
  },
  fd_pread(fd, ptr, count, off, nr) {
    const f = files.get(fd);
    if (!f) return 8;
    dv().setUint32(nr, readAt(f, Number(off), ptr, count), true);
    return 0;
  },
  fd_pwrite() { return 52; },
  fd_seek(fd, off, whence, np) {
    const f = files.get(fd);
    if (!f) return 8;
    const o = Number(off);
    f.pos = whence === 0 ? o : whence === 1 ? f.pos + o : f.data.length + o;
    dv().setBigUint64(np, BigInt(f.pos), true);
    return 0;
  },
  fd_tell(fd, p) { const f = files.get(fd); if (!f) return 8; dv().setBigUint64(p, BigInt(f.pos), true); return 0; },
  fd_close(fd) { files.delete(fd); return 0; },
  fd_sync() { return 0; },
  fd_fdstat_get(fd, p) {
    const type = fd <= 2 ? 2 : fd === 3 ? 3 : files.has(fd) ? 4 : -1;
    if (type < 0) return 8;
    const d = dv();
    d.setUint8(p, type); d.setUint16(p + 2, 0, true);
    d.setBigUint64(p + 8, 0xFFFFFFFFn, true); d.setBigUint64(p + 16, 0xFFFFFFFFn, true);
    return 0;
  },
  fd_fdstat_set_flags() { return 0; },
  fd_filestat_get(fd, p) {
    if (fd === 3) { filestat(p, 0, 3); return 0; }
    const f = files.get(fd);
    if (!f) { if (fd <= 2) { filestat(p, 0, 2); return 0; } return 8; }
    filestat(p, f.data.length, 4);
    return 0;
  },
  fd_filestat_set_size() { return 52; },
  fd_filestat_set_times() { return 0; },
  fd_prestat_get(fd, p) { if (fd !== 3) return 8; dv().setUint8(p, 0); dv().setUint32(p + 4, 1, true); return 0; },
  fd_prestat_dir_name(fd, p) { if (fd !== 3) return 8; u8()[p] = 0x2F; return 0; },
  fd_readdir() { return 52; },
  path_open(dirfd, df, p, n, oflags, rb, ri, ff, out) {
    const path = '/' + str(p, n);
    if ((BigInt(rb) & 64n) !== 0n) return 76;   // read only
    let data;
    try { data = new Uint8Array(read(path, 'binary')); } catch (e) { return 44; }
    const fd = nextFD++;
    files.set(fd, { data, pos: 0 });
    dv().setUint32(out, fd, true);
    return 0;
  },
  path_filestat_get(dfd, fl, p, n, out) {
    try { filestat(out, read('/' + str(p, n), 'binary').byteLength, 4); return 0; } catch (e) { return 44; }
  },
  path_create_directory() { return 52; },
  path_filestat_set_times() { return 0; },
  path_link() { return 52; }, path_readlink() { return 28; }, path_remove_directory() { return 52; },
  path_rename() { return 52; }, path_symlink() { return 52; }, path_unlink_file() { return 52; },
  poll_oneoff() { return 52; },
  proc_exit(c) { throw new Error('exit ' + c); },
  sched_yield() { return 0; },
  random_get(p, n) { const m = u8(); for (let i = 0; i < n; i++) m[p + i] = (Math.random() * 256) | 0; return 0; },
};

const env = {
  host_console(p, n) { consoleOut(new Uint8Array(mem.buffer, p, n).slice()); },
  host_log(p, n) { printErr('[engine] ' + str(p, n)); },
  host_event() {},
  host_net_tx() {},
  jit_install_async(p, n, count, token) {
    const bytes = new Uint8Array(mem.buffer, p, n).slice();
    WebAssembly.compile(bytes).then((m) => {
      const inst = new WebAssembly.Instance(m, { env: { memory: mem, table, jit_tlb: ex.jit_tlb, jit_step: ex.jit_step, jit_fp: ex.jit_fp, jit_tlbslow: jitD ? jitD.tlb_slow : undefined, jit_time: jitD ? jitD.time : undefined, host_clock: env.host_clock } }); if (!jitD && inst.exports.tlb_slow) jitD = inst.exports;
      if (tableFree < count) { const grow = Math.max(1024, count); tableNext = table.grow(grow); tableFree = grow; }
      const base = tableNext;
      for (let i = 0; i < count; i++) table.set(base + i, inst.exports['f' + i]);
      tableNext += count; tableFree -= count; jitCount += count; jitBytes += n;
      ex.engine_jit_done(token, base);
    }, (e) => { printErr('[jit] ' + e); ex.engine_jit_done(token, 0); });
    return 1;
  },
  jit_install(p, n, count) {
    try {
      const m = new WebAssembly.Module(new Uint8Array(mem.buffer, p, n).slice());
      const inst = new WebAssembly.Instance(m, { env: { memory: mem, table, jit_tlb: ex.jit_tlb, jit_step: ex.jit_step, jit_fp: ex.jit_fp, jit_tlbslow: jitD ? jitD.tlb_slow : undefined, jit_time: jitD ? jitD.time : undefined, host_clock: env.host_clock } }); if (!jitD && inst.exports.tlb_slow) jitD = inst.exports;
      if (tableFree < count) {
        const grow = Math.max(1024, count);
        tableNext = table.grow(grow);
        tableFree = grow;
      }
      const base = tableNext;
      for (let i = 0; i < count; i++) table.set(base + i, inst.exports['f' + i]);
      tableNext += count;
      tableFree -= count;
      jitCount += count;
      jitBytes += n;
      return base;
    } catch (e) {
      printErr('[jit] ' + e);
      return 0;
    }
  },

};

// The engine imports its memory (shared, for several workers): one worker
// gets an ordinary memory, the import changed to match (as engine-worker.js).
function engineModule(b) {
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
        const at = j, flags = b[j++];
        let min, max = 0;
        [min, j] = leb(j);
        if (flags & 1) [max, j] = leb(j);
        if (mod === 'env' && name === 'memory') {
          b[at] = flags & ~2;
          return { module: new WebAssembly.Module(b), memory: new WebAssembly.Memory({ initial: min, maximum: max || 65536 }) };
        }
      }
    }
    i += n;
  }
  return { module: new WebAssembly.Module(b), memory: null };
}
const engine = engineModule(new Uint8Array(read(wasmPath, 'binary')));
// Pointers above 2 GB arrive as negative numbers: pass them on as unsigned.
const unsigned = (o) => {
  const r = {};
  for (const k of Object.keys(o)) { const f = o[k]; r[k] = (...a) => f(...a.map((x) => (typeof x === 'number' ? x >>> 0 : x))); }
  return r;
};
env.host_wake = () => {};   // (one worker)
env.host_yield = () => {};
env.jit_free = () => {};    // (the table keeps the old functions)
env.jit_garbage = () => 0;
const clock0 = now();
env.host_clock = () => (now() - clock0) * 1e9;
const envImports = unsigned(env);
if (engine.memory) envImports.memory = engine.memory;
const instance = new WebAssembly.Instance(engine.module, { env: envImports, wasi_snapshot_preview1: unsigned(wasi) });
ex = instance.exports;
mem = engine.memory || ex.memory;
table = ex.__indirect_function_table;
ex._initialize();
function withBytes(bytes, fn) {
  const p = ex.engine_alloc(bytes.length) >>> 0;
  u8().set(bytes, p);
  const r = fn(p, bytes.length);
  ex.engine_free(p);
  return r;
}
if (withBytes(encode(configJSON), (p, n) => ex.engine_init(p, n)) !== 0) throw new Error('init failed');
let input = inputArg ? encode(inputArg.replace(/\\n/g, '\r')) : null;
const t0 = now();
let lastReport = t0;
const asyncMode = JSON.parse(configJSON).jitAsync === true;
function finish() {
if (line) print(line);
const secs = now() - t0;
const n = ex.engine_instructions();
if (ex.engine_jit_stat) printErr(`[jit] ${(ex.engine_jit_stat(1) / 1e6).toFixed(1)} M instructions in translated code (${(100 * ex.engine_jit_stat(1) / ex.engine_instructions()).toFixed(1)}%), ${(ex.engine_jit_stat(0) / 1e6).toFixed(2)} M entries, ${(ex.engine_jit_stat(1) / Math.max(1, ex.engine_jit_stat(0))).toFixed(1)} per entry`);
if (ex.engine_exit_profile) ex.engine_exit_profile();
if (ex.engine_miss_profile) ex.engine_miss_profile();
if (ex.engine_profile) {
  const rows = [];
  for (let i = 0; i < 384; i++) { const v = ex.engine_profile(i); if (v > 0) rows.push([i, v]); }
  const steps = []; for (let i = 384; i < 496; i++) { const v = ex.engine_profile(i); if (v > 0) steps.push([i - 384, v]); }
  steps.sort((a, b) => b[1] - a[1]);
  printErr('[jitStep by opcode] ' + steps.slice(0, 12).map(([o, v]) => '0x' + o.toString(16) + ':' + (v / 1e3).toFixed(0) + 'K').join(' '));
  printErr(`[translator] ${ex.engine_profile(504)} blocks, ${(ex.engine_profile(503) / 1e6).toFixed(0)} ms, ${(ex.engine_profile(503) / Math.max(1, ex.engine_profile(504)) / 1e3).toFixed(1)} us each`);
  printErr(`[jump cache] cleared ${ex.engine_profile(506)} (flushTLB ${ex.engine_profile(507)}, fence.i ${ex.engine_profile(508)}, dropped translations ${ex.engine_profile(509)})`);
  printErr(`[after dispatcher] target translated ${(ex.engine_profile(498)/1e3).toFixed(0)}K, not translated ${(ex.engine_profile(499)/1e3).toFixed(0)}K`);
  printErr(`[jit_tlb] read ${(ex.engine_profile(500) / 1e3).toFixed(0)}K write ${(ex.engine_profile(501) / 1e3).toFixed(0)}K failed ${(ex.engine_profile(502) / 1e3).toFixed(0)}K`);
  rows.sort((a, b) => b[1] - a[1]);
  printErr('[exits] ' + ['end','branch','jump','jalr','spec-miss','ret-miss','page','tlb','step','budget'].map((k,i)=>k+':'+(ex.engine_profile(3000+i)/1e6).toFixed(2)+'M').join(' '));
  printErr('[dispatcher returns] ' + ['cache-miss','no-progress','stop','budget'].map((k,i)=>k+':'+(ex.engine_profile(3010+i)/1e3).toFixed(0)+'K').join(' ') + ` entries ${(ex.engine_jit_stat(0)/1e3).toFixed(0)}K`);
  printErr(`[pc] ${ex.engine_profile(2000).toString(16)}`);
  printErr(`[dispatcher] ${(ex.engine_profile(1000)/1e6).toFixed(2)} M block calls, ${(100*ex.engine_profile(1001)/Math.max(1,ex.engine_profile(1000))).toFixed(1)}% stay in the page, ${(ex.engine_jit_stat(1)/Math.max(1,ex.engine_profile(1000))).toFixed(1)} instructions per call`);
  printErr(`[decoded pages] evict ${ex.engine_profile(300)}, regen ${ex.engine_profile(301)}, fill ${ex.engine_profile(302)}`);
  printErr('[interpreted ops] ' + rows.slice(0, 25).map(([i, v]) => (i >= 256 ? 'legacy/0x' + (i - 256).toString(16) : 'op' + i) + ':' + (v / 1e6).toFixed(1) + 'M').join(' '));
}
printErr(`[jsc] ${secs.toFixed(1)}s, ${(n / 1e6).toFixed(1)} M instructions, ${(n / secs / 1e6).toFixed(1)} MIPS avg, ${jitCount} blocks compiled (${(jitBytes / 1024).toFixed(0)} KB)`);
}
function slice() {
  const ts = now();
  for (;;) {
    const r = ex.engine_run(2000000);
    const t = now();
    if (input && t - t0 > 2) { withBytes(input, (p, n) => ex.engine_input(p, n)); input = null; }
    if (t - lastReport > 1) { lastReport = t; printErr('[mips] ' + ex.engine_mips().toFixed(1)); }
    if (r < 0 || t - t0 > limit) { finish(); return; }
    if (asyncMode && t - ts > 0.01) { setTimeout(slice, 0); return; }
  }
}
slice();
