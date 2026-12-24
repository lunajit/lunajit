// Send input to winit-web's test app and compare the events it prints: winit.mjs <out dir> [browser]
import { serve, launch, open, sleep, until } from './lib.mjs'; import path from 'node:path';
const [dir, kind = 'software'] = process.argv.slice(2);
const s = await serve(path.resolve(dir)), b = await launch(kind);
let failed = 0, seen = 0;
const p = await open(b, s.url, { hasTouch: true, deviceScaleFactor: 2 });
const lines = () => p.log.filter((l) => !/wasm streaming|MIME|falling back|WebGPU|GPU/i.test(l));
async function expect(name, want, act) {
  seen = lines().length; if (act) await act();
  await sleep(250); const got = lines().slice(seen).join('\n');
  const ok = got == want; failed += !ok; console.log((ok ? 'ok ' : 'FAILED ') + name + (ok ? '' : `\n--- got\n${got}\n--- expected\n${want}\n---`));
}
const equal = (name, got, want) => { const ok = got === want; failed += !ok; console.log((ok ? 'ok ' : 'FAILED ') + name + (ok ? '' : `: ${got}, not ${want}`)); };
await until(() => lines().length >= 2);
equal('start', lines().slice(0, 2).join(), 'create,map'); await p.locator('canvas').focus(); await sleep(200);
equal('title', await p.title(), 'winit tests');
const m = p.mouse, k = p.keyboard;
await expect('mouse move', 'mouseMove x=20 y=40', () => m.move(10, 20));
await expect('left button', 'mouseMove x=20 y=40\nmousePress x=20 y=40 button=1\nmouseRelease x=20 y=40 button=1', async () => { await m.down(); await sleep(60); await m.up(); });
await expect('second button while the first is down', 'mouseMove x=20 y=40\nmousePress x=20 y=40 button=1\nmouseMove x=20 y=40\nmousePress x=20 y=40 button=3\nmouseMove x=20 y=40\nmouseRelease x=20 y=40 button=1\nmouseRelease x=20 y=40 button=3',
  async () => { await m.down(); await sleep(60); await m.down({ button: 'right' }); await sleep(60); await m.up(); await sleep(60); await m.up({ button: 'right' }); });
await expect('both within a frame', 'mouseMove x=20 y=40\nmousePress x=20 y=40 button=1\nmouseMove x=20 y=40\nmousePress x=20 y=40 button=2\nmouseMove x=20 y=40\nmouseRelease x=20 y=40 button=2\nmouseRelease x=20 y=40 button=1',
  () => p.evaluate(() => { for (const [t, button, buttons] of [['down', 0, 1], ['move', 1, 5], ['move', 1, 1], ['up', 0, 0]]) canvas.dispatchEvent(new PointerEvent('pointer' + t, { pointerType: 'mouse', pointerId: 1, clientX: 10, clientY: 20, button, buttons })); }));
// Playwright divides the distance by the scale of the page: this is 100 pixels, a notch.
await expect('wheel', 'mouseScroll x=20 y=40 dx=-0.5 dy=1', () => m.wheel(-100, 200));
await expect('letter', 'keyPress key=a text=a\nkeyRelease key=a', () => k.press('a'));
await expect('letter with shift', 'keyPress key=left-shift shift\nkeyPress key=a text=A shift\nkeyRelease key=a shift\nkeyRelease key=left-shift', async () => { await k.down('ShiftLeft'); await k.press('KeyA'); await k.up('ShiftLeft'); });
await expect('space', 'keyPress key=space text= \nkeyRelease key=space', () => k.press('Space'));
await expect('named keys', 'keyPress key=return\nkeyRelease key=return\nkeyPress key=page-up\nkeyRelease key=page-up', async () => { await k.press('Enter'); await k.press('PageUp'); });
await expect('repeated', 'keyPress key=left\nkeyPress key=left repeated=true\nkeyRelease key=left', async () => { await k.down('ArrowLeft'); await k.down('ArrowLeft'); await k.up('ArrowLeft'); });
await expect('a character of two bytes', 'keyPress key=ä text=ä', () => p.evaluate(() => window.dispatchEvent(new KeyboardEvent('keydown', { code: 'Quote', key: 'ä' }))));
await expect('a dead key', '', () => p.evaluate(() => window.dispatchEvent(new KeyboardEvent('keydown', { code: 'Equal', key: 'Dead' }))));
await expect('cursor', 'keyPress key=f1\nkeyRelease key=f1', () => k.press('F1')); equal('cursor on the page', await p.evaluate(() => canvas.style.cursor), 'pointer');
const prevented = (code, more) => p.evaluate(([code, more]) => {
  const e = new KeyboardEvent('keydown', { code, key: '', cancelable: true, ctrlKey: true, ...more });
  return !window.dispatchEvent(e);
}, [code, more]);
equal('shortcuts the program has', (await Promise.all([prevented('KeyS'), prevented('KeyZ', { shiftKey: true }), prevented('KeyA')])).join(), 'true,true,true');
equal('shortcuts the browser keeps', (await Promise.all([prevented('KeyR'), prevented('KeyV'), prevented('KeyS', { shiftKey: true }), prevented('KeyS', { altKey: true }), prevented('F12', { ctrlKey: false })])).join(), 'false,false,false,false,false');
await sleep(200);
await expect('copy', 'keyPress key=f2\ncopied copied ä\nkeyRelease key=f2', () => k.press('F2'));
await expect('paste', 'keyPress key=v ctrl\npasted from outside', () => p.evaluate(() => {
  window.dispatchEvent(new KeyboardEvent('keydown', { code: 'KeyV', key: 'v', ctrlKey: true }));
  const d = new DataTransfer(); d.setData('text/plain', 'from outside'); window.dispatchEvent(new ClipboardEvent('paste', { clipboardData: d })); }));
await expect('resize', 'resize 1000x600', () => p.setViewportSize({ width: 500, height: 300 }));
await expect('tap', 'touchStart x=100 y=60\ntouchEnd x=100 y=60\nmouseMove x=100 y=60 touch=true\nmousePress x=100 y=60 button=1 touch=true\nmouseRelease x=100 y=60 button=1 touch=true\nmouseLeave', () => p.touchscreen.tap(50, 30));
// Up and down is a scroll, and it goes on when the finger is lifted.
seen = lines().length;
const cdp = await p.context().newCDPSession(p), touch = (type, y) => cdp.send('Input.dispatchTouchEvent', { type, touchPoints: type == 'touchEnd' ? [] : [{ x: 50, y, id: 7 }] });
await touch('touchStart', 200); for (let y = 190; y >= 100; y -= 10) { await touch('touchMove', y); await sleep(16); } await touch('touchEnd', 100); await sleep(60);
const n = lines().length; await sleep(300);
const got = lines().slice(seen); equal('swipe scrolls', got.some((l) => /^mouseScroll x=100 y=400 dx=0 dy=\S+ pixels=true$/.test(l)), true);
equal('swipe presses nothing', got.some((l) => l.startsWith('mousePress')), false); equal('swipe goes on', lines().length > n, true); await sleep(2500);
// Nothing happens while nothing happens.
const stats = async () => { seen = lines().length; await k.press('F3'); await sleep(200); return lines().slice(seen).find((l) => l.startsWith('redraws')); };
const one = (await stats()).match(/\d+/g).map(Number); await sleep(600); const two = (await stats()).match(/\d+/g).map(Number);
equal('waits without redraws', two[0], one[0]); equal('waits without turns', two[1] - one[1] <= 2, true);
await k.press('F4'); await sleep(500); seen = lines().length; await k.press('F5'); await sleep(200);
equal('one turn for a timer', lines().slice(seen).includes('timer turns 2'), true);
await expect('exit', 'keyPress key=escape\ndone', () => k.down('Escape'));
equal('error', await p.evaluate(() => document.getElementById('error')?.textContent), undefined);
await b.close(); s.close(); console.log(`done, ${failed} failed`); process.exit(failed ? 1 : 0);
