// node-run.mjs - run the WebAssembly engine under Node (for testing).
//   node Wasm/host/node-run.mjs <WasmEngine.wasm> '<json config>' [seconds]
import { readFile } from 'node:fs/promises';
import { WASI } from 'node:wasi';
import process from 'node:process';

const [wasmPath, configJSON, secondsArg] = process.argv.slice(2);
const limit = Number(secondsArg || 600) * 1000;
let mem, table;
let jitCount = 0, jitBytes = 0;
const dec = new TextDecoder();
const imports = {
  env: {
    host_console: (p, n) => { process.stdout.write(new Uint8Array(mem.buffer, p, n)); },
    host_log: (p, n) => { process.stderr.write('[engine] ' + dec.decode(new Uint8Array(mem.buffer, p, n)) + '\n'); },
    host_net_tx: () => {},
    host_event: () => {}, jit_install_async: () => 0,
    jit_install: (p, n, count) => {
      try {
        const m = new WebAssembly.Module(new Uint8Array(mem.buffer, p, n).slice());
        const inst = new WebAssembly.Instance(m, { env: { memory: mem, table, jit_tlb: ex.jit_tlb, jit_step: ex.jit_step, jit_fp: ex.jit_fp } });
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
const module = await WebAssembly.compile(await readFile(wasmPath));
const instance = await WebAssembly.instantiate(module, imports);
mem = instance.exports.memory;
table = instance.exports.__indirect_function_table;
wasi.initialize(instance);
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
