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

  // Lets the device sleep, but not between two sounds.
  $webRest__deps: ['$webStreams'],
  $webRest: (context) => {
    setTimeout(() => {
      for (var other of webStreams.values()) if (other.context == context) return;
      context.suspend().catch(() => {});
    }, 1000);
  },

  // The sound of a worker. What it writes goes to the audio thread of the browser, past the page, which may be
  // busy for any time. The page only makes the node and starts the sound after a click.
  // Where the sound breaks off or starts, the last value fades out and the next ones fade in: there is no click.
  $webProcessor: () => `registerProcessor('web', class extends AudioWorkletProcessor {
    constructor(o) {
      super();
      this.parts = []; this.at = 0; this.step = o.processorOptions[0] / sampleRate; this.heard = this.told = this.epoch = 0;
      this.last = []; this.tail = []; this.fade = 0; this.paused = this.ended = this.dry = false;
      this.port.onmessage = (e) => { this.out = e.data; this.out.onmessage = (e) => this.take(e.data); };
    }
    take([kind, a]) {
      if (kind == 0) this.parts.push(a);
      else if (kind == 1) { if (this.paused != a) this.cut(); this.paused = a; this.tell(); }
      else if (kind == 2) { this.cut(); this.parts = []; this.at = this.heard = 0; this.epoch = a; this.tell(); }
      else { this.cut(); this.parts = []; this.ended = true; }
    }
    cut() { this.tail = this.last.slice(); this.fade = 1; }
    tell() { this.told = this.heard; this.out.postMessage([this.epoch, Math.floor(this.heard), this.paused]); }
    process(_, [out]) {
      const channels = out.length, frames = out[0].length;
      for (let i = 0; i < frames; i++) {
        let part = this.parts[0];
        while (part && this.at >= part.length / channels) { this.at -= part.length / channels; this.parts.shift(); part = this.parts[0]; }
        const plays = part && !this.paused;
        if (!plays && !this.dry || plays && this.dry) { if (!this.fade) this.cut(); this.dry = !plays; if (this.dry && this.out) this.tell(); }
        const at = Math.floor(this.at), between = this.at - at;
        for (let c = 0; c < channels; c++) {
          let x = 0;
          if (plays) {
            x = part[at * channels + c];
            if (between) {
              const next = (at + 1) * channels < part.length ? part[(at + 1) * channels + c] : this.parts[1] ? this.parts[1][c] : x;
              x += (next - x) * between;
            }
            x /= 32768;
          }
          if (this.fade) x = x * (1 - this.fade) + (this.tail[c] || 0) * this.fade;
          out[c][i] = this.last[c] = x;
        }
        if (this.fade) this.fade = Math.max(0, this.fade - 1 / 256);
        if (plays) { this.at += this.step; this.heard += this.step; }
      }
      if (this.out && this.heard - this.told >= 1024) this.tell();
      return !this.ended || this.fade > 0;
    }
  })`,
  // Its side of the worker. It gets to know every few milliseconds how much was heard.
  $webRemote__deps: ['$webStreams', '$webStreamId'],
  $webRemote: {
    open: (rate, channels) => {
      var { port1, port2 } = new MessageChannel(), stream = { port: port1, rate, channels, written: 0, heard: 0, since: 0, epoch: 0, isPaused: false };
      port1.onmessage = ({ data: [epoch, heard, isPaused] }) => {
        if (epoch == stream.epoch) stream.heard = heard, stream.since = isPaused ? 0 : performance.now();
      };
      webStreams.set(++webStreamId, stream);
      self.postMessage([2, webStreamId, rate, channels, port2], [port2]);
      return webStreamId;
    },
    write: (stream, samples, frames) => {
      var part = HEAP16.slice(samples >> 1, (samples >> 1) + frames * stream.channels);
      stream.port.postMessage([0, part], [part.buffer]);
      stream.written += frames;
    },
    delay: (stream) => {
      // It moves on in between, but not for long: there may be no sound at all.
      var since = stream.since && !stream.isPaused ? Math.min(60, performance.now() - stream.since) : 0;
      return Math.max(0, Math.round(stream.written - stream.heard - since * stream.rate / 1000));
    },
    pause: (id, stream, on) => {
      stream.isPaused = on;
      stream.port.postMessage([1, on]);
      self.postMessage([3, id, on]);
    },
    flush: (stream) => {
      stream.written = stream.heard = stream.since = 0;
      stream.port.postMessage([2, ++stream.epoch]);
    },
    close: (id, stream) => {
      stream.port.postMessage([3]);
      webStreams.delete(id);
      self.postMessage([3, id, null]);
    },
  },
  // Another instance of the program, which runs beside the page. Nothing is shared but what is sent.
  $webWorkers: 'new Map()',
  $webWorkerId: 0,
  $webWorkerAudio__deps: ['$webAudioContext', '$webStreams', '$webProcessor'],
  $webWorkerAudio: async (worker, id, rate, channels, port) => {
    var context = webAudioContext(rate), stream = { context, isPaused: false, isRemote: true };
    worker.streams.set(id, stream);
    webStreams.set(stream, stream);
    context.webReady ??= context.audioWorklet.addModule(URL.createObjectURL(new Blob([webProcessor()], { type: 'text/javascript' })));
    await context.webReady;
    // This is what holds it from now on. It ends by itself.
    var node = new AudioWorkletNode(context, 'web', { 'numberOfInputs': 0, 'outputChannelCount': [channels], 'processorOptions': [rate] });
    node.port.postMessage(port, [port]);
    node.connect(context.destination);
    stream.node = node;
  },
  $webWorkerEnd__deps: ['$webStreams', '$webRest'],
  $webWorkerEnd: (worker) => {
    worker.isEnded = true;
    worker.terminate();
    for (var stream of worker.streams.values()) {
      stream.node?.disconnect();
      webStreams.delete(stream);
      webRest(stream.context);
    }
    worker.streams.clear();
  },
  web_js_worker__deps: ['$webWorkers', '$webWorkerId', '$webWorkerAudio', '$webWorkerEnd', '$webStreams', '$webRest'],
  web_js_worker: (code, size) => {
    if (webIsWorker || !self['AudioWorkletNode']) return 0;
    try {
      var handle = new Worker('app.js');
    } catch (e) {
      console.warn('no worker: ' + e);
      return 0;
    }
    var worker = { handle, inbox: [], streams: new Map(), files: new Set(), isEnded: false, terminate: () => handle.terminate() };
    handle.onmessage = ({ data }) => {
      if (worker.isEnded) return;
      var [kind, id, on] = data, stream = worker.streams.get(id);
      if (kind == 1) worker.inbox.push(id);
      else if (kind == 2) webWorkerAudio(worker, ...data.slice(1)).catch((e) => console.warn('no audio output: ' + e));
      else if (kind == 3 && stream) {
        stream.isPaused = !!on;
        if (on === null) {
          worker.streams.delete(id);
          webStreams.delete(stream);
          // It still fades out.
          setTimeout(() => stream.node?.disconnect(), 100);
          webRest(stream.context);
        }
      } else if (kind == 4) webWorkerEnd(worker);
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

  web_js_audio_open__deps: ['$webStreams', '$webStreamId', '$webAudioContext', '$webRemote'],
  web_js_audio_open: (rate, channels) => {
    if (webIsWorker) return webRemote.open(rate, channels);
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
  web_js_audio_close__deps: ['$webStreams', '$webSilence', '$webRest', '$webRemote'],
  web_js_audio_close: (id) => {
    var stream = webStreams.get(id);
    if (!stream) return;
    if (webIsWorker) return webRemote.close(id, stream);
    webSilence(stream);
    webStreams.delete(id);
    webRest(stream.context);
  },
  web_js_audio_write__deps: ['$webStreams', '$webSchedule', '$webRemote'],
  web_js_audio_write: (id, samples, frames) => {
    var stream = webStreams.get(id);
    if (!stream) return;
    if (webIsWorker) return webRemote.write(stream, samples, frames);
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
  web_js_audio_avail__deps: ['$webStreams', '$webQueued', '$webRemote'],
  web_js_audio_avail: (id) => {
    var stream = webStreams.get(id);
    if (stream && webIsWorker) return Math.max(0, Math.round(stream.rate / 2) - webRemote.delay(stream));
    // Enough for a program that is slow at times, and little enough to be heard soon. Nobody sees or hears a page which
    // is not visible react, and its frames may be a second apart.
    return stream ? Math.max(0, Math.round(((document.hidden ? 3 : 0.4) - webQueued(stream)) * stream.rate)) : 0;
  },
  web_js_audio_delay__deps: ['$webStreams', '$webQueued', '$webRemote'],
  web_js_audio_delay: (id) => {
    var stream = webStreams.get(id);
    if (stream && webIsWorker) return webRemote.delay(stream);
    return stream ? Math.round(webQueued(stream) * stream.rate) : 0;
  },
  web_js_audio_pause__deps: ['$webStreams', '$webSchedule', '$webSilence', '$webRemote'],
  web_js_audio_pause: (id, on) => {
    var stream = webStreams.get(id);
    if (!stream || stream.isPaused == !!on) return;
    if (webIsWorker) return webRemote.pause(id, stream, !!on);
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
  web_js_audio_flush__deps: ['$webStreams', '$webSilence', '$webRemote'],
  web_js_audio_flush: (id) => {
    var stream = webStreams.get(id);
    if (!stream) return;
    if (webIsWorker) return webRemote.flush(stream);
    webSilence(stream);
    stream.end = stream.left = stream.skip = 0;
  },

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
  $webMemory__deps: ['$webString', '$webPut'],
  $webMemory: `{
    get 'u8'() { return HEAPU8; }, get 'i16'() { return HEAP16; }, get 'i32'() { return HEAP32; },
    get 'f32'() { return HEAPF32; }, get 'f64'() { return HEAPF64; },
    'string': webString, 'put': webPut,
  }`,
  // Make a function of the C type that the letters stand for, which can be called like any other in the table.
  web_js_define__deps: ['$webString', '$webRefs', '$webHold', '$webGive', '$webBuffer', '$webMemory', '$webMessage', '$getEmptyTableSlot', '$setWasmTableEntry', '$getWasmTableEntry'],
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
        f = new Function('memory', `return (${source}\n)`)(webMemory);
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

  // Text as the browser draws it: it knows all fonts of the system, which a program cannot read.
  $webGlyphs: 'null',
  web_js_glyph__deps: ['$webGlyphs', '$UTF8ToString', 'malloc'],
  web_js_glyph: (text, size, weight, offset, out) => {
    text = UTF8ToString(text);
    var c = webGlyphs ??= new OffscreenCanvas(64, 64).getContext('2d', { 'willReadFrequently': true });
    var set = () => { c.font = `${weight} ${size}px system-ui, sans-serif`; c.fillStyle = '#fff'; };
    set();
    var m = c.measureText(text), left = Math.floor(offset - m.actualBoundingBoxLeft) - 1, top = -Math.ceil(m.actualBoundingBoxAscent) - 1;
    var width = Math.ceil(offset + m.actualBoundingBoxRight) + 1 - left, height = Math.ceil(m.actualBoundingBoxDescent) + 1 - top;
    HEAPF64[out >> 3] = m.width;
    HEAP32.set([left, top, 0, 0, 0, 0], (out + 8) >> 2);
    if (m.actualBoundingBoxRight + m.actualBoundingBoxLeft <= 0 || width > 2048 || height > 2048) return;
    var canvas = c.canvas;
    if (canvas.width < width || canvas.height < height) {
      canvas.width = Math.max(canvas.width, width);
      canvas.height = Math.max(canvas.height, height);
      set();
    }
    c.clearRect(0, 0, width, height);
    c.fillText(text, offset - left, -top);
    var from = c.getImageData(0, 0, width, height).data, n = width * height, isColour = false;
    // It is drawn in white, so any other colour is its own. A few letters have none left to speak of.
    for (var i = 0; i < n && !isColour; i++) isColour = from[i * 4 + 3] > 64 && Math.min(from[i * 4], from[i * 4 + 1], from[i * 4 + 2]) < 192;
    var pixels = _malloc(isColour ? n * 4 : n);
    for (i = 0; i < n; i++) {
      var alpha = from[i * 4 + 3];
      if (!isColour) HEAPU8[pixels + i] = alpha;
      else for (var k = 0; k < 4; k++) HEAPU8[pixels + i * 4 + k] = k == 3 ? alpha : from[i * 4 + 2 - k] * alpha / 255;
    }
    HEAP32.set([width, height, isColour, pixels], (out + 16) >> 2);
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
  // A worker has none at all. It is called when there is a message, or after the time it wants to sleep.
  $webFrame__deps: ['$webPending', '$webStreams', '$webQueued', '$webSleep'],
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
      for (var stream of webStreams.values()) if (!stream.isPaused && (stream.isRemote || webQueued(stream))) {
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
    if (!webIsWorker) webListen();
    if (!webIsWorker) webRestoreFolders().catch((e) => console.warn('folders are not remembered: ' + e));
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
