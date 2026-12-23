// Parts of dist.sh.
//   dist.mjs js <cache> <undefined>   C source which refers to the functions written in JS which C code
//                                     can use: those in the C headers and in the list of undefined symbols
//   dist.mjs link <log> <output directory> <library directory>
//                                     write link.txt, from the link command of emcc
import fs from 'node:fs';
import path from 'node:path';
const args0 = process.argv.slice(3);
if (process.argv[2] == 'js') { writeReferences(...args0); process.exit(0); }
const [log, out, libdir] = args0;

function writeReferences(cache, undefinedFile) {
  const lists = fs.readdirSync(cache + '/symbol_lists').map((f) => `${cache}/symbol_lists/${f}`);
  lists.sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs);
  const list = JSON.parse(fs.readFileSync(lists[0], 'utf8'));
  const words = new Set(fs.readFileSync(undefinedFile, 'utf8').split('\n'));
  for (const d of ['', 'sys/', 'netinet/', 'arpa/', 'net/'])
    for (const f of fs.readdirSync(`${cache}/sysroot/include/${d}`))
      if (f.endsWith('.h') && f != 'emscripten.h')
        for (const m of fs.readFileSync(`${cache}/sysroot/include/${d}${f}`, 'utf8').matchAll(/[A-Za-z_]\w*/g)) words.add(m[0]);
  const names = (Array.isArray(list) ? list : Object.keys(list.deps ?? list))
    .filter((n) => words.has(n) && !/^(_Unwind|__cxa|__resumeException|llvm_eh|__gxx)/.test(n));
  console.log(names.map((n) => `extern void ${n}(void);`).join('\n'));
  console.log(`static void *const js_functions[] = {\n${names.map((n) => `  (void *)${n},`).join('\n')}\n};
// The linker must see a use of them.
void *const *volatile js_used;
__attribute__((constructor)) static void js_use(void) { js_used = js_functions; }`);
}
const line = fs.readFileSync(log, 'latin1').split('\n').filter((l) => /bin\/wasm-ld"? -o /.test(l)).pop();
if (!line) throw Error('no link command in the output of emcc');
const args = line.trim().split(/\s+/).slice(1);

const mod = await WebAssembly.compile(fs.readFileSync(out + '/web/app.wasm'));
// Functions of the web host and the C library must be there for app.js.
// Those of WebGPU only if the app uses it.
const skip = new Set(['memory', '__indirect_function_table']);
const libs = [], flags = [];
for (let i = 0; i < args.length; i++) {
  let a = args[i];
  if (a == '-o') i++;
  else if (a == '-z' || a == '-mllvm') flags.push(a, args[++i]);
  else if (a.startsWith('--export')) {
    if (a.startsWith('--export-table')) flags.push(a);
    else skip.add(a.split('=')[1]), flags.push(a);
  } else if (a.startsWith('-L') || /\.(so|o)$/.test(a)) ;
  else if (a.startsWith('-l') || a.endsWith('.a')) {
    const f = a.startsWith('-l') ? `${libdir}/lib${a.slice(2)}.a` : a;
    if (path.basename(f) == 'libluajit.a') continue;
    const name = path.basename(f).replace(/^(libemdawnwebgpu)-.*/, '$1.a');
    fs.copyFileSync(f, `${out}/sysroot/lib/wasm32-emscripten/${name}`);
    libs.push('sysroot/lib/wasm32-emscripten/' + name);
  } else flags.push(a);
}
for (const e of WebAssembly.Module.exports(mod))
  if (!skip.has(e.name)) flags.push(`--export-if-defined=${e.name}`);
fs.writeFileSync(out + '/imports.txt', WebAssembly.Module.imports(mod).map((i) => i.name + '\n').join(''));
fs.writeFileSync(out + '/link.txt',
  [...flags, '--allow-undefined-file=imports.txt', 'lib/web.o', 'lib/libluajit.a', ...libs].join('\n') + '\n');
