// Load the bundle, a tar file with or without gzip, into the file system.
Module['canvas'] = document.getElementById('canvas');
Module['preRun'] = () => {
  // The files of the user. They are read from IndexedDB before the program starts and written back
  // after every change. A private window may not have it: then they last as long as the page.
  addRunDependency('data');
  FS.mkdir('/data');
  FS.mount(IDBFS, { autoPersist: true }, '/data');
  FS.syncfs(true, (e) => {
    if (e) { console.warn('files in /data are not kept: ' + e); FS.unmount('/data'); }
    removeRunDependency('data');
  });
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
Module['onAbort'] = (e) => webError('aborted: ' + e);
