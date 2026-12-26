// Tests of the web host: run.mjs <out dir of test/app> [browser ...]
import { serve, launch, open, sleep, until } from './lib.mjs'; import fs from 'node:fs'; import path from 'node:path'; import zlib from 'node:zlib';
const [dir, ...kinds] = process.argv.slice(2);
const orig = zlib.gunzipSync(fs.readFileSync(dir + '/app.bundle'));
let end = 0; while (orig[end]) end += 512 + (parseInt(orig.subarray(end + 124, end + 136).toString(), 8) + 511 & ~511);
function bundle(mode) {  // Add the file "mode" to the tar file.
  const h = Buffer.alloc(1024 + 1024); h.write('mode'); h.write('0000644\0', 100); h.write(mode.length.toString(8).padStart(11, '0'), 124); h.write('0', 156); h.write(mode, 512);
  return Buffer.concat([orig.subarray(0, end), h]);
}
let failed = 0;
const tail = `[C]: in function 'error'\n\tmain.lua:N: in function 'level3'\n\tmain.lua:N: in function `;
const err = `main.lua:N: deep error\nstack traceback:\n\t` + tail;
const polljspi = 'poll() needs a browser with JSPI inside of a coroutine or a C function';
const jspi = {
  coroutine: '25\tend\nend', cframes: '1 2 3 4\ttrue\n1 2 3\nA B\nfalse\tcaught\n1 2 3 4\t5\nend',
  errorsuspended: ['', `${err}'level2'\n\tmain.lua:N: in function <main.lua:N>`],
};
const nojspi = {
  nojspi: `false\tmain.lua:N: ${polljspi}\nfalse\tmain.lua:N: ${polljspi}\nend`,
};
const all = {
  loop: 'frames\t30\ttrue\ntrue\tin pcall\nin iterator\nin metamethod\nend',
  incallback: 'false\tpoll() cannot wait in a callback from the event loop\nend',
  files: 'one\ntwo\nlib\tx\nlong path\nwritten\tnil\tnothing.txt: No such file or directory\tN\nfalse\tmodule \'nothing\' not found:',
  error: ['', `${err}'level2'\n\tmain.lua:N: in function <main.lua:N>\n\tmain.lua:N: in main chunk`],
  errorobject: ['', `as string\nstack traceback:\n\t[C]: in function 'error'\n\tmain.lua:N: in function <main.lua:N>\n\tmain.lua:N: in main chunk`],
  errortable: ['', `(error object is a table value)\nstack traceback:\n\t[C]: in function 'error'`],
  errormodule: ['', `./broken.lua:N: in module\nstack traceback:\n\t[C]: in function 'error'\n\t./broken.lua:N: in function 'f'`],
  errorsyntax: ['', `error loading module 'syntax' from file './syntax.lua':\n\t./syntax.lua:N: unexpected symbol near '='\nstack traceback:`],
  errorcallback: ['', `${err}'level2'\n\tmain.lua:N: in function <main.lua:N>`],
  crash: ['', 'crash: '], crashcallback: ['', 'crash: '], exit: 'exit',
};
const JS = `values\t1.5\ttrue\ttrue\tnil\tnil\t1099511627776LL
long\t100000\t5000
objects\t1\t10\t3\tnone\tnil\ttrue\tfalse
methods\t6\t7\t10\tset
tables\t{"a":[1,2,{"b":true}]}\t{}\t["x"]
new\t1970-01-01T00:00:00.000Z\t/c
callbacks\t10 21 32\t60\t1
one function\ttrue\tfalse
errors\tmain.lua:N: attempt to index field 'missing' (a nil value)\tTypeError
where\tmain.lua:N: attempt to call field 'nothing' (a nil value)\tmain.lua:N: RangeError: \tmain.lua:N: Error: declared
thrown\tfalse\tError: in Lua
caught\tin Lua
nested\tend
no such thing\tJavaScript has nothing like this thread
define\t5\t1.5\t日本3\tnil\ttrue\t2199023255552LL\t3000000000\t2.5
define: objects\t6\t2
define: memory\t117901063
define: callback\t21
define: errors\tundefined\tTypeError: nothing.here is not a function\tSyntaxError
after an error\t1
await\tlater\tfalse\tError: no
given back\ttrue
end`;
const norm = (s) => s.replace(/(lua:|directory\t)\d+/g, '$1N');
function compare(kind, name, got, want) {
  const ok = norm(got).startsWith(want) && (want || !got);
  console.log(`${kind}: ${name}: ${ok ? 'ok' : 'FAILED'}`);
  if (!ok) { failed++; console.log('--- got\n' + norm(got) + '\n--- expected\n' + want + '\n---'); }
}
for (const kind of kinds.length ? kinds : ['software', 'firefox', 'nojspi', 'firefox-nojspi']) {
  const s = await serve(path.resolve(dir)), // A trap crashes the page of the headless shell without this flag.
    b = await launch(kind, ['--disable-features=WebAssemblyTrapHandler']), has = !kind.endsWith('nojspi');
  const start = async (mode, opts) => {
    const ctx = await b.newContext({ viewport: { width: 800, height: 600 }, ...opts }), p = await ctx.newPage(); p.log = [];
    p.on('console', (m) => p.log.push(m.text())); p.on('pageerror', (e) => p.log.push('PAGEERROR ' + e));
    await p.route('**/app.bundle', (r) => r.fulfill({ body: bundle(mode), contentType: 'application/octet-stream' }));
    if (kind == 'nojspi') await p.addInitScript(() => { delete WebAssembly.Suspending; delete WebAssembly.promising; });
    if (mode == 'audio') await p.addInitScript(() => { const c = AudioNode.prototype.connect; window.peak = 0; AudioNode.prototype.connect = function (d, ...a) {
      if (d === this.context.destination) { const n = this.context.createAnalyser(), v = new Float32Array(n.fftSize); window.ctx = this.context; c.call(this, n); setInterval(() => { n.getFloatTimeDomainData(v); for (const x of v) window.peak = Math.max(window.peak, Math.abs(x)); }, 10); }
      return c.call(this, d, ...a); }; });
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
    await p.goto(s.url);
    p.out = () => p.log.filter((l) => !/wasm streaming|falling back|webgpu|GPU|JavaScript warning|MIME/i.test(l)).join('\n');
    p.err = () => p.evaluate(() => document.getElementById('error')?.textContent || '');
    return p;
  };
  if (!((await (await start('exit')).evaluate(() => 'Suspending' in WebAssembly)) == has)) { console.log(kind + ': JSPI is not as expected'); failed++; }
  for (const [mode, w] of Object.entries({ ...all, ...(has ? jspi : nojspi) })) {
    const p = await start(mode), isErr = Array.isArray(w);
    try { await until(async () => isErr ? await p.err() : w.split('\n').at(-1) == p.log.at(-1)?.split('\n').at(-1) || await p.err(), mode == 'files' ? 1500 : 5000); } catch {}
    await sleep(100);
    if (isErr) { const e = await p.err(); compare(kind, mode, e, w[1]); if (p.out().replace(e, '')) compare(kind, mode + ' (console)', p.out().replace(e, ''), ''); if (mode == 'error') await p.screenshot({ path: `shots/error-${kind}.png` }); }
    else { compare(kind, mode, p.out(), w); if (await p.err()) compare(kind, mode + ' (page)', await p.err(), ''); }
    await p.context().close();
  }
  // Input and resize.
  {
    const p = await start('input', { deviceScaleFactor: 2 }); await until(() => p.log.some((l) => l.startsWith('size'))); await sleep(100);
    await p.evaluate(() => { document.getElementById('canvas').style.width = '400px'; }); await sleep(200);
    const step = async (name, f, want) => { p.log.length = 0; await f(); try { await until(() => p.log.length >= want.split('\n').length, 2000); } catch {} await sleep(100); compare(kind, 'input: ' + name, p.out(), want); };
    p.log.length = 0;
    await step('move', () => p.mouse.move(100, 50), 'pointermove\t0\t200\t100\t-1\t0\t0');
    await step('press', () => p.mouse.down(), 'focus\npointerdown\t0\t200\t100\t0\t1\t0'.replace(/^focus\n/, ''));
    await step('drag outside', () => p.mouse.move(610, 50), 'pointermove\t0\t1220\t100\t-1\t1\t0');
    await step('release', () => p.mouse.up(), 'pointerup\t0\t1220\t100\t0\t0\t0');
    await p.mouse.move(10, 10); await sleep(50);
    await step('right button', async () => { await p.mouse.down({ button: 'right' }); await p.mouse.up({ button: 'right' }); }, 'pointerdown\t0\t20\t20\t2\t2\t0\npointerup\t0\t20\t20\t2\t0\t0');
    await p.evaluate(() => addEventListener('wheel', (e) => { window.raw = [e.deltaX * 2, e.deltaY * 2]; }, true));
    await step('wheel', () => p.mouse.wheel(5, 120), 'wheel\t20\t20\t');
    compare(kind, 'input: wheel distance', p.out().split('\t').slice(3).join(), String(await p.evaluate(() => window.raw)));
    await step('keys', async () => { await p.keyboard.press('a'); await p.keyboard.press('Shift+KeyB'); await p.keyboard.press('ArrowLeft'); }, 'keydown\tKeyA\ta\t0\t0\nkeyup\tKeyA\ta\t0\t0\nkeydown\tShiftLeft\tShift\t1\t0\nkeydown\tKeyB\tB\t1\t0\nkeyup\tKeyB\tB\t1\t0\nkeyup\tShiftLeft\tShift\t0\t0\nkeydown\tArrowLeft\tArrowLeft\t0\t0\nkeyup\tArrowLeft\tArrowLeft\t0\t0');
    await step('repeat', async () => { await p.keyboard.down('x'); await p.keyboard.down('x'); }, 'keydown\tKeyX\tx\t0\t0\nkeydown\tKeyX\tx\t0\t1');
    await step('blur releases keys', () => p.evaluate(() => { window.dispatchEvent(new FocusEvent('blur')); }), 'keyup\tKeyX\t\t0\t0\nblur');
    await step('resize', () => p.setViewportSize({ width: 500, height: 300 }), 'resize\t800\t600');
    await step('quit', () => p.keyboard.press('Escape'), 'keydown\tEscape\tEscape\t0\t0\nkeyup\tEscape\tEscape\t0\t0\nend');
    await p.context().close();
  }
  {
    const p = await start('input', { hasTouch: true }); await until(() => p.log.some((l) => l.startsWith('size'))); await sleep(100); p.log.length = 0;
    await p.touchscreen.tap(40, 30); await sleep(300);
    compare(kind, 'input: touch', p.out(), 'pointerdown\t1\t40\t30\t0\t1\t0\npointerup\t1\t40\t30\t0\t0\t0');
    if (!kind.startsWith('firefox')) {  // Two fingers, needs CDP.
      const c = await p.context().newCDPSession(p), t = (type, ...pts) => c.send('Input.dispatchTouchEvent', { type, touchPoints: pts.map(([x, y, id]) => ({ x, y, id })) });
      p.log.length = 0; await t('touchStart', [10, 10, 1]); await t('touchStart', [10, 10, 1], [90, 90, 2]); await sleep(50); await t('touchMove', [12, 14, 1], [80, 85, 2]); await sleep(50); await t('touchEnd'); await sleep(100);
      const l = p.out(); compare(kind, 'input: two fingers', String([(l.match(/down/g) || []).length, (l.match(/up/g) || []).length, /move\t1\t12\t14/.test(l), /move\t1\t80\t85/.test(l)]), '2,2,true,true');
    }
    await p.context().close();
  }
  // Files in /data are there after the page was loaded again.
  {
    const p = await start('persist'), end = () => until(() => p.log.at(-1)?.endsWith('end')); await end(); await sleep(500);
    compare(kind, 'files are written', p.out(), '/data/some\t0\nend');
    for (const [name, want] of [['files are kept', '"kept\\0xxx"\ttrue\tnil\t/data/some/file: No such file or directory\tN\nend'], ['renamed files are kept', 'renamed\nend']]) {
      p.log.length = 0; await p.reload(); await end(); await sleep(500); compare(kind, name, p.out(), want);
    }
    if (await p.err()) console.log(await p.err());
    await p.context().close();
  }
  // Also if the page is loaded again at once, and while large ones are read.
  {
    const p = await start('persistmany'), end = () => until(() => p.log.at(-1)?.endsWith('end')); await end();
    for (let i = 0; i < 3; i++) { p.log.length = 0; await p.reload(); await end(); }
    compare(kind, 'many files are kept', p.out(), '8000050\nend');
    await p.context().close();
  }
  {
    const p = await start('audio'); await sleep(300); await p.mouse.click(50, 50);
    try { await until(() => p.evaluate(() => window.peak > 0.05), 4000); } catch {}
    compare(kind, 'audio', String(await p.evaluate(() => [window.ctx?.state, window.peak > 0.05])), 'running,true');
    if (await p.err()) console.log(await p.err());
    await p.context().close();
  }
  {
    const p = await start('fetch');
    await p.route('**/echo', (r) => r.fulfill({ body: r.request().postDataBuffer().toString('hex') + r.request().headers()['x-some'], contentType: 'text/some' }));
    await p.route('**/slow', () => {});
    await p.reload(); await until(() => p.log.at(-1) == 'end'); await sleep(50);
    const lines = p.out().split('\n'); compare(kind, 'fetch', lines.slice(lines.findIndex((l) => l.startsWith('200'))).filter((l) => !/Failed to load|Cross-Origin|blocked/.test(l)).join('\n').replace(/^200\t\d+/, '200\tN'),
      '200\tN\tcontent-type: application/octet-stream\n./..\n200\t11\tcontent-type: text/some\n610062thing'.replace('./..', p.out().match(/200.*\n(.*)/)[1]));
    compare(kind, 'fetch: errors', p.out().split('\n').filter((l) => /^(404|0)\t/.test(l)).join('\n'), '404\t0\tnil\n0\tfalse\tnil\n0\tfalse\tnil');
    await p.context().close();
  }
  {
    const from = fs.mkdtempSync('picked-'), big = Buffer.alloc(300000); for (let i = 0; i < big.length; i++) big[i] = i * 7 % 256;
    fs.mkdirSync(from + '/a'); fs.writeFileSync(from + '/a/big.bin', big); fs.writeFileSync(from + '/some.txt', 'text');
    let sum = 0; for (let i = 0; i < big.length; i += 997) sum += big[i];
    const p = await start('pick'); await p.evaluate(() => { window.showDirectoryPicker = undefined; }); await until(() => p.log.includes('ready'));
    const pick = async (x, files) => { p.log.length = 0; const c = p.waitForEvent('filechooser'); await p.mouse.click(x, 50); await (await c).setFiles(files); await until(() => p.log.some((l) => l.startsWith('picked'))); await sleep(100); };
    await pick(50, path.resolve(from));
    compare(kind, 'a folder is picked', p.out(), `picked\t/files/${from}\t1\n300000\t${sum}\t10\t300000\nnil\t/files/${from}/a/new: Permission denied\t2\nnil\t/files/${from}/a/big.bin: Permission denied\t2\nnil\t/files/${from}/a/big.bin: Permission denied\t2`);
    await pick(500, from + '/some.txt'); compare(kind, 'a file is picked', p.out(), 'picked\t/files/some.txt\t1\ntext');
    if (await p.err()) console.log(await p.err());
    await p.context().close(); fs.rmSync(from, { recursive: true });
  }
  {
    const p = await start('worker'); await sleep(1500); await p.mouse.click(50, 50);
    try { await until(() => p.log.at(-1) == 'end', 8000); } catch {}
    compare(kind, 'a worker', p.out().split('\n').filter((l) => !/on purpose|stack traceback|^\s|falling back|wasm streaming/.test(l)).join('\n'),
      'a worker\ttrue\t0\n./?.lua;./?/init.lua 1 true true\n1\t0\na file of the page\n"cb\\0a"\ndelay true\tplayed true\nended\nend');
    await p.context().close();
    const q = await start('glyphs'); try { await until(() => q.log.at(-1) == 'end', 4000); } catch {}
    compare(kind, 'glyphs of the browser', q.out(), 'ink\ttrue\ttrue\ttrue\ttrue\na space\t0\t0\ttrue\nend'); await q.context().close();
  }
  {
    const p = await start('js'); try { await until(() => p.log.at(-1) == 'end', 30000); } catch {}
    // Without traces, and what each browser says in its own words.
    compare(kind, 'any JavaScript', p.out().replace(/\n\s*(stack traceback:|\[C\]:|\S+\.lua:)[^\n]*/g, '').replace(/(TypeError): [^\t\n]*null[^\t\n]*/, '$1')
      .replace(/(RangeError: )[^\t\n]*/, '$1').replace(/(define: errors\t)[^\t]*/, '$1undefined'), JS);
    await p.context().close();
  }
  {  // Reading without waiting must not change what is read, and nothing may block.
    const from = fs.mkdtempSync('many-'), files = [];
    for (let at = 0; at < 200; at++) { const b = Buffer.alloc(at % 9 == 0 ? 150 + at : 66000 + at * 700); for (let i = 0; i < b.length; i++) b[i] = (i * 7 + at * 13 + (i >> 9)) % 256; files.push(b); fs.writeFileSync(`${from}/${String(at).padStart(3, '0')}.bin`, b); }
    const sum = (order) => { let s = 0; for (const at of order) { const b = files[at], add = (x) => { for (const v of x) s = (s * 31 + v) % 1000003; }; add(b.subarray(0, 100)); add(b.subarray(b.length - 100)); if (at % 50 == 7) add(b); } return s; };
    const all = [...files.keys()], p = await start('many');
    await p.evaluate(() => { window.showDirectoryPicker = undefined; window.blocking = 0; const send = XMLHttpRequest.prototype.send; XMLHttpRequest.prototype.send = function (...a) { window.blocking++; return send.apply(this, a); }; }); await sleep(200);
    p.log.length = 0; const c = p.waitForEvent('filechooser'); await p.mouse.click(50, 50); await (await c).setFiles(path.resolve(from));
    try { await until(() => p.log.at(-1) == 'end', 20000); } catch {}
    compare(kind, 'many files are read', p.out(), `sum\t${sum(all)}\nsum\t${sum([...all].reverse())}\nnothing to wait for\t0\t0\nend`);
    const blocking = await p.evaluate(() => window.blocking); compare(kind, 'none of it held up the page', String(blocking), '0');
    if (await p.err()) console.log(await p.err());
    await p.context().close(); fs.rmSync(from, { recursive: true });
  }
  if (!kind.startsWith('firefox')) {  // A folder which is remembered. The browser's own one needs no dialog.
    const p = await start('pick'); await until(() => p.log.includes('ready')); p.log.length = 0;
    await p.evaluate(async () => {
      const root = await navigator.storage.getDirectory(), a = await (await root.getDirectoryHandle('kept', { create: true })).getDirectoryHandle('a', { create: true });
      const w = await (await a.getFileHandle('b.txt', { create: true })).createWritable(); await w.write('kept text'); await w.close();
      window.showDirectoryPicker = () => root.getDirectoryHandle('kept');
    });
    p.log.length = 0; await p.mouse.click(50, 50); await until(() => p.log.length); compare(kind, 'a folder is picked with access', p.log[0], 'picked\t/files/kept\t1');
    await sleep(200); await p.route('**/app.bundle', (r) => r.fulfill({ body: bundle('folder'), contentType: 'application/octet-stream' }));
    p.log.length = 0; await p.reload(); try { await until(() => p.log.at(-1) == 'end', 4000); } catch {}
    compare(kind, 'the folder is there again', p.out().split('\n').slice(-3).join('\n'), 'folder\t1\nkept text\nend');
    // As if the browser wanted to ask.
    await p.addInitScript(() => { const H = FileSystemHandle.prototype; let state = 'prompt'; H.queryPermission = async () => state; H.requestPermission = async () => state = 'granted'; });
    p.log.length = 0; await p.reload(); await until(() => p.log.some((l) => l == 'folder\t2')); await sleep(200); await p.mouse.click(50, 50);
    try { await until(() => p.log.at(-1) == 'end', 4000); } catch {}
    compare(kind, 'the folder is there after a click', p.out().split('\n').slice(-4).join('\n'), 'folder\t2\nfolder\t1\nkept text\nend');
    if (await p.err()) console.log(await p.err());
    await p.context().close();
  }
  {
    const p = await start('stream'), stream = () => p.evaluate(() => window.heard);
    await until(() => p.log.some((l) => l.startsWith('true'))); await sleep(500); compare(kind, 'audio stream waits for a click', p.out().replace(/^.*AudioContext was.*\n?/gm, ''), 'true\t0');
    await p.mouse.click(50, 50);
    try { await until(() => p.log.includes('played'), 8000); } catch {}
    await p.evaluate(() => { window.isOver = true; });
    const samples = (await stream()).map((x) => Math.round(x * 32768)).filter((x) => x), wrong = samples.findIndex((x, i) => x != i + 1);
    compare(kind, 'audio stream', p.out().split('\n').filter((l) => /true|played/.test(l)).join('\n'), 'true\t0\npaused\ttrue\ttrue\nflushed\ttrue\t0\nplayed');
    compare(kind, 'audio stream is heard whole', `${samples.length >= 30000} ${wrong < 0 || wrong >= 30000 ? 'in order' : `wrong at ${wrong}: ${samples.slice(wrong - 2, wrong + 3)}`}`, 'true in order');
    // As if another tab were shown: no frames.
    await p.evaluate(() => { Object.defineProperty(document, 'hidden', { get: () => true }); window.requestAnimationFrame = () => 0; document.dispatchEvent(new Event('visibilitychange')); });
    try { await until(() => p.log.includes('end'), 30000); } catch {}
    compare(kind, 'audio goes on in a hidden page', p.log.at(-1), 'end');
    if (await p.err()) console.log(await p.err());
    await p.context().close();
  }
  await b.close(); s.close();
}
console.log(failed ? failed + ' FAILED' : 'all ok'); process.exit(failed ? 1 : 0);
