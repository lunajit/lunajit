// Browser side of web.c.
addToLibrary({
  $webDead: false,

  // Show an error on top of the page and stop the app.
  $webError__deps: ['$webDead'],
  $webError: (msg) => {
    if (webDead) return;
    webDead = true;
    console.error(msg);
    if (webIsWorker) return void self.postMessage([4, msg]);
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
    if (webIsWorker) self.postMessage([4, '']);
    // The last line may not have an end.
    _fflush(0);
    for (var i of [1, 2]) try { FS.streams[i].stream_ops.fsync(FS.streams[i]); } catch (_) {}
    if (webIsWorker || !webLines?.length) return;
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

  // Another instance of the program, which runs beside the page. Nothing is shared but what is sent.
  $webWorkers: 'new Map()',
  $webWorkerId: 0,
  $webWorkerEnd: (worker) => {
    worker.isEnded = true;
    worker.handle.terminate();
    // What its JavaScript has on the page goes with it.
    worker.life.abort();
  },
  web_js_worker__deps: ['$webWorkers', '$webWorkerId', '$webWorkerEnd', '$webPage'],
  web_js_worker: (code, size) => {
    if (webIsWorker) return 0;
    try {
      var handle = new Worker('app.js');
    } catch (e) {
      console.warn('no worker: ' + e);
      return 0;
    }
    var worker = { handle, inbox: [], files: new Set(), life: new AbortController(), isEnded: false };
    handle.onmessage = ({ data }) => {
      if (worker.isEnded) return;
      var [kind, what, args] = data;
      if (kind == 1) worker.inbox.push(what);
      else if (kind == 2) webPage(worker.life.signal, what, args);
      else if (kind == 4) webWorkerEnd(worker);
    };
    handle.onerror = (e) => { console.error('a worker has failed: ' + e.message); webWorkerEnd(worker); };
    webWorkers.set(++webWorkerId, worker);
    handle.postMessage(HEAPU8.slice(code, code + size));
    return webWorkerId;
  },
  web_js_worker_end__deps: ['$webWorkers', '$webWorkerEnd'],
  web_js_worker_end: (id) => {
    var worker = webWorkers.get(id);
    if (!worker) return;
    if (!worker.isEnded) webWorkerEnd(worker);
    webWorkers.delete(id);
  },
  web_js_worker_file__deps: ['$webWorkers', '$FS', '$UTF8ToString'],
  web_js_worker_file: (id, path) => {
    var worker = webWorkers.get(id), node = FS.analyzePath(path = UTF8ToString(path)).object;
    if (!worker || worker.isEnded || !node || !FS.isFile(node.mode)) return 0;
    if (node.webFile && worker.files.has(path)) return 1;
    worker.files.add(path);
    worker.handle.postMessage([2, path, node.webFile || FS.readFile(path)]);
    return 1;
  },
  web_js_send__deps: ['$webWorkers'],
  web_js_send: (id, data, size) => {
    var part = HEAPU8.slice(data, data + size), worker = webWorkers.get(id);
    if (webIsWorker) self.postMessage([1, part], [part.buffer]);
    else if (worker && !worker.isEnded) worker.handle.postMessage([1, part], [part.buffer]);
  },
  web_js_receive__deps: ['$webWorkers', '$webMount', '$FS', 'malloc'],
  web_js_receive: (id, size) => {
    var worker = webWorkers.get(id), inbox = webIsWorker ? webInbox : worker?.inbox, message;
    HEAP32[size >> 2] = !webIsWorker && (!worker || worker.isEnded) ? -2 : -1;
    while (inbox && (message = inbox.shift())) {
      if (webIsWorker) {
        let [kind, path, file] = message;
        if (kind == 2) {
          if (file instanceof Blob) webMount(path, [['', file]]);
          else FS.mkdirTree(path.slice(0, path.lastIndexOf('/')) || '/'), FS.writeFile(path, file);
          continue;
        }
        message = path;
      }
      var data = _malloc(message.length + 1);
      HEAPU8.set(message, data);
      HEAP32[size >> 2] = message.length;
      return data;
    }
    return 0;
  },
  web_js_sleep: (ms) => { webSleep = ms; },
  web_js_sleep__deps: ['$webSleep'],
  $webSleep: 0,
  web_js_isworker: () => +webIsWorker,

  // -- Any JavaScript from Lua --
  // Objects which Lua has are in this list, and it has their number. 0 is undefined and 1 is null.
  $webRefs: '[undefined, null]',
  $webFree: '[]',
  $webHold__deps: ['$webRefs', '$webFree'],
  $webHold: (x) => {
    if (x == null) return 0;
    var ref = webFree.length ? webFree.pop() : webRefs.length;
    webRefs[ref] = x;
    return ref;
  },
  web_js_drop__deps: ['$webRefs', '$webFree'],
  web_js_drop: (ref) => {
    if (ref < 2) return;
    webRefs[ref] = undefined;
    webFree.push(ref);
  },
  // Strings are UTF-8 on one side and UTF-16 on the other. Most are short, and faster to copy than to hand over.
  $webDecoder: 'new TextDecoder()',
  $webString__deps: ['$webDecoder'],
  $webString: (p, n) => {
    if (n < 24) {
      for (var s = '', i = p, c; i < p + n && (c = HEAPU8[i]) < 128; i++) s += String.fromCharCode(c);
      if (i == p + n) return s;
    }
    return webDecoder.decode(HEAPU8.subarray(p, p + n));
  },
  $webPut: (s, p) => {
    if (s.length < 24) {
      for (var i = 0, c; i < s.length && (c = s.charCodeAt(i)) < 128; i++) HEAPU8[p + i] = c;
      if (i == s.length) return i;
    }
    return new TextEncoder().encodeInto(s, HEAPU8.subarray(p, p + s.length * 3)).written;
  },
  // A single string for Lua, which copies it before anything else happens.
  $webBuffer: '{ p: 0, size: 0, n: 0 }',
  $webGive__deps: ['$webBuffer', '$webPut', 'malloc', 'free'],
  $webGive: (s) => {
    var size = s.length * 3 + 1;
    if (size > webBuffer.size) {
      _free(webBuffer.p);
      webBuffer.p = _malloc(webBuffer.size = Math.max(256, size));
    }
    webBuffer.n = webPut(s, webBuffer.p);
    return webBuffer.p;
  },
  $webMessage: (e) => String(e?.message !== undefined && e?.name ? `${e.name}: ${e.message}` : e),

  // A value on its way is a WebValue: its type, a number, and a double. See web.lua.
  $webRead__deps: ['$webRefs', '$webString', '$webLua'],
  $webRead: (p) => {
    var ref = HEAP32[(p + 4) >> 2], number = HEAPF64[(p + 8) >> 3];
    switch (HEAP32[p >> 2]) {
      case 1: return !!ref;
      case 2: return number;
      case 3: return webString(ref >>> 0, number);
      case 4: case 5: return webRefs[ref];
      case 6: return HEAP64[(p + 8) >> 3];
      case 7: return webLua(ref, number);
    }
  },
  $webWrite__deps: ['$webHold', '$webGive', '$webBuffer', '$webPut', 'malloc'],
  $webWrite: (p, x, owner, isOneOfMany) => {
    var type = 0, ref = 0, number = 0;
    switch (typeof x) {
      case 'undefined': break;
      case 'boolean': type = 1; ref = +x; break;
      case 'number': type = 2; number = x; break;
      case 'string':
        type = 3;
        if (isOneOfMany) number = webPut(x, ref = _malloc(x.length * 3 + 1));
        else ref = webGive(x), number = webBuffer.n;
        break;
      case 'bigint':
        if (BigInt.asIntN(64, x) == x) {
          HEAP32[p >> 2] = 6;
          HEAP64[(p + 8) >> 3] = x;
          return;
        }
      default:
        if (x === null) break;
        type = typeof x == 'function' ? 5 : 4;
        ref = webHold(x);
        if (type == 5) number = webHold(owner);
    }
    HEAP32[p >> 2] = type;
    HEAP32[(p + 4) >> 2] = ref;
    HEAPF64[(p + 8) >> 3] = number;
  },
  // A Lua function is one JavaScript function as long as that is in use, or nobody could remove a listener.
  $webLuaFunctions: 'new Map()',
  $webLuaGone__deps: ['$webLuaFunctions', '$getWasmTableEntry'],
  $webLuaGone: `new FinalizationRegistry(([key, run, id]) => {
    // Lua may have asked for it again.
    if (webLuaFunctions.get(key)?.deref()) return;
    if (webLuaFunctions.delete(key)) getWasmTableEntry(run)(id, 0, -1);
  })`,
  $webLua__deps: ['$webLuaFunctions', '$webLuaGone', '$webRead', '$webWrite', '$getWasmTableEntry', 'malloc', 'free'],
  $webLua: (id, run) => {
    var key = run + ':' + id, f = webLuaFunctions.get(key)?.deref();
    if (f) return f;
    f = (...values) => {
      if (!webLuaFunctions.has(key)) throw Error('the Lua state of this function was closed');
      var p = _malloc((values.length + 1) * 16);
      values.forEach((x, i) => webWrite(p + i * 16, x, null, true));
      var strings = values.map((x, i) => typeof x == 'string' ? HEAP32[(p + i * 16 + 4) >> 2] : 0);
      var hasFailed = getWasmTableEntry(run)(id, p, values.length), result = webRead(p);
      strings.forEach((s) => _free(s));
      _free(p);
      if (hasFailed) throw Error(result);
      return result;
    };
    webLuaFunctions.set(key, new WeakRef(f));
    webLuaGone.register(f, [key, run, id]);
    return f;
  },
  web_js_closed__deps: ['$webLuaFunctions'],
  web_js_closed: (run) => {
    for (var key of webLuaFunctions.keys()) if (key.startsWith(run + ':')) webLuaFunctions.delete(key);
  },

  $webNames: '[]',
  web_js_name__deps: ['$webNames', '$webString'],
  web_js_name: (p, n) => webNames.push(webString(p, n)) - 1,
  // Returns 0 if that worked, and otherwise the message is the result.
  web_js_do__deps: ['$webRefs', '$webNames', '$webRead', '$webWrite', '$webMessage'],
  web_js_do: (what, ref, name, args, count, result) => {
    try {
      var on = webRefs[ref], value, owner = null;
      if (what < 2) {
        var key = name < 0 ? webRead(args) : webNames[name];
        if (what) on[key] = webRead(name < 0 ? args + 16 : args);
        else value = on[key], owner = on;
      } else {
        var values = [];
        for (var i = 0; i < count; i++) values.push(webRead(args + i * 16));
        if (what == 2) {
          var self = webRefs[name];
          // object:method(...) has the object twice.
          if (self !== undefined && values[0] === self) values.shift();
          value = Reflect.apply(on, self, values);
        } else if (what == 3) value = Reflect.construct(on, values);
        else if (what == 4) value = String(on);
        else if (what == 5) value = on === webRefs[name];
        else if (what == 6) value = name ? [] : {};
        else value = globalThis;
      }
      webWrite(result, value, owner);
      return 0;
    } catch (e) {
      webWrite(result, webMessage(e));
      return 1;
    }
  },
  // What JavaScript of a program can use of the memory it shares with Lua. The arrays are others when it has grown.
  $webMemory__deps: ['$webString', '$webPut', 'malloc'],
  $webMemory: `{
    get 'u8'() { return HEAPU8; }, get 'i16'() { return HEAP16; }, get 'i32'() { return HEAP32; },
    get 'f32'() { return HEAPF32; }, get 'f64'() { return HEAPF64; },
    'string': webString, 'put': webPut, 'alloc': (size) => _malloc(size),
  }`,
  // And what only the host can do for it.
  $webHost__deps: ['$webPage', '$webAwake', '$webMount'],
  $webHost: `{
    'isWorker': webIsWorker,
    'page'(source, args, transfer) {
      if (webIsWorker) self.postMessage([2, source, args], transfer || []);
      else webPage(webForever, source, args);
    },
    'awake'(f) { webAwake.add(f); },
    'mount': (path, files) => webMount(path, files),
  }`,
  $webEval__deps: ['$webMemory', '$webHost'],
  $webEval: (source) => new Function('memory', 'host', `return (${source}\n)`)(webMemory, webHost),
  // Functions on the page, for JavaScript which may run in a worker. The source makes one the first time it is
  // asked for, so they can keep something. The first argument is a signal for when the worker has ended.
  $webPages: 'new Map()',
  $webForever: 'new AbortController().signal',
  $webPage__deps: ['$webPages', '$webForever', '$webEval'],
  $webPage: (signal, source, args) => {
    try {
      var f = webPages.get(source);
      if (!f) webPages.set(source, f = webEval(source));
      f(signal, ...args);
    } catch (e) { console.error(e); }
  },
  // Whether one of these wants frames to go on in a page nobody sees.
  $webAwake: 'new Set()',
  // Make a function of the C type that the letters stand for, which can be called like any other in the table.
  web_js_define__deps: ['$webString', '$webRefs', '$webHold', '$webGive', '$webBuffer', '$webEval', '$webMessage', '$getEmptyTableSlot', '$setWasmTableEntry', '$getWasmTableEntry'],
  web_js_define: (source, size, kinds, count, length, run) => {
    source = webString(source, size);
    kinds = webString(kinds, count);
    // An error of JavaScript cannot pass through the VM. One of Lua can, so that raises it.
    var fail = (e) => { getWasmTableEntry(run)(0, webGive(webMessage(e)), webBuffer.n); };
    var give = (x) => {
      if (x == null) return 0;
      var p = webGive(String(x));
      HEAP32[length >> 2] = webBuffer.n;
      return p;
    };
    try {
      var returns = kinds.slice(-1), names = [], values = [], types = [], f = null;
      [...kinds.slice(0, -1)].forEach((kind, i) => {
        var a = 'a' + i;
        names.push(a);
        types.push({ 'd': 0x7c, 'f': 0x7d, 'l': 0x7e }[kind] || 0x7f);
        if (kind == 's') names.push(a + '_'), types.push(0x7f);
        values.push({ 'o': `refs[${a}]`, 's': `(${a} ? string(${a} >>> 0, ${a}_) : undefined)`, 'b': `!!${a}`, 'u': `${a} >>> 0` }[kind] || a);
      });
      var call;
      if (/^\.[\w$]+$/.test(source)) call = `${values.shift()}${source}(${values})`;
      else if (/^[\w$]+(\.[\w$]+)*$/.test(source)) {
        var path = source.split('.'), last = path.pop();
        f = path.reduce((on, name) => on[name], globalThis);
        if (typeof f?.[last] != 'function') throw TypeError(source + ' is not a function');
        call = `f.${last}(${values})`;
      } else {
        f = webEval(source);
        if (typeof f != 'function') throw TypeError('the source is not a function');
        call = `f(${values})`;
      }
      call = { 'v': call, 'o': `return hold(${call})`, 's': `return give(${call})`, 'b': `return ${call} ? 1 : 0`, 'd': `return +${call}`, 'f': `return +${call}`,
        'l': `return BigInt(${call})` }[returns] || `return ${call} | 0`;
      var js = new Function('f', 'refs', 'string', 'hold', 'give', 'fail',
        `return (${names}) => { try { ${call}; } catch (e) { fail(e); } }`)(f, webRefs, webString, webHold, give, fail);
      // The table only takes functions of WebAssembly. This module has nothing but this one, under its type.
      var result = { 'v': [], 'd': [0x7c], 'f': [0x7d], 'l': [0x7e] }[returns] || [0x7f];
      var type = [1, 0x60, types.length, ...types, result.length, ...result];
      var module = new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 1, type.length, ...type, 2, 7, 1, 1, 0x65, 1, 0x66, 0, 0, 7, 5, 1, 1, 0x66, 0, 0]);
      var slot = getEmptyTableSlot();
      setWasmTableEntry(slot, new WebAssembly.Instance(new WebAssembly.Module(module), { 'e': { 'f': js } }).exports['f']);
      return slot;
    } catch (e) {
      fail(e);
    }
  },

  // Files of the user are read a block at a time, when the program does so. It cannot wait, so it takes a
  // request which does not return before the block is there.
  $webBlocks: 'new Map()',
  $webKeepBlock__deps: ['$webBlocks'],
  $webKeepBlock: (key, block) => {
    webBlocks.set(key, block);
    // 64 MB of them. The oldest one is the first.
    for (var old of webBlocks.keys()) if (webBlocks.size > 1024 && old != key) webBlocks.delete(old);
      else break;
  },
  // A program which goes through many files must not wait for each one: they may be on a slow disk or network.
  // So it says which files it does not wait for. A read of those fails if a block is not there, and asks the
  // browser for all blocks it needed.
  $webLoad__deps: ['$webKeepBlock'],
  $webLoad: (node, from, count, isExact) => {
    var BLOCK = 65536;
    // A file which is read on gets more at once each time: a program may ask for a large picture in small pieces.
    if (!isExact) {
      node.webAhead = from && from == node.webNext ? Math.min(node.webAhead * 4, 64) : 1;
      count = Math.max(count, node.webAhead);
      node.webNext = from + count;
    }
    if (!isExact) node.webMissed = 1;
    node.webLoading = (node.webLoading || 0) + 1;
    node.webFile.slice(from * BLOCK, (from + count) * BLOCK).arrayBuffer().then((b) => {
      for (var i = 0; i * BLOCK < b.byteLength; i++)
        webKeepBlock(node.id + ':' + (from + i), new Uint8Array(b, i * BLOCK, Math.min(BLOCK, b.byteLength - i * BLOCK)));
    }, () => {}).then(() => { node.webLoading--; });
  },
  $webNode__deps: ['$FS', '$UTF8ToString'],
  $webNode: (path) => {
    var node = FS.analyzePath(UTF8ToString(path)).object;
    return node?.webFile && node;
  },
  web_js_later__deps: ['$webNode'],
  web_js_later: (path, on) => {
    var node = webNode(path);
    if (!node) return 0;
    var missed = node.webMissed || 0;
    node.webLater = on;
    node.webMissed = 0;
    return missed;
  },
  web_js_loading__deps: ['$webNode'],
  web_js_loading: (path) => +!!webNode(path)?.webLoading,
  $webReadFile__deps: ['$webBlocks', '$webKeepBlock', '$webLoad'],
  $webReadFile: (node, buffer, offset, length, position) => {
    var BLOCK = 65536, end = Math.min(position + length, node.usedBytes), done = 0;
    for (var p = position; p < end;) {
      var index = Math.floor(p / BLOCK), key = node.id + ':' + index, block = webBlocks.get(key);
      if (!block && node.webLater) {
        webLoad(node, index, Math.min(Math.ceil(end / BLOCK) - index, 64));
        break;
      }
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
      // Who reads on gets the next ones meanwhile, and does not have to wait for them.
      if (index == node.webRead + 1 && index + 16 > (node.webTo || 0)) {
        var from = Math.max(index + 1, node.webTo || 0), to = Math.min(index + 33, Math.ceil(node.usedBytes / BLOCK));
        while (from < to && webBlocks.has(node.id + ':' + from)) from++;
        if (from < to) webLoad(node, from, to - from, true);
        node.webTo = to;
      } else if (index != node.webRead && index != node.webRead + 1) node.webTo = 0;
      node.webRead = index;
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
    var folders = new Map();
    var folder = (name) => {
      if (!folders.has(name)) FS.mkdirTree(name), folders.set(name, FS.lookupPath(name).node);
      return folders.get(name);
    };
    for (var [name, file] of files) {
      var full = name ? path + '/' + name : path, slash = full.lastIndexOf('/');
      // Not createFile(), which looks up the whole path for each of thousands. 0100444 is a file nobody can write.
      var node = MEMFS.createNode(folder(full.slice(0, slash)), full.slice(slash + 1), 0o100444, 0);
      node.webFile = file;
      node.usedBytes = file.size;
      node.atime = node.mtime = node.ctime = file.lastModified;
      node.stream_ops = {
        llseek: MEMFS.stream_ops.llseek,
        read: (stream, buffer, offset, length, position) => webReadFile(stream.node, buffer, offset, length, position),
      };
    }
    if (!files.length) folder(path);
    // Nothing can be written there: the user would never see it.
    for (var one of folders.keys()) if (one.startsWith(path)) FS.chmod(one, 365);
    return path;
  },
  // Call a function for the next frame. There are none in a page which is not visible: there it is called
  // by a timer while someone wants that, like a program which plays music and has to write more of it.
  $webPending: 'null',
  // A worker has none at all. It is called when there is a message, or after the time it wants to sleep.
  $webFrame__deps: ['$webPending', '$webAwake', '$webSleep'],
  $webFrame: (f) => {
    if (webIsWorker) {
      let ms = webInbox.length ? 0 : webSleep, wake = () => { clearTimeout(timer); webWake = null; f(); };
      let timer = ms < 0 ? 0 : setTimeout(wake, ms);
      webSleep = 0;
      webWake = wake;
      return;
    }
    var timer = 0, request = requestAnimationFrame(() => run());
    var run = () => {
      cancelAnimationFrame(request);
      clearTimeout(timer);
      webPending = null;
      f();
    };
    webPending = () => {
      if (!document.hidden || timer) return;
      if ([...webAwake].some((f) => f())) timer = setTimeout(run, 50);
    };
    webPending();
  },
  $webWait__deps: ['$webFrame'],
  $webWait: () => new Promise((resolve) => webFrame(() => resolve(0))),
  // An import which suspends the C stack. Without JSPI it returns an error.
  web_js_wait__deps: ['$webWait'],
  web_js_wait: '=WebAssembly.Suspending ? new WebAssembly.Suspending(webWait) : () => 1',

  $webListen__deps: ['$webDead', '$webCatch', '$webPending', '$stringToUTF8', 'web_push', 'web_setsize'],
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

  web_js_start__deps: ['$webDead', '$webDone', '$webCatch', '$webListen', '$webFrame', 'web_step'],
  web_js_start: () => {
    // Exceptions in callbacks which are not called by us.
    for (var name of ['error', 'unhandledrejection']) addEventListener(name, (ev) => {
      var e = ev.error || ev.reason;
      if (e instanceof ExitStatus || e instanceof WebAssembly.RuntimeError) {
        ev.preventDefault();
        webCatch(e);
      }
    });
    if (!webIsWorker) webListen();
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
