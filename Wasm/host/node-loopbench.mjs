// node-loopbench.mjs <WasmEngine.wasm> <loop.bin> <done hex> - interpreter vs JIT
import { readFile } from 'node:fs/promises';
import { WASI } from 'node:wasi';
import process from 'node:process';
const [wasmPath, binPath, doneHex] = process.argv.slice(2);
let jitD = null;   // the dispatcher's exports (tlb_slow)
let mem, table;
const imports = { env: {
  host_console: () => {}, host_log: () => {}, host_net_tx: () => {}, host_event: () => {}, jit_install_async: () => 0,
  host_yield: () => {}, host_wake: () => {}, jit_free: () => {}, jit_garbage: () => 0, host_clock: () => performance.now() * 1e6,
  jit_install: (p, n, count) => {
    const m = new WebAssembly.Module(new Uint8Array(mem.buffer, p, n).slice());
    const inst = new WebAssembly.Instance(m, { env: { memory: mem, table, jit_tlb: ex.jit_tlb, jit_step: ex.jit_step, jit_fp: ex.jit_fp, jit_tlbslow: jitD ? jitD.tlb_slow : undefined, jit_time: jitD ? jitD.time : undefined, host_clock: () => performance.now() * 1e6 } }); if (!jitD && inst.exports.tlb_slow) jitD = inst.exports;
    const base = table.grow(count);
    for (let i = 0; i < count; i++) table.set(base + i, inst.exports['f' + i]);
    return base;
  } } };
const wasi = new WASI({ version: 'preview1', args: ['e'], env: {}, preopens: { '/': '/' }, returnOnExit: true });
const wrapped = {}; for (const [k, f] of Object.entries(wasi.wasiImport)) wrapped[k] = (...a) => f(...a);
imports.wasi_snapshot_preview1 = wrapped;
const instance = await WebAssembly.instantiate(await WebAssembly.compile(await readFile(wasmPath)), imports);
mem = instance.exports.memory; table = instance.exports.__indirect_function_table;
wasi.initialize(instance);
const ex = instance.exports;
const path = new TextEncoder().encode(binPath);
const pp = ex.engine_alloc(path.length); new Uint8Array(mem.buffer, pp, path.length).set(path);
for (const jit of [0, 1]) {
  let best = Infinity, n = 0;
  for (let i = 0; i < 5; i++) {
    const t0 = performance.now();
    n = ex.engine_loopbench(pp, path.length, BigInt('0x' + doneHex), jit);
    best = Math.min(best, performance.now() - t0);
  }
  console.log(`${jit ? 'JIT ' : 'interp'}: ${(n / 1e6).toFixed(1)} M instructions, best ${(best / 1000).toFixed(3)} s, ${(n / best / 1e3).toFixed(1)} MIPS`);
}
