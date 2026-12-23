// Take a screenshot of an app: shot.mjs <out dir> <png> [browser] [ms]
import { serve, launch, open, sleep } from './lib.mjs'; import path from 'node:path';
const [dir, png, kind, ms] = process.argv.slice(2);
const s = await serve(path.resolve(dir)), b = await launch(kind);
const p = await open(b, s.url); await sleep(+ms || 1500);
await p.screenshot({ path: png }); console.log(p.log.join('\n')); console.log('error:', await p.evaluate(() => document.getElementById('error')?.textContent));
await b.close(); s.close();
