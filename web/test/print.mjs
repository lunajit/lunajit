// Run an app until it prints a line that starts with "done", and print what it printed.
// print.mjs <out dir> [browser] [png]
import { serve, launch, open, sleep } from './lib.mjs'; import path from 'node:path';
const [dir, kind = 'software', png] = process.argv.slice(2);
const s = await serve(path.resolve(dir)), b = await launch(kind), p = await open(b, s.url);
const error = () => p.evaluate(() => document.getElementById('error')?.textContent);
let e; for (let i = 0; i < 300 && !p.log.some((l) => l.startsWith('done')) && !(e = await error()); i++) await sleep(100);
await sleep(200); if (png) await p.screenshot({ path: png });
const lines = p.log.filter((l) => !/wasm streaming|MIME|falling back/i.test(l));
console.log(lines.join('\n')); if (e = await error()) console.log('ERROR ' + e);
await b.close(); s.close(); process.exit(e || !lines.some((l) => l == 'done, 0 failed') ? 1 : 0);
