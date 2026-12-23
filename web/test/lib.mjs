// Static server without special headers, and browsers.
import http from 'node:http'; import fs from 'node:fs'; import path from 'node:path'; import zlib from 'node:zlib';
import { createRequire } from 'node:module';
const here = path.dirname(new URL(import.meta.url).pathname);
export const root = path.dirname(here);
const pw = process.env.LJ_PLAYWRIGHT || root + '/node_modules';
const { chromium, firefox } = createRequire(pw + '/')('playwright');
export function serve(dir, { brotli = false } = {}) {
  return new Promise((ok) => {
    const s = http.createServer((q, r) => {
      let f = path.join(dir, decodeURIComponent(q.url.split('?')[0])); if (f.endsWith('/')) f += 'index.html';
      if (!f.startsWith(dir) || !fs.existsSync(f)) { r.writeHead(404); return r.end(); }
      const type = f.endsWith('.html') ? 'text/html' : f.endsWith('.js') ? 'text/javascript' : brotli && f.endsWith('.wasm') ? 'application/wasm' : 'application/octet-stream';
      let b = fs.readFileSync(f), h = { 'Content-Type': type };
      if (brotli && !f.endsWith('.bundle')) { b = br(f); h['Content-Encoding'] = 'br'; }
      h['Content-Length'] = b.length; r.writeHead(200, h); r.end(b);
    });
    s.listen(0, '127.0.0.1', () => ok({ url: `http://127.0.0.1:${s.address().port}/`, close: () => s.close() }));
  });
}
const cache = {};
export const br = (f) => cache[f] ??= zlib.brotliCompressSync(fs.readFileSync(f), { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 11 } });
const shell = fs.globSync(process.env.HOME + '/.cache/ms-playwright/chromium_headless_shell-1234/*/chrome-headless-shell')[0];
const base = ['--no-sandbox', '--enable-unsafe-webgpu', '--autoplay-policy=user-gesture-required'];
export const flags = { nvidia: ['--enable-features=Vulkan', '--use-angle=vulkan'], // Without the Vulkan flags the canvas is missing in screenshots, with plain JS, too.
  software: ['--use-webgpu-adapter=swiftshader', '--enable-features=Vulkan', '--use-vulkan=swiftshader', '--use-angle=swiftshader'] };
export async function launch(kind = 'nvidia', extra = []) {
  if (kind.startsWith('firefox')) return firefox.launch(kind == 'firefox-nojspi' ? { firefoxUserPrefs: { 'javascript.options.wasm_js_promise_integration': false } } : {});
  return chromium.launch({ executablePath: shell, args: [...base, ...(flags[kind] || []), ...extra] });
}
export async function open(browser, url, opts = {}) {
  const ctx = await browser.newContext({ viewport: { width: 800, height: 600 }, ...opts });
  const page = await ctx.newPage(); page.log = [];
  page.on('console', (m) => page.log.push(m.text())); page.on('pageerror', (e) => page.log.push('PAGEERROR ' + (e.stack || e)));
  await page.addInitScript(() => {  // Time of the callbacks of requestAnimationFrame.
    const raf = requestAnimationFrame; window.rafs = [];
    window.requestAnimationFrame = (f) => raf((t) => { const t0 = performance.now(); f(t); rafs.push(performance.now() - t0); });
  });
  await page.goto(url); return page;
}
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export async function until(f, ms = 10000) { const t = Date.now(); for (;;) { const v = await f(); if (v) return v; if (Date.now() - t > ms) throw Error('timeout: ' + f); await sleep(20); } }
