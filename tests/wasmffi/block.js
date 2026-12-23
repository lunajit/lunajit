// The host refuses to create modules after startup.
if (typeof WebAssembly != 'undefined') {
  WebAssembly.Module = function () { throw new WebAssembly.CompileError('blocked'); };
}
