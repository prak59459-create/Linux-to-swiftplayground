// browser-bench.cjs - boot a kernel and initramfs with the JIT engine page in
// Chromium (the way the app runs it, one worker per CPU) and print the
// console and the MIPS the engine reports.
//
//   node Wasm/host/browser-bench.cjs <rvemu> <engine.wasm> <kernel> <initrd> [cpus] [seconds]
// The page is served by `rvemu engineserver` (cross-origin isolated).
'use strict';
const { chromium } = require('playwright');
const { spawn } = require('child_process');
const path = require('path');

const [rvemu, wasm, kernel, initrd, cpusArg, secondsArg] = process.argv.slice(2);
const res = path.resolve(__dirname, '../../SwiftLinux.swiftpm/Resources');
const port = 20000 + Math.floor(Math.random() * 2000);
const cpus = Number(cpusArg || 1);
const deadline = Date.now() + Number(secondsArg || 300) * 1000;
const extra = process.env.ENGINE_CONFIG ? JSON.parse(process.env.ENGINE_CONFIG) : {};

const server = spawn(rvemu, ['engineserver', String(port), res, path.resolve(wasm),
  path.dirname(path.resolve(kernel)), path.dirname(path.resolve(initrd))], { stdio: ['ignore', 'pipe', 'inherit'] });
process.on('exit', () => server.kill());

let t0 = 0, peak = 0, samples = [], lastHarts = [], lastLocks = [];
function done(code, why) {
  const avg = samples.length ? samples.reduce((a, b) => a + b, 0) / samples.length : 0;
  console.log(`\n[bench] ${why}; ${((Date.now() - t0) / 1000).toFixed(1)} s, MIPS peak ${peak.toFixed(0)}, mean ${avg.toFixed(0)} (per-second samples while running)`);
  process.exit(code);
}

(async () => {
  await new Promise((r) => server.stdout.once('data', r));
  const browser = await chromium.launch();
  const page = await browser.newPage();
  page.on('pageerror', (e) => console.log('[page error] ' + e));
  await page.exposeFunction('__engineHost', (m) => {
    switch (m.t) {
      case 'ready':
        console.log(`[bench] page ready (${m.mode}, isolated ${m.isolated})`);
        t0 = Date.now();
        page.evaluate((c) => window.engineStart(c), Object.assign({
          boot: 'linux', kernel: path.resolve(kernel), initrd: path.resolve(initrd),
          cmdline: 'console=ttyS0 quiet', memoryMB: 512, cpus,
        }, extra)).catch(() => {});
        break;
      case 'console':
        process.stdout.write(Buffer.from(m.b64, 'base64').toString('utf8'));
        break;
      case 'stats':
        if (m.mips > 1) { samples.push(m.mips); peak = Math.max(peak, m.mips); }
        if (process.env.SHOW_MIPS) {
          const per = (m.harts || []).map((n, i) => ((n - (lastHarts[i] || 0)) / 1e6).toFixed(0));
          lastHarts = m.harts || [];
          const lk = (m.locks || []).map((c, i) => c.map((v, j) => ((v - ((lastLocks[i] || [])[j] || 0)) / 1000).toFixed(0)).join('/'));
          lastLocks = m.locks || [];
          process.stderr.write(`[mips] ${m.mips.toFixed(0)}${per.length ? ' per hart ' + per.join(' ') + ' | GIL k/s all/spun/slept/tlb/step/fp/tlbfail ' + lk.join(' ') : ''}\n`);
        }
        break;
      case 'log':
        console.log('[engine] ' + m.text.trimEnd());
        break;
      case 'off':
        done(0, 'powered off');
        break;
    }
  });
  await page.goto(`http://127.0.0.1:${port}/engine.html`);
  setInterval(() => { if (Date.now() > deadline) done(1, 'timeout'); }, 500);
})().catch((e) => { console.log(String(e)); process.exit(1); });
