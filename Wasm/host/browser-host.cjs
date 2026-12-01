// browser-host.cjs - the engine page in Chromium, for tests of the app's JIT
// engine code (rvemu's BrowserEngine plays the WKWebView): messages from the
// page go to stdout as JSON lines; each stdin line is run in the page.
//   node Wasm/host/browser-host.cjs <url of engine.html>
'use strict';
const { chromium } = require('playwright');
const readline = require('readline');

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage();
  page.on('pageerror', (e) => process.stderr.write('[page error] ' + e + '\n'));
  await page.exposeFunction('__engineHost', (m) => { process.stdout.write(JSON.stringify(m) + '\n'); });
  await page.goto(process.argv[2]);
  const rl = readline.createInterface({ input: process.stdin });
  rl.on('line', (line) => { page.evaluate(line).catch((e) => process.stderr.write('[evaluate] ' + e + '\n')); });
  rl.on('close', async () => { await browser.close(); process.exit(0); });
})().catch((e) => { process.stderr.write(String(e) + '\n'); process.exit(1); });
