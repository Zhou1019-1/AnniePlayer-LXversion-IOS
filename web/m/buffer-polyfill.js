// 从 web/index.html 抽出的 Buffer polyfill（洛雪 SDK 依赖，2026-11-11）
// Buffer polyfill（Node 特有，浏览器没有）
(function(){
  if (typeof window.Buffer !== 'undefined') return;
  function BufferPoly(arr) {
    if (typeof arr === 'number') return new Uint8Array(arr);
    if (typeof arr === 'string') return new TextEncoder().encode(arr);
    return new Uint8Array(arr);
  }
  BufferPoly.from = function(src, enc) {
    const __r = (function(){
    if (typeof src === 'string') {
      if (enc === 'base64') {
        const bin = atob(src);
        const out = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
        return out;
      }
      if (enc === 'hex') {
        const out = new Uint8Array(src.length / 2);
        for (let i = 0; i < out.length; i++) out[i] = parseInt(src.substr(i*2, 2), 16);
        return out;
      }
      return new TextEncoder().encode(src);
    }
    if (src instanceof ArrayBuffer) return new Uint8Array(src);
    if (ArrayBuffer.isView(src)) return new Uint8Array(src.buffer, src.byteOffset, src.byteLength);
    return Uint8Array.from(src);
    })();
    return BufferPoly.__wrap(__r);
  };
  BufferPoly.alloc = n => new Uint8Array(n);
  BufferPoly.concat = arrs => {
    const total = arrs.reduce((n, a) => n + a.length, 0);
    const out = new Uint8Array(total);
    let off = 0;
    for (const a of arrs) { out.set(a, off); off += a.length; }
    return __wrap(out);
  };

  // 给 Uint8Array 挂 toString('hex'|'base64')
  function __wrap(u8) {
    if (u8.__wrapped) return u8;
    const origToString = Uint8Array.prototype.toString;
    Object.defineProperty(u8, 'toString', {
      value: function(enc) {
        if (enc === 'hex') {
          return Array.from(this).map(b => b.toString(16).padStart(2, '0')).join('');
        }
        if (enc === 'base64') {
          let s = '';
          for (let i = 0; i < this.length; i++) s += String.fromCharCode(this[i]);
          return btoa(s);
        }
        return origToString.call(this);
      },
      writable: true, configurable: true,
    });
    u8.__wrapped = true;
    return u8;
  }
  BufferPoly.__wrap = __wrap;
  BufferPoly.isBuffer = x => x instanceof Uint8Array;
  BufferPoly.allocUnsafe = n => new Uint8Array(n);
  // Uint8Array 转 hex 字符串（Buffer.concat 之后经常用）
  BufferPoly.from('', 'utf8');
  BufferPoly.byteLength = s => (typeof s === 'string' ? new TextEncoder().encode(s).length : s.byteLength);
  window.Buffer = BufferPoly;
})();
