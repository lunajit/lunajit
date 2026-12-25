// Load the bundle, a tar file with or without gzip, into the file system.
// The same file is what a worker of the program runs, see web_worker(). There is no page in one.
var webIsWorker = !self['document'];
// What the other side has sent, and what to call when there is more. The first message is the program.
var webInbox = [], webWake = null;
if (webIsWorker) self.onmessage = (e) => { webInbox.push(e.data); webWake?.(); };
else Module['canvas'] = document.getElementById('canvas');
// The program gets to know that there is no adapter, instead of an exception in its request for one.
if (!webIsWorker && !navigator['gpu']) Object.defineProperty(navigator, 'gpu', { value: { 'requestAdapter': async () => null } });
// Finding one takes the browser a while, and only the first time, and opening the device takes as long
// again. The browser can do both while the program loads and starts. What it will ask for is what it asked
// for the last time. If it asks for something else, it gets that, and the device is closed.
var gpuAsked = null;
if (!webIsWorker && self['GPUAdapter']) {
  let gpu = navigator['gpu'], key = 'gpu:' + location.pathname, last = null, device = null;
  let ask = gpu['requestAdapter'].bind(gpu), text = (value) => JSON.stringify(value) || '{}';
  try { last = JSON.parse(self['localStorage'].getItem(key)); } catch (_) {}
  let early = ask(last ? JSON.parse(last[0]) : { 'powerPreference': 'high-performance' });
  if (last) {
    device = early.then((adapter) => adapter['requestDevice'](JSON.parse(last[1])));
    device.catch(() => {});
    // The request can only be sent while the program is not running yet. It does not wait for long.
    gpuAsked = Promise.race([early, new Promise((resolve) => setTimeout(resolve, 150))]);
  }
  early.catch(() => {});
  gpu['requestAdapter'] = async (options) => {
    delete gpu['requestAdapter'];
    let isSame = last && text(options) == last[0], adapter = await (isSame ? early : ask(options));
    if (!adapter) return adapter;
    let open = adapter['requestDevice'].bind(adapter);
    adapter['requestDevice'] = async (descriptor) => {
      delete adapter['requestDevice'];
      let asked = [text(options), text(descriptor)];
      try { self['localStorage'].setItem(key, JSON.stringify(asked)); } catch (_) {}
      if (isSame && asked[1] == last[1]) return device;
      if (device) device.then((unused) => unused['destroy'](), () => {});
      // An adapter opens a single device.
      return isSame ? (await ask(options))['requestDevice'](descriptor) : open(descriptor);
    };
    return adapter;
  };
}
var webKeepFiles = () => {
  // The files of the user. They are read from IndexedDB before the program starts and written back
  // after every change. A private window may not have it: then they last as long as the page.
  addRunDependency('data');
  var mount = FS.mount(IDBFS, { autoPersist: true }, '/data').mount;
  // IDBFS compares the files with the stored ones, and deletes those which it does not have. This is wrong
  // while they are loaded, and if another page of the app has written them. So this one stores what has
  // changed since it was loaded or stored. It does so in a single step, as the page may be closed any time.
  var stored = null, isQueued = false;
  var changes = (f) => IDBFS.getLocalSet(mount, (e, local) => { if (!e) f(local.entries); });
  var save = () => {
    isQueued = false;
    if (!stored) return;
    changes((entries) => {
      var put = [...entries].filter(([name, e]) => stored.get(name) !== +e['timestamp']);
      var gone = [...stored.keys()].filter((name) => !entries.has(name));
      if (!put.length && !gone.length) return;
      var before = stored, now = Date.now();
      try {
        var t = IDBFS.dbs.get('/data').transaction(['FILE_DATA'], 'readwrite'), store = t.objectStore('FILE_DATA');
        t.onabort = (e) => { stored = before; console.warn('files in /data were not saved: ' + t.error); };
        for (var [name] of put) IDBFS.loadLocalEntry(name, (e, entry) => { if (!e) store.put(entry, name); });
        gone.forEach((name) => store.delete(name));
        t.commit?.();
        // The time of a file has milliseconds: it may be written again in this one.
        stored = new Map([...entries].map(([name, e]) => [name, +e['timestamp'] < now ? +e['timestamp'] : NaN]));
      } catch (e) { console.warn('files in /data were not saved: ' + e); }
    });
  };
  IDBFS.queuePersist = () => {
    if (!isQueued && stored) isQueued = true, queueMicrotask(save);
  };
  // Files which are still open.
  for (var name of ['visibilitychange', 'pagehide']) addEventListener(name, save, true);
  FS.syncfs(true, (e) => {
    if (e) { console.warn('files in /data are not kept: ' + e); FS.unmount('/data'); }
    else changes((entries) => { stored = new Map([...entries].map(([name, e]) => [name, +e['timestamp']])); });
    removeRunDependency('data');
  });
};
Module['preRun'] = () => {
  if (gpuAsked) {
    addRunDependency('gpu');
    let start = () => removeRunDependency('gpu');
    gpuAsked.then(start, start);
  }
  FS.mkdir('/data');
  if (webIsWorker) {
    // Its files are its own, and gone with it.
    addRunDependency('start');
    let start = () => {
      webWake = null;
      FS.writeFile('/worker.lua', webInbox.shift());
      removeRunDependency('start');
    };
    if (webInbox.length) start(); else webWake = start;
  } else webKeepFiles();
  addRunDependency('bundle');
  (async () => {
    var r = await fetch('app.bundle', { credentials: 'same-origin' });
    if (!r.ok) throw Error('cannot load app.bundle: HTTP status ' + r.status);
    var b = new Uint8Array(await r.arrayBuffer());
    if (b[0] == 0x1f && b[1] == 0x8b)
      b = new Uint8Array(await new Response(new Blob([b]).stream().pipeThrough(new DecompressionStream('gzip'))).arrayBuffer());
    var str = (p, n) => new TextDecoder().decode(b.subarray(p, p + n)).split('\0')[0];
    for (var p = 0; b[p];) {
      var name = str(p, 100), prefix = str(p + 345, 155), size = parseInt(str(p + 124, 12), 8);
      if (prefix) name = prefix + '/' + name;
      if (b[p + 156] == 48) {  // Regular file.
        name = '/app/' + name;
        FS.mkdirTree(name.slice(0, name.lastIndexOf('/')));
        FS.writeFile(name, b.subarray(p + 512, p + 512 + size));
      }
      p += 512 + (size + 511 & ~511);
    }
    removeRunDependency('bundle');
  })().catch((e) => webError(String(e)));
};
// What a program prints goes to the console. One which ends without waiting for a frame never had
// a chance to draw: then the page shows its output.
var webLines = null;
Module['print'] = (s) => { console.log(s); webLines?.push(s); };
Module['printErr'] = (s) => { console.error(s); webLines?.push(s); };
Module['onAbort'] = (e) => webError('aborted: ' + e);
