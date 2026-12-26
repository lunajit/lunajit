// Tests of the packages which use the browser: packages.mjs <out dir of test/packages> [browser ...]
import { serve, launch, sleep, until, bundler } from './lib.mjs'; import fs from 'node:fs'; import path from 'node:path';
const [dir, ...kinds] = process.argv.slice(2), bundle = bundler(dir);
let failed = 0;
function compare(kind, name, got, want) {
  got = got.replace(/(denied\t)\d+/g, '$1N');
  const ok = got == want; failed += !ok; console.log(`${kind}: ${name}: ${ok ? 'ok' : `FAILED\n--- got\n${got}\n--- expected\n${want}\n---`}`);
}
for (const kind of kinds.length ? kinds : ['software', 'firefox', 'nojspi', 'firefox-nojspi']) {
  const s = await serve(path.resolve(dir)), b = await launch(kind);
  const start = async (mode, routes = () => {}) => {
    const p = await (await b.newContext({ viewport: { width: 800, height: 600 } })).newPage(); p.log = [];
    p.on('filechooser', () => {});  // From now on, or the first dialog may be missed.
    p.on('console', (m) => p.log.push(m.text())); p.on('pageerror', (e) => p.log.push('PAGEERROR ' + e));
    await p.route('**/app.bundle', (r) => r.fulfill({ body: bundle(mode), contentType: 'application/octet-stream' }));
    if (kind == 'nojspi') await p.addInitScript(() => { delete WebAssembly.Suspending; delete WebAssembly.promising; });
    // Records what is heard, on the thread which plays it.
    if (mode == 'stream') await p.addInitScript(() => {
      window.heard = [];
      const connect = AudioNode.prototype.connect, taps = new WeakMap();
      const code = `registerProcessor('tap', class extends AudioWorkletProcessor { process([[x]]) { if (x) this.port.postMessage(x.slice()); return true; } })`;
      AudioNode.prototype.connect = function (to, ...rest) {
        const c = this.context;
        if (to != c.destination) return connect.call(this, to, ...rest);
        if (!taps.has(c)) {
          const tap = c.createGain(); taps.set(c, tap);
          c.audioWorklet.addModule(URL.createObjectURL(new Blob([code], { type: 'text/javascript' }))).then(() => {
            const node = new AudioWorkletNode(c, 'tap'); connect.call(tap, node); connect.call(node, c.destination);
            node.port.onmessage = (e) => { if (!window.isOver) window.heard.push(...e.data); };
          });
        }
        return connect.call(this, taps.get(c));
      };
    });
    await routes(p); await p.goto(s.url);
    p.out = () => p.log.filter((l) => !/wasm streaming|falling back|webgpu|GPU|JavaScript warning|MIME|AudioContext was/i.test(l)).join('\n');
    p.err = () => p.evaluate(() => document.getElementById('error')?.textContent || '');
    return p;
  };
  {
    const p = await start('stream'), stream = () => p.evaluate(() => window.heard);
    await until(() => p.log.some((l) => l.startsWith('open'))); await sleep(500); compare(kind, 'audio stream waits for a click', p.out().replace(/^.*AudioContext was.*\n?/gm, ''), 'open\t0');
    await p.mouse.click(50, 50);
    try { await until(() => p.log.includes('played'), 8000); } catch {}
    await p.evaluate(() => { window.isOver = true; });
    // It counts up. Only at the pause it fades out and in again, and nothing is left out or comes twice.
    const samples = (await stream()).map((x) => Math.round(x * 32768)), runs = [];
    for (let i = 0; i < samples.length; i++) if (samples[i] > 0) {
      const run = runs.at(-1); if (run && samples[i] == run[1] + 1 && samples[i - 1] == run[1]) run[1]++; else runs.push([samples[i], samples[i]]);
    }
    const exact = runs.filter(([from, to]) => to - from > 300).slice(0, 2);
    compare(kind, 'audio stream', p.out().split('\n').filter((l) => /open|true|played/.test(l)).join('\n'), 'open\t0\npaused\ttrue\ttrue\nflushed\ttrue\t0\nplayed');
    compare(kind, 'audio stream is heard whole', String([exact[0]?.[0], exact[1]?.[0] - exact[0]?.[1] - 1, exact[1]?.[1]]), '1,256,30000');
    // As if another tab were shown: no frames.
    await p.evaluate(() => { Object.defineProperty(document, 'hidden', { get: () => true }); window.requestAnimationFrame = () => 0; document.dispatchEvent(new Event('visibilitychange')); });
    try { await until(() => p.log.includes('end'), 30000); } catch {}
    compare(kind, 'audio goes on in a hidden page', p.log.at(-1), 'end');
    if (await p.err()) console.log(await p.err());
    await p.context().close();
  }
  {
    const p = await start('worker'); await sleep(1000); await p.mouse.click(50, 50);
    try { await until(() => p.log.at(-1) == 'end', 8000); } catch {}
    compare(kind, 'sound of a worker', p.out(), 'delay\ttrue\nplayed\ttrue\nend'); await p.context().close();
    const q = await start('glyphs'); try { await until(() => q.log.at(-1) == 'end', 4000); } catch {}
    compare(kind, 'glyphs of the browser', q.out(), 'ink\ttrue\ttrue\ttrue\ttrue\na space\t0\t0\ttrue\nend'); await q.context().close();
  }
  {
    const p = await start('fetch', async (p) => {
      await p.route('**/slow', () => {});
      await p.route('**/echo', (r) => r.fulfill({ body: r.request().postDataBuffer().toString('hex') + r.request().headers()['x-some'], contentType: 'text/some' }));
    });
    await until(() => p.log.at(-1) == 'end'); await sleep(50);
    compare(kind, 'fetch', p.out().split('\n').filter((l) => !/Failed to load|Cross-Origin|blocked/.test(l)).join('\n'),
      `200\tapplication/octet-stream\ttrue\ttrue\ttrue\n200\ttext/some\t610062thing\n404\t0\nno network\ttrue\nslow\tTimeout was reached\ndownload\ttrue\ttrue\nstatus of a download\t404\naborted\tOperation was aborted by an application callback\nbatch\t2\ttrue\ttrue\nend`);
    await p.context().close();
  }
  {
    const from = fs.mkdtempSync('picked-'), big = Buffer.alloc(300000); for (let i = 0; i < big.length; i++) big[i] = i * 7 % 256;
    fs.mkdirSync(from + '/a'); fs.writeFileSync(from + '/a/big.bin', big); fs.writeFileSync(from + '/some.txt', 'text');
    let sum = 0; for (let i = 0; i < big.length; i += 997) sum += big[i];
    const p = await start('pick'); await p.evaluate(() => { window.showDirectoryPicker = undefined; }); await until(() => p.log.includes('ready'));
    const pick = async (x, files) => { p.log.length = 0; const c = p.waitForEvent('filechooser'); await p.mouse.click(x, 50); await (await c).setFiles(files); await until(() => p.log.some((l) => l.startsWith('picked'))); await sleep(100); };
    await pick(50, path.resolve(from));
    compare(kind, 'a folder is picked', p.out(), `picked\t/files/${from}\there\n300000\t${sum}\t10\t300000\nnil\t/files/${from}/a/new: Permission denied\tN\nnil\t/files/${from}/a/big.bin: Permission denied\tN\nnil\t/files/${from}/a/big.bin: Permission denied\tN`);
    await pick(500, from + '/some.txt'); compare(kind, 'a file is picked', p.out(), 'picked\t/files/some.txt\there\ntext');
    if (await p.err()) console.log(await p.err());
    await p.context().close(); fs.rmSync(from, { recursive: true });
  }
  {
    const p = await start('save'); await until(() => p.log.includes('ready'));
    const d = p.waitForEvent('download'); await p.mouse.click(50, 50); const file = await d;
    compare(kind, 'a download', file.suggestedFilename() + ' ' + fs.readFileSync(await file.path()).toString('hex'), 'a name.bin 610062');
    const t = p.context().waitForEvent('page'); await p.mouse.click(500, 50);
    const tab = await t; await tab.waitForURL(/nothing/); compare(kind, 'a tab', new URL(tab.url()).search, '?a=1');
    await p.context().close();
  }
  if (!kind.startsWith('firefox')) {  // A folder which is remembered. The browser's own one needs no dialog.
    const p = await start('pick'); await until(() => p.log.includes('ready')); p.log.length = 0;
    await p.evaluate(async () => {
      const root = await navigator.storage.getDirectory(), a = await (await root.getDirectoryHandle('kept', { create: true })).getDirectoryHandle('a', { create: true });
      const w = await (await a.getFileHandle('b.txt', { create: true })).createWritable(); await w.write('kept text'); await w.close();
      window.showDirectoryPicker = () => root.getDirectoryHandle('kept');
    });
    p.log.length = 0; await p.mouse.click(50, 50); await until(() => p.log.length); compare(kind, 'a folder is picked with access', p.log[0], 'picked\t/files/kept\there');
    await sleep(200); await p.route('**/app.bundle', (r) => r.fulfill({ body: bundle('folder'), contentType: 'application/octet-stream' }));
    p.log.length = 0; await p.reload(); try { await until(() => p.log.at(-1) == 'end', 4000); } catch {}
    compare(kind, 'the folder is there again', p.out().split('\n').slice(-3).join('\n'), 'folder\there\nkept text\nend');
    // As if the browser wanted to ask.
    await p.addInitScript(() => { const H = FileSystemHandle.prototype; let state = 'prompt'; H.queryPermission = async () => state; H.requestPermission = async () => state = 'granted'; });
    p.log.length = 0; await p.reload(); await until(() => p.log.some((l) => l == 'folder\tasking')); await sleep(200); await p.mouse.click(50, 50);
    try { await until(() => p.log.at(-1) == 'end', 4000); } catch {}
    compare(kind, 'the folder is there after a click', p.out().split('\n').slice(-4).join('\n'), 'folder\tasking\nfolder\there\nkept text\nend');
    if (await p.err()) console.log(await p.err());
    await p.context().close();
  }
  await b.close(); s.close();
}
console.log(failed ? failed + ' FAILED' : 'all ok'); process.exit(failed ? 1 : 0);
