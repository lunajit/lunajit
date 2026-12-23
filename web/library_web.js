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

  // Exceptions which are not Lua errors: exit() and crashes.
  $webCatch__deps: ['$webError', 'web_crash', '$stringToNewUTF8', '$UTF8ToString'],
  $webCatch: (e) => {
    if (e instanceof ExitStatus) return void (webDead = true);
    var msg = e && e.stack || String(e);
    if (e instanceof WebAssembly.RuntimeError) {
      try { msg = UTF8ToString(_web_crash(stringToNewUTF8('crash: ' + e.message))) + '\n\n' + msg; } catch (_) {}
    }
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
  web_js_copy__deps: ['$webText', '$UTF8ToString'],
  web_js_copy: (s) => { navigator.clipboard?.writeText(webText = UTF8ToString(s)).catch(() => {}); },
  web_js_pasted__deps: ['$webText', '$stringToNewUTF8'],
  web_js_pasted: () => webText ? stringToNewUTF8(webText) : 0,

  $webWait: () => new Promise((resolve) => requestAnimationFrame(() => resolve(0))),
  // An import which suspends the C stack. Without JSPI it returns an error.
  web_js_wait__deps: ['$webWait'],
  web_js_wait: '=WebAssembly.Suspending ? new WebAssembly.Suspending(webWait) : () => 1',

  $webListen__deps: ['$webDead', '$webCatch', '$webText', '$stringToUTF8', 'web_push', 'web_setsize'],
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
      if (i == 0) { canvas.focus(); canvas.setPointerCapture(e.pointerId); }
      if (document.pointerLockElement == canvas && i == 1) {
        var p = push(13, 0, e, 1), s = devicePixelRatio;
        HEAPF32[(p + 36) >> 2] += e.movementX * s;
        HEAPF32[(p + 40) >> 2] += e.movementY * s;
      }
      // Pressing a second mouse button is a move event with a button.
      pointer(1 + i, e.pointerId, e, i == 1 && e.button == -1);
    });
    on(canvas, 'pointerleave', (e) => pointer(12, e.pointerId, e));
    on(window, 'paste', (e) => { webText = e.clipboardData.getData('text/plain') || null; });
    on(canvas, 'wheel', (e) => {
      e.preventDefault();
      var s = devicePixelRatio * [1, 16, canvas.clientHeight][e.deltaMode];
      var p = pointer(5, 0, e);
      HEAPF32[(p + 36) >> 2] = e.deltaX * s;
      HEAPF32[(p + 40) >> 2] = e.deltaY * s;
    });
    on(canvas, 'contextmenu', (e) => e.preventDefault());
    // The browser keeps its shortcuts and function keys.
    on(window, 'keydown keyup', (e, i) => {
      if (!(e.ctrlKey || e.metaKey || e.altKey || /^F\d/.test(e.code))) e.preventDefault();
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
    on(document, 'visibilitychange', (e) => push(document.hidden ? 11 : 10, 0, e));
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
  },

  web_js_start__deps: ['$webDead', '$webCatch', '$webListen', 'web_step'],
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
    // A step may only suspend if it was started like this.
    var step = WebAssembly.promising ? WebAssembly.promising(_web_step) : _web_step;
    var frame = async () => {
      if (webDead) return;
      try { if (await step()) requestAnimationFrame(frame); } catch (e) { webCatch(e); }
    };
    frame();
  },
});
