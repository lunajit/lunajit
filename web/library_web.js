// Browser side of web.c.
addToLibrary({
  $webDead: false,

  // Show an error on top of the page and stop the app.
  $webError__deps: ['$webDead'],
  $webError: (msg) => {
    if (webDead) return;
    webDead = true;
    console.error(msg);
    var e = document.createElement('pre');
    e.id = 'error';
    e.textContent = msg;
    e.style.cssText = 'position:fixed;inset:0;margin:0;padding:1.5em;overflow:auto;z-index:9999;' +
      'white-space:pre-wrap;font:14px/1.5 monospace;color:#fdd;background:#300e';
    document.body.append(e);
  },

  // The program has ended.
  $webDone__deps: ['$webDead', 'fflush', '$FS'],
  $webDone: () => {
    if (webDead) return;
    // The last line may not have an end.
    _fflush(0);
    for (var i of [1, 2]) try { FS.streams[i].stream_ops.fsync(FS.streams[i]); } catch (_) {}
    if (!webLines?.length) return;
    var e = document.createElement('pre');
    e.id = 'output';
    e.textContent = webLines.join('\n');
    e.style.cssText = 'position:fixed;inset:0;margin:0;padding:1.5em;overflow:auto;' +
      'white-space:pre-wrap;font:14px/1.5 monospace;color:#ddd;background:#111';
    document.body.append(e);
  },

  // Exceptions which are not Lua errors: exit() and crashes.
  $webCatch__deps: ['$webError', '$webDone', 'web_crash', '$stringToNewUTF8', '$UTF8ToString'],
  $webCatch: (e) => {
    if (e instanceof ExitStatus) {
      webDone();
      if (e.status) console.error('the program ended with the exit code ' + e.status);
      return void (webDead = true);
    }
    var msg = e && e.stack || String(e);
    if (e instanceof WebAssembly.RuntimeError) {
      try { msg = UTF8ToString(_web_crash(stringToNewUTF8('crash: ' + e.message))) + '\n\n' + msg; } catch (_) {}
    }
    if (e instanceof WebAssembly.Exception) msg = 'a C++ exception which nothing caught';
    webError(msg);
  },

  web_js_error__deps: ['$webError', '$UTF8ToString'],
  web_js_error: (msg) => webError(UTF8ToString(msg)),

  web_js_scale: () => devicePixelRatio,

  web_js_title__deps: ['$UTF8ToString'],
  web_js_title: (s) => { document.title = UTF8ToString(s); },
  web_js_cursor__deps: ['$UTF8ToString'],
  web_js_cursor: (s) => { Module['canvas'].style.cursor = UTF8ToString(s); },
  // The browser only allows this shortly after a click or a key.
  web_js_lock: (on) => {
    if (on) Promise.resolve(Module['canvas'].requestPointerLock()).catch(() => {});
    else document.exitPointerLock();
  },
  $webText: 'null',
  $webCopied: 'null',  // What the browser did not let the program copy: it can still paste that itself.
  web_js_copy__deps: ['$webText', '$webCopied', '$UTF8ToString'],
  web_js_copy: (s) => {
    var text = webText = webCopied = UTF8ToString(s);
    navigator.clipboard?.writeText(text).then(() => { if (webCopied == text) webCopied = null; }, () => {});
  },
  web_js_pasted__deps: ['$webText', '$stringToNewUTF8'],
  web_js_pasted: () => webText ? stringToNewUTF8(webText) : 0,

  // A stream is a list of buffers, each of which starts where the last one ends. They are timed by the
  // browser, so what was written plays on while the program is busy. Streams of the same rate share a
  // context: a program may have one for every sound.
  $webStreams: 'new Map()',
  $webContexts: 'new Map()',
  $webStreamId: 0,
  $webAudioContext__deps: ['$webContexts', '$webStreams'],
  $webAudioContext: (rate) => {
    if (!webContexts.size) {
      // Only these may start sound. A phone counts the end of a touch.
      for (var name of ['pointerdown', 'pointerup', 'keydown']) addEventListener(name, () => {
        for (var stream of webStreams.values()) if (stream.context.state != 'running') stream.context.resume().catch(() => {});
      }, true);
    }
    var context = webContexts.get(rate);
    if (!context) {
      // The rate of the samples, or every buffer would be resampled by itself.
      try { context = new AudioContext({ sampleRate: rate }); } catch (_) { context = new AudioContext(); }
      webContexts.set(rate, context);
    }
    if (context.state != 'running') context.resume().catch(() => {});
    return context;
  },
  // Seconds which are left to play.
  $webQueued: (stream) => stream.isPaused ? stream.left : Math.max(0, stream.end - stream.context.currentTime),
  // Play a buffer after the others, without its first seconds.
  $webSchedule: (stream, buffer, skip) => {
    var context = stream.context, now = context.currentTime;
    // A little later than now, which may be over before the browser gets to it.
    if (stream.end <= now) stream.end = now + 0.02;
    var node = context.createBufferSource(), part = { buffer, node, from: stream.end - skip };
    node.buffer = buffer;
    node.connect(context.destination);
    node.start(stream.end, skip);
    stream.end = part.from + buffer.duration;
    stream.parts.push(part);
    node.onended = () => {
      node.disconnect();
      var i = stream.parts.indexOf(part);
      if (i >= 0) stream.parts.splice(i, 1);
    };
  },
  // Stop what plays, now or at a time.
  $webSilence: (stream, time) => {
    var parts = stream.parts;
    stream.parts = [];
    for (let { node } of parts) if (node) {
      node.onended = () => node.disconnect();
      node.stop(time || 0);
    }
    return parts;
  },

  web_js_audio_open__deps: ['$webStreams', '$webStreamId', '$webAudioContext'],
  web_js_audio_open: (rate, channels) => {
    try {
      var context = webAudioContext(rate);
      context.createBuffer(channels, 1, rate);  // Fails if the browser cannot play this.
      webStreams.set(++webStreamId, { context, rate, channels, parts: [], end: 0, left: 0, isPaused: false });
      return webStreamId;
    } catch (e) {
      console.warn('no audio output: ' + e);
      return 0;
    }
  },
  web_js_audio_close__deps: ['$webStreams', '$webContexts', '$webSilence'],
  web_js_audio_close: (id) => {
    var stream = webStreams.get(id);
    if (!stream) return;
    webSilence(stream);
    webStreams.delete(id);
    // Lets the device sleep, but not between two sounds.
    setTimeout(() => {
      for (var other of webStreams.values()) if (other.context == stream.context) return;
      stream.context.suspend().catch(() => {});
    }, 1000);
  },
  web_js_audio_write__deps: ['$webStreams', '$webSchedule'],
  web_js_audio_write: (id, samples, frames) => {
    var stream = webStreams.get(id);
    if (!stream) return;
    var { channels, rate } = stream, buffer = stream.context.createBuffer(channels, frames, rate);
    for (var channel = 0; channel < channels; channel++) {
      var data = buffer.getChannelData(channel);
      for (var i = 0, p = (samples >> 1) + channel; i < frames; i++, p += channels) data[i] = HEAP16[p] / 32768;
    }
    if (stream.isPaused) {
      stream.parts.push({ buffer, node: null, from: 0 });
      stream.left += buffer.duration;
    } else {
      webSchedule(stream, buffer, 0);
    }
  },
  web_js_audio_avail__deps: ['$webStreams', '$webQueued'],
  web_js_audio_avail: (id) => {
    var stream = webStreams.get(id);
    // Enough for a program that is slow at times, and little enough to be heard soon. Nobody sees or hears a page which
    // is not visible react, and its frames may be a second apart.
    return stream ? Math.max(0, Math.round(((document.hidden ? 3 : 0.4) - webQueued(stream)) * stream.rate)) : 0;
  },
  web_js_audio_delay__deps: ['$webStreams', '$webQueued'],
  web_js_audio_delay: (id) => {
    var stream = webStreams.get(id);
    return stream ? Math.round(webQueued(stream) * stream.rate) : 0;
  },
  web_js_audio_pause__deps: ['$webStreams', '$webSchedule', '$webSilence'],
  web_js_audio_pause: (id, on) => {
    var stream = webStreams.get(id);
    if (!stream || stream.isPaused == !!on) return;
    stream.isPaused = !!on;
    if (on) {
      // The browser is ahead of the time it says. So this ends a little later, at a time which both know.
      var rate = stream.context.sampleRate, end = Math.round((stream.context.currentTime + 0.02) * rate) / rate;
      var parts = webSilence(stream, end).filter((part) => part.from + part.buffer.duration > end);
      stream.left = Math.max(0, stream.end - end);
      stream.skip = parts.length ? Math.max(0, end - parts[0].from) : 0;
      stream.parts = parts.map((part) => ({ buffer: part.buffer, node: null, from: 0 }));
    } else {
      stream.end = 0;
      webSilence(stream).forEach((part, i) => webSchedule(stream, part.buffer, i ? 0 : stream.skip));
      stream.skip = 0;
    }
  },
  web_js_audio_flush__deps: ['$webStreams', '$webSilence'],
  web_js_audio_flush: (id) => {
    var stream = webStreams.get(id);
    if (!stream) return;
    webSilence(stream);
    stream.end = stream.left = stream.skip = 0;
  },

  web_js_open__deps: ['$UTF8ToString'],
  web_js_open: (url) => { window.open(UTF8ToString(url), '_blank', 'noopener'); },

  web_js_save__deps: ['$UTF8ToString'],
  web_js_save: (name, data, size) => {
    var link = document.createElement('a'), url = URL.createObjectURL(new Blob([HEAPU8.slice(data, data + size)]));
    link.href = url;
    link.download = UTF8ToString(name);
    link.click();
    setTimeout(() => URL.revokeObjectURL(url), 60000);
  },

  // Files of the user are read a block at a time, when the program does so. It cannot wait, so it takes a
  // request which does not return before the block is there.
  $webBlocks: 'new Map()',
  $webKeepBlock__deps: ['$webBlocks'],
  $webKeepBlock: (key, block) => {
    webBlocks.set(key, block);
    // 16 MB of them. The oldest one is the first.
    for (var old of webBlocks.keys()) if (webBlocks.size > 256 && old != key) webBlocks.delete(old);
      else break;
  },
  // A program which goes through many files, such as one which reads the tags of all music, would wait for
  // each of them. So the browser reads the next ones meanwhile, and those are there when it has had a turn.
  // They all get read at the same places: the start, and the end if that was wanted, too.
  $webAhead: '{ opened: [], last: null, starts: 0, ends: 0, asked: new Set() }',
  $webReadAhead__deps: ['$webAhead', '$webBlocks', '$webKeepBlock'],
  $webReadAhead: (node, index) => {
    var BLOCK = 65536, FILES = 64, list = node.webList, at = node.webAt;
    if (webAhead.last != node) {
      // Only if it has opened several within a second. Playing one after the other is not that.
      var now = performance.now(), before = webAhead.last;
      webAhead.opened.push(now);
      if (webAhead.opened.length > 5) webAhead.opened.shift();
      if (!before || before.webList != list || before.webAt > at) webAhead.starts = webAhead.ends = 0;
      webAhead.last = node;
    }
    if (webAhead.opened.length < 5 || performance.now() - webAhead.opened[0] > 1000) return;
    var end = (one) => Math.floor(Math.max(0, one.usedBytes - 1) / BLOCK), isEnd = index && index == end(node);
    if (index && !isEnd) return;
    var next = Math.max(at + 1, isEnd ? webAhead.ends : webAhead.starts), stop = Math.min(list.length, at + 1 + FILES);
    // Several at once, as each one has to look for what there is to do.
    if (stop - next < FILES / 4 && stop < list.length) return;
    for (; next < stop; next++) {
      let one = list[next], place = isEnd ? end(one) : 0, key = one.id + ':' + place;
      if (webBlocks.has(key) || webAhead.asked.has(key)) continue;
      webAhead.asked.add(key);
      one.webFile.slice(place * BLOCK, (place + 1) * BLOCK).arrayBuffer().then((b) => {
        if (b.byteLength) webKeepBlock(key, new Uint8Array(b));
      }, () => {}).then(() => webAhead.asked.delete(key));
    }
    if (isEnd) webAhead.ends = next;
    else webAhead.starts = next;
  },
  $webReadFile__deps: ['$webBlocks', '$webKeepBlock', '$webReadAhead'],
  $webReadFile: (node, buffer, offset, length, position) => {
    var BLOCK = 65536, end = Math.min(position + length, node.usedBytes), done = 0;
    for (var p = position; p < end;) {
      var index = Math.floor(p / BLOCK), key = node.id + ':' + index, block = webBlocks.get(key);
      webReadAhead(node, index);
      if (!block) {
        // More of them at once for a program which reads on.
        var count = node.webNext == index ? 8 : 1, from = index * BLOCK;
        var url = URL.createObjectURL(node.webFile.slice(from, from + count * BLOCK)), request = new XMLHttpRequest();
        try {
          request.open('GET', url, false);
          request.overrideMimeType('text/plain; charset=x-user-defined');
          request.send();
        } catch (_) {
          break;  // It is gone, or was changed.
        } finally {
          URL.revokeObjectURL(url);
        }
        var text = request.responseText;
        if (!text.length) break;
        for (var i = 0; i * BLOCK < text.length; i++) {
          var part = new Uint8Array(Math.min(BLOCK, text.length - i * BLOCK));
          for (var j = 0; j < part.length; j++) part[j] = text.charCodeAt(i * BLOCK + j);
          webKeepBlock(node.id + ':' + (index + i), part);
        }
        node.webNext = index + i;
        block = webBlocks.get(key);
      }
      var at = p - index * BLOCK, n = Math.min(end - p, block.length - at);
      if (n <= 0) break;
      buffer.set(block.subarray(at, at + n), offset + done);
      p += n;
      done += n;
    }
    return done;
  },
  // Put files into the file system: a list of paths and files.
  $webMount__deps: ['$FS', '$MEMFS', '$webReadFile'],
  $webMount: (path, files) => {
    var remove = (name) => {
      if (!FS.analyzePath(name).exists) return;
      FS.chmod(name, 511);
      if (!FS.isDir(FS.stat(name).mode)) return FS.unlink(name);
      for (var child of FS.readdir(name)) if (child != '.' && child != '..') remove(name + '/' + child);
      FS.rmdir(name);
    };
    remove(path);
    var folders = new Set(), list = [];
    var folder = (name) => {
      if (folders.has(name)) return;
      FS.mkdirTree(name);
      folders.add(name);
    };
    for (var [name, file] of files) {
      var full = name ? path + '/' + name : path, slash = full.lastIndexOf('/');
      folder(full.slice(0, slash));
      var node = FS.createFile(full.slice(0, slash), full.slice(slash + 1), {}, true, false);
      node.webFile = file;
      node.webList = list;
      node.webAt = list.push(node) - 1;
      node.usedBytes = file.size;
      node.atime = node.mtime = node.ctime = file.lastModified;
      node.stream_ops = {
        llseek: MEMFS.stream_ops.llseek,
        read: (stream, buffer, offset, length, position) => webReadFile(stream.node, buffer, offset, length, position),
      };
    }
    if (!files.length) folder(path);
    // Nothing can be written there: the user would never see it.
    for (var one of folders) if (one.startsWith(path)) FS.chmod(one, 365);
    return path;
  },
  // All files below a folder which the browser gave access to.
  $webMountFolder__deps: ['$webMount'],
  $webMountFolder: async (handle) => {
    var files = [];
    var walk = async (folder, prefix) => {
      var waiting = [];
      for await (var [name, child] of folder['entries']()) {
        if (name[0] == '.') continue;
        let path = prefix + name;
        if (child['kind'] == 'directory') waiting.push(walk(child, path + '/'));
        // One that is gone by now is not there.
        else waiting.push(child['getFile']().then((file) => files.push([path, file]), () => {}));
      }
      await Promise.all(waiting);
    };
    await walk(handle, '');
    return webMount('/files/' + (handle['name'] || 'folder'), files);
  },
  // The folders of earlier visits. Only some browsers let a page keep access to one: they are in a database,
  // by path.
  $webFolders: 'new Map()',
  $webFolderStore: (f) => new Promise((resolve, reject) => {
    var request = indexedDB.open('web-folders', 1);
    request.onupgradeneeded = () => request.result.createObjectStore('folders');
    request.onerror = () => reject(request.error);
    request.onsuccess = () => {
      var db = request.result, t = db.transaction('folders', 'readwrite'), result = f(t.objectStore('folders'));
      t.oncomplete = () => { db.close(); resolve(result.result); };
      t.onerror = t.onabort = () => { db.close(); reject(t.error); };
    };
  }),
  $webRestoreFolders__deps: ['$webFolders', '$webFolderStore', '$webMountFolder'],
  $webRestoreFolders: async () => {
    if (!window['showDirectoryPicker']) return;
    for (var handle of await webFolderStore((store) => store.getAll())) webFolders.set('/files/' + handle['name'], handle);
    if (!webFolders.size) return;
    var mount = async (ask) => {
      for (var [path, handle] of webFolders) {
        var state = await handle[ask ? 'requestPermission' : 'queryPermission']({ 'mode': 'read' });
        if (state != 'granted') continue;
        await webMountFolder(handle);
        webFolders.delete(path);
      }
    };
    await mount(false);
    if (!webFolders.size) return;
    var ask = () => {
      for (var name of ['pointerup', 'keydown']) removeEventListener(name, ask, true);
      mount(true).catch((e) => console.warn('a folder is not available: ' + e));
    };
    for (var name of ['pointerup', 'keydown']) addEventListener(name, ask, true);
  },

  $webPath: 'undefined',  // What was picked: undefined while the user does, or if there is nothing to say.
  $webPicking: 0,
  web_js_pick__deps: ['$webPath', '$webPicking', '$webMount', '$webMountFolder', '$webFolders', '$webFolderStore', '$UTF8ToString'],
  web_js_pick: (folder, types) => {
    var pick = ++webPicking, answer = (path) => {
      input?.remove();
      if (pick == webPicking) webPath = path;
    }, input;
    webPath = undefined;
    if (folder && window['showDirectoryPicker']) {
      window['showDirectoryPicker']({ 'mode': 'read' }).then(async (handle) => {
        var path = await webMountFolder(handle);
        webFolders.delete(path);
        await webFolderStore((store) => store.put(handle, path)).catch(() => {});
        answer(path);
      }).catch((e) => {
        if (e.name != 'AbortError') console.warn('the folder could not be opened: ' + e);
        answer('');
      });
      return;
    }
    input = document.createElement('input');
    var isFolder = folder && 'webkitdirectory' in input;
    input.type = 'file';
    input['webkitdirectory'] = isFolder;
    input.multiple = !!folder;
    if (types && !isFolder) input.accept = UTF8ToString(types);
    input.addEventListener('cancel', () => answer(''));
    input.addEventListener('change', () => {
      var files = [...input.files], name = isFolder && files[0]?.webkitRelativePath.split('/')[0];
      if (!files.length) return answer('');
      if (!folder) return answer(webMount('/files/' + files[0].name, [['', files[0]]]));
      answer(webMount('/files/' + (name || 'Picked files'), files.map((file) =>
        [isFolder ? file.webkitRelativePath.slice(name.length + 1) : file.name, file]).filter(([path]) => !/(^|\/)\./.test(path))));
    });
    // Safari forgets one which is not in the page.
    input.hidden = true;
    document.body.append(input);
    input.click();
  },
  web_js_picked__deps: ['$webPath', '$stringToUTF8', '$lengthBytesUTF8'],
  web_js_picked: (path, size) => {
    if (webPath === undefined) return -1;
    var length = lengthBytesUTF8(webPath);
    stringToUTF8(webPath, path, size);
    webPath = '';
    return length;
  },
  web_js_folder__deps: ['$webFolders', '$FS', '$UTF8ToString'],
  web_js_folder: (path) => {
    path = UTF8ToString(path);
    return webFolders.has(path) ? 2 : +FS.analyzePath(path).exists;
  },

  $webRequests: 'new Map()',
  $webRequestId: 0,
  web_js_fetch__deps: ['$webRequests', '$webRequestId', '$UTF8ToString', '$stringToNewUTF8', 'malloc'],
  web_js_fetch: (method, url, headers, body, size, timeout) => {
    var stop = new AbortController();
    var r = { stop, isDone: 0, status: 0, size: 0, total: 0, body: 0, headers: 0, isEnded: false };
    var timer = setTimeout(() => stop.abort(new Error('timed out')), timeout || 30000);
    webRequests.set(++webRequestId, r);
    method = UTF8ToString(method);
    var options = { method, signal: stop.signal, headers: new Headers() };
    if (body && method != 'GET' && method != 'HEAD') options.body = HEAPU8.slice(body, body + size);
    (async () => {
      for (var line of UTF8ToString(headers).split('\n')) {
        var colon = line.indexOf(':');
        // The browser sends some of them itself, and refuses others.
        if (colon > 0) try { options.headers.append(line.slice(0, colon), line.slice(colon + 1).trim()); } catch (_) {}
      }
      var response = await fetch(UTF8ToString(url), options), parts = [], part;
      r.total = +response.headers.get('content-length') || 0;
      var reader = response.body?.getReader();
      while (reader && !(part = await reader.read()).done) {
        parts.push(part.value);
        r.size += part.value.length;
      }
      if (r.isEnded) return;
      r.body = _malloc(r.size + 1);
      var p = r.body;
      for (part of parts) {
        HEAPU8.set(part, p);
        p += part.length;
      }
      HEAPU8[p] = 0;
      r.headers = stringToNewUTF8([...response.headers].map(([name, value]) => name + ': ' + value).join('\n'));
      r.status = response.status;
    })().catch((e) => {
      if (!r.isEnded) r.headers = stringToNewUTF8(String(e.message || e));
    }).finally(() => {
      clearTimeout(timer);
      r.isDone = 1;
    });
    return webRequestId;
  },
  web_js_fetched__deps: ['$webRequests'],
  web_js_fetched: (id, p) => {
    var r = webRequests.get(id);
    if (!r) return 1;
    HEAP32[p >> 2] = r.status;
    HEAP32[(p + 4) >> 2] = r.size;
    HEAPF64[(p + 8) >> 3] = r.total;
    HEAPU32[(p + 16) >> 2] = r.body;
    HEAPU32[(p + 20) >> 2] = r.headers;
    return r.isDone;
  },
  web_js_fetch_end__deps: ['$webRequests', 'free'],
  web_js_fetch_end: (id) => {
    var r = webRequests.get(id);
    if (!r) return;
    webRequests.delete(id);
    r.isEnded = true;
    if (!r.isDone) r.stop.abort();
    _free(r.body);
    _free(r.headers);
  },

  // Call a function for the next frame. There are none in a page which is not visible: there it is called
  // by a timer while there is sound, or the program could not write more of it.
  $webPending: 'null',
  $webFrame__deps: ['$webPending', '$webStreams', '$webQueued'],
  $webFrame: (f) => {
    var timer = 0, request = requestAnimationFrame(() => run());
    var run = () => {
      cancelAnimationFrame(request);
      clearTimeout(timer);
      webPending = null;
      f();
    };
    webPending = () => {
      if (!document.hidden || timer) return;
      for (var stream of webStreams.values()) if (!stream.isPaused && webQueued(stream)) {
        timer = setTimeout(run, 50);
        break;
      }
    };
    webPending();
  },
  $webWait__deps: ['$webFrame'],
  $webWait: () => new Promise((resolve) => webFrame(() => resolve(0))),
  // An import which suspends the C stack. Without JSPI it returns an error.
  web_js_wait__deps: ['$webWait'],
  web_js_wait: '=WebAssembly.Suspending ? new WebAssembly.Suspending(webWait) : () => 1',

  $webListen__deps: ['$webDead', '$webCatch', '$webPending', '$webText', '$webCopied', '$stringToUTF8', 'web_push', 'web_setsize'],
  $webListen: () => {
    var canvas = Module['canvas'], held = new Set();
    var on = (target, names, f) => names.split(' ').forEach((name, i) =>
      target.addEventListener(name, (e) => {
        if (webDead) return;
        try { f(e, i); } catch (err) { webCatch(err); }
      }, { passive: false }));
    var push = (type, id, e, merge) => {
      var p = _web_push(type, id, merge | 0);
      HEAP32[(p + 20) >> 2] = e.shiftKey | e.ctrlKey << 1 | e.altKey << 2 | e.metaKey << 3 |
        !!e.getModifierState?.('CapsLock') << 4;
      return p;
    };
    var pointer = (type, id, e, merge) => {
      var p = push(type, id, e, merge), r = canvas.getBoundingClientRect(), s = devicePixelRatio;
      HEAP32[(p + 4) >> 2] = Math.max(0, ['mouse', 'touch', 'pen'].indexOf(e.pointerType));
      HEAP32[(p + 12) >> 2] = e.button;
      HEAP32[(p + 16) >> 2] = e.buttons;
      HEAPF32[(p + 28) >> 2] = (e.clientX - r.left) * s;
      HEAPF32[(p + 32) >> 2] = (e.clientY - r.top) * s;
      return p;
    };
    on(canvas, 'pointerdown pointermove pointerup pointercancel', (e, i) => {
      e.preventDefault();
      if (i == 0) {
        canvas.focus();
        // Fails if the finger is up again already.
        try { canvas.setPointerCapture(e.pointerId); } catch (_) {}
      }
      if (document.pointerLockElement == canvas && i == 1) {
        var p = push(13, 0, e, 1), s = devicePixelRatio;
        HEAPF32[(p + 36) >> 2] += e.movementX * s;
        HEAPF32[(p + 40) >> 2] += e.movementY * s;
      }
      // Pressing a second mouse button is a move event with a button.
      pointer(1 + i, e.pointerId, e, i == 1 && e.button == -1);
    });
    on(canvas, 'pointerleave', (e) => pointer(12, e.pointerId, e));
    on(window, 'paste', (e) => { webText = e.clipboardData.getData('text/plain') || webCopied; });
    on(canvas, 'wheel', (e) => {
      e.preventDefault();
      var s = devicePixelRatio * [1, 16, canvas.clientHeight][e.deltaMode];
      var p = pointer(5, 0, e);
      HEAPF32[(p + 36) >> 2] = e.deltaX * s;
      HEAPF32[(p + 40) >> 2] = e.deltaY * s;
    });
    on(canvas, 'contextmenu', (e) => e.preventDefault());
    // The browser keeps its shortcuts and function keys, except for those which are about a document:
    // to save, print, search and select it, and so on.
    var isOurs = (e) => (e.ctrlKey || e.metaKey) && !e.altKey &&
      (e.shiftKey ? e.code == 'KeyZ' : /^Key[ADFGOPSYZ]$/.test(e.code));
    on(window, 'keydown keyup', (e, i) => {
      if (isOurs(e) || !(e.ctrlKey || e.metaKey || e.altKey || /^F\d/.test(e.code))) e.preventDefault();
      if (i) held.delete(e.code); else held.add(e.code);
      var p = push(6 + i, 0, e);
      HEAP32[(p + 24) >> 2] = e.repeat;
      stringToUTF8(e.code, p + 44, 24);
      stringToUTF8(e.key, p + 68, 24);
    });
    on(window, 'focus blur', (e, i) => {
      if (i) {  // There is no event if a key is released elsewhere.
        held.forEach((code) => stringToUTF8(code, push(7, 0, e) + 44, 24));
        held.clear();
      }
      push(8 + i, 0, e);
    });
    on(document, 'visibilitychange', (e) => { push(document.hidden ? 11 : 10, 0, e); webPending?.(); });
    var size = (r) => {
      var b = r && r.devicePixelContentBoxSize, s = devicePixelRatio;
      var w = canvas.clientWidth * s, h = canvas.clientHeight * s;
      // This is exact, but wrong if the developer tools emulate another device.
      if (b && Math.abs(b[0].inlineSize - w) < 2 && Math.abs(b[0].blockSize - h) < 2)
        w = b[0].inlineSize, h = b[0].blockSize;
      _web_setsize(Math.round(w), Math.round(h));
    };
    size();
    var ro = new ResizeObserver((r) => { if (!webDead) size(r[0]); });
    try { ro.observe(canvas, { box: 'device-pixel-content-box' }); } catch (_) { ro.observe(canvas); }
    // Another zoom, or a screen with other pixels.
    var watchScale = () => window['matchMedia'](`(resolution: ${devicePixelRatio}dppx)`).addEventListener('change', () => {
      if (!webDead) size(), watchScale();
    }, { once: true });
    watchScale();
  },

  web_js_start__deps: ['$webDead', '$webDone', '$webCatch', '$webListen', '$webFrame', '$webRestoreFolders', 'web_step'],
  web_js_start: () => {
    // Exceptions in callbacks which are not called by us.
    for (var name of ['error', 'unhandledrejection']) addEventListener(name, (ev) => {
      var e = ev.error || ev.reason;
      if (e instanceof ExitStatus || e instanceof WebAssembly.RuntimeError) {
        ev.preventDefault();
        webCatch(e);
      }
    });
    webListen();
    webRestoreFolders().catch((e) => console.warn('folders are not remembered: ' + e));
    webLines = [];
    // A step may only suspend if it was started like this.
    var step = WebAssembly.promising ? WebAssembly.promising(_web_step) : _web_step;
    var frame = async () => {
      if (webDead) return;
      try {
        if (await step()) {
          webLines = null;  // It has a main loop.
          webFrame(frame);
        } else {
          webDone();
        }
      } catch (e) { webCatch(e); }
    };
    frame();
  },
});
