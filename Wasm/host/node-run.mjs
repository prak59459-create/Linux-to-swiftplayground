// node-run.mjs - run the WebAssembly engine under Node (for testing).
//   node Wasm/host/node-run.mjs <WasmEngine.wasm> '<json config>' [seconds]
import { readFile } from 'node:fs/promises';
import { WASI } from 'node:wasi';
import process from 'node:process';

const [wasmPath, configJSON, secondsArg] = process.argv.slice(2);
const limit = Number(secondsArg || 600) * 1000;
let jitD = null;   // the dispatcher's exports (tlb_slow)
let mem, table;
let jitCount = 0, jitBytes = 0;
const dec = new TextDecoder();
const imports = {
  env: {
    host_console: (p, n) => { process.stdout.write(new Uint8Array(mem.buffer, p, n)); },
    host_log: (p, n) => { process.stderr.write('[engine] ' + dec.decode(new Uint8Array(mem.buffer, p, n)) + '\n'); },
    host_net_tx: () => {},
    host_event: () => {}, jit_install_async: () => 0, host_yield: () => {}, host_wake: () => {}, jit_free: () => {}, jit_garbage: () => 0, host_clock: () => performance.now() * 1e6,
    jit_install: (p, n, count) => {
      try {
        const m = new WebAssembly.Module(new Uint8Array(mem.buffer, p, n).slice());
        const inst = new WebAssembly.Instance(m, { env: { memory: mem, table, jit_tlb: ex.jit_tlb, jit_step: ex.jit_step, jit_fp: ex.jit_fp, jit_tlbslow: jitD ? jitD.tlb_slow : undefined, jit_time: jitD ? jitD.time : undefined, host_clock: () => performance.now() * 1e6 } }); if (!jitD && inst.exports.tlb_slow) jitD = inst.exports;
        const base = table.grow(count);
        for (let i = 0; i < count; i++) table.set(base + i, inst.exports['f' + i]);
        jitCount += count; jitBytes += n;
        return base;
      } catch (e) {
        process.stderr.write('[jit] ' + e + '\n');
        return 0;
      }
    },

  },
};
const wasi = new WASI({ version: 'preview1', args: ['engine'], env: {}, preopens: { '/': '/' }, returnOnExit: true });
// Calling Node's WASI functions directly from WebAssembly crashes some Node
// versions; plain JavaScript wrappers avoid it.
const wrapped = {};
for (const [k, f] of Object.entries(wasi.wasiImport)) wrapped[k] = (...a) => f(...a);
imports.wasi_snapshot_preview1 = wrapped;
// The engine imports its memory (shared, for several workers): give it an
// ordinary one, as engine-worker.js does for a single worker.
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
let bytes = new Uint8Array(await readFile(wasmPath));
const imp = memoryImport(bytes);
if (imp) {
  bytes[imp.at] = imp.flags & ~2;
  mem = new WebAssembly.Memory({ initial: imp.min, maximum: imp.max || 65536 });
  imports.env.memory = mem;
}
const module = await WebAssembly.compile(bytes);
const instance = await WebAssembly.instantiate(module, imports);
if (!mem) mem = instance.exports.memory;
table = instance.exports.__indirect_function_table;
// (WASI needs the memory as an export; the engine imports it.)
wasi.initialize(instance.exports.memory ? instance : { exports: Object.assign({}, instance.exports, { memory: mem }) });
const ex = instance.exports;

const cfg = new TextEncoder().encode(configJSON);
const p = ex.engine_alloc(cfg.length);
new Uint8Array(mem.buffer, p, cfg.length).set(cfg);
if (ex.engine_init(p, cfg.length) !== 0) { console.error('init failed'); process.exit(1); }

process.stdin.on('data', (d) => {
  const q = ex.engine_alloc(d.length);
  new Uint8Array(mem.buffer, q, d.length).set(d);
  ex.engine_input(q, d.length);
  ex.engine_free(q);
});

const t0 = performance.now();
let lastReport = t0;
function step() {
  for (;;) {
    const r = ex.engine_run(2_000_000);
    const now = performance.now();
    if (process.env.RVMIPS && now - lastReport > 1000) {
      process.stderr.write(`[mips] ${ex.engine_mips().toFixed(1)}\n`);
      lastReport = now;
    }
    if (r < 0 || now - t0 > limit) {
      const secs = (now - t0) / 1000;
      const n = ex.engine_instructions();
      process.stderr.write(`\n[wasm] ${secs.toFixed(1)}s, ${(n / 1e6).toFixed(1)} M instructions, ${(n / secs / 1e6).toFixed(1)} MIPS avg, ${jitCount} blocks compiled (${(jitBytes / 1024).toFixed(0)} KB)\n`);
      process.exit(0);
    }
    if (r > 0) { setTimeout(step, r); return; }
    if (now - lastReport > 50) { setImmediate(step); return; }
  }
}
step();
