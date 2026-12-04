// browser-test.cjs - end-to-end test of the JIT engine page in Chromium.
// rvemu plays the app: `rvemu engineserver` serves the page, engine.wasm and
// the fs/ requests (the app's EngineFileServer), `rvemu natbridge` is the
// app's network. Boots the bundled Alpine image, logs in automatically, runs
// a command and fetches a page from the host through the network.
//
//   node Wasm/host/browser-test.cjs <rvemu> <engine.wasm> <disk.img> [page]
// "page" runs the engine in the page instead of a worker (the fallback path).
// CPUS=n boots n CPUs (one worker each).
'use strict';
const { chromium } = require('playwright');
const { spawn } = require('child_process');
const fs = require('fs');
const path = require('path');
const zlib = require('zlib');

const [rvemu, wasm, disk, modeArg] = process.argv.slice(2);
const res = path.resolve(__dirname, '../../SwiftLinux.swiftpm/Resources');
const work = path.dirname(path.resolve(disk));
const port = 18000 + Math.floor(Math.random() * 2000);
const display = process.env.DISPLAY_SIZE ? process.env.DISPLAY_SIZE.split('x').map(Number) : null;
const deadline = Date.now() + Number(process.env.TIMEOUT || 600) * 1000;

function fail(why) {
  console.log('\n' + screen.slice(-2000));
  console.log('browser-test: FAIL (' + why + ')');
  process.exit(1);
}

let screen = '';
let page;
let step = 0;
let fbFrames = 0, fbBytes = 0;
let lastMips = 0, blocks = 0;

const server = spawn(rvemu, ['engineserver', String(port), res, path.resolve(wasm), work], { stdio: ['ignore', 'pipe', 'inherit'] });
const nat = spawn(rvemu, ['natbridge'], { stdio: ['pipe', 'pipe', 'inherit'] });
process.on('exit', () => { server.kill(); nat.kill(); });

// Frames from the network to the guest (length-prefixed on natbridge's stdout).
let natBuf = Buffer.alloc(0);
let natQueue = [];
nat.stdout.on('data', (d) => {
  natBuf = Buffer.concat([natBuf, d]);
  while (natBuf.length >= 4) {
    const n = natBuf.readUInt32LE(0);
    if (natBuf.length < 4 + n) break;
    natQueue.push(natBuf.subarray(4, 4 + n).toString('base64'));
    natBuf = natBuf.subarray(4 + n);
  }
  if (natQueue.length && page) {
    const frames = natQueue;
    natQueue = [];
    page.evaluate((f) => window.engineNet(f), frames).catch(() => {});
  }
});

function type(text) {
  const b64 = Buffer.from(text.replace(/\n/g, '\r')).toString('base64');
  page.evaluate((b) => window.engineInput(b), b64).catch(() => {});
}

async function onMessage(m) {
  switch (m.t) {
    case 'ready': {
      console.log('[test] engine host ready (' + m.mode + ')');
      const config = {
        memoryMB: 512, boot: 'uefi', disks: [path.resolve(disk)], nvram: path.join(work, 'nvram.bin'),
        net: true, jitThreshold: 1000, cpus: Number(process.env.CPUS || 1),
      };
      if (display) config.display = display;
      await page.evaluate((c) => window.engineStart(c), config);
      break;
    }
    case 'running':
      console.log('[test] running in ' + m.mode + ', writes via ' + m.body);
      break;
    case 'console': {
      const text = Buffer.from(m.b64, 'base64').toString('utf8');
      screen += text;
      process.stdout.write(text);
      break;
    }
    case 'net':
      for (const f of m.frames) {
        const b = Buffer.from(f, 'base64');
        const h = Buffer.alloc(4);
        h.writeUInt32LE(b.length);
        nat.stdin.write(Buffer.concat([h, b]));
      }
      break;
    case 'event':
      if (m.event.t === 'boot' && m.event.active && step === 0) {
        console.log('\n[test] boot menu: ' + JSON.stringify(m.event.titles) + ', choosing ' + m.event.selection);
        step = 1;
        await page.evaluate((s) => window.engineControl(3, s), m.event.selection);
      }
      break;
    case 'fb': {
      const raw = Buffer.from(m.b64, 'base64');
      const pixels = m.z ? zlib.inflateRawSync(raw) : raw;
      if (pixels.length !== m.rows * display[0] * 4) fail('bad framebuffer update');
      fbFrames++;
      fbBytes += raw.length;
      await page.evaluate(() => window.engineFbAck());
      break;
    }
    case 'stats':
      lastMips = m.mips;
      blocks = m.blocks;
      break;
    case 'log':
      console.log('[engine] ' + m.text.trimEnd());
      break;
    case 'nofs':
      fail('the engine cannot reach the file server');
      break;
    case 'off':
      if (step === 5) {
        console.log(`\n[test] powered off; last ${lastMips.toFixed(0)} MIPS, ${blocks} blocks translated` +
          (display ? `, ${fbFrames} screen updates (${(fbBytes / 1024).toFixed(0)} KB)` : ''));
        if (display && fbFrames === 0) fail('no screen updates');
        console.log('browser-test: PASS');
        process.exit(0);
      }
      fail('engine stopped at step ' + step);
      break;
  }
}

(async () => {
  await new Promise((r) => server.stdout.once('data', r));
  const browser = await chromium.launch();
  page = await browser.newPage();
  page.on('pageerror', (e) => console.log('[page error] ' + e));
  page.on('console', (msg) => console.log('[page] ' + msg.text()));
  await page.exposeFunction('__engineHost', (m) => { onMessage(m).catch((e) => fail(String(e))); });
  await page.goto(`http://127.0.0.1:${port}/engine.html${modeArg === 'page' ? '?mode=page' : ''}`);
  const timer = setInterval(() => {
    if (Date.now() > deadline) fail('timeout at step ' + step);
    if (step <= 1 && /root@swiftlinux/.test(screen)) {
      step = 2;
      type('echo JIT-OK $((6*7)); uname -m\n');
    } else if (step === 2 && /JIT-OK 42/.test(screen)) {
      step = 3;
      type(`wget -q -O - http://10.0.2.2:${port}/fs/ping; echo; echo NET-DONE\n`);
    } else if (step === 3 && /\nNET-DONE/.test(screen.split('wget -q')[1] || '')) {
      // (The output's NET-DONE starts a line; the echoed command has it too.)
      if (!/\{"ok":true\}/.test(screen)) fail('no answer from the host over the network');
      step = 4;
      type('sync; poweroff\n');
      step = 5;
    }
  }, 250);
})().catch((e) => fail(String(e)));
