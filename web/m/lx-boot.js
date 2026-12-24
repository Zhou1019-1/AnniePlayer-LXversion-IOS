/* 洛雪音源运行时（从 web/index.html 的 module 脚本块原样抽出，2026-11-11）
 *
 * 为什么手机界面也要这一份：
 *   tx / wy / mg 三个平台的「搜索」走的是洛雪 SDK（window.__lxSearch），
 *   桌面页在 index.html 里内联了这段引导代码；手机页没有 → 那三个平台搜出来永远是空的
 *   （实测：iOS 上只有 kw/kg 有结果，tx/wy/mg 全是 0 条）。
 *
 * 功能：
 *   · 把 window.fetch 的外网请求转给原生 URLSession（WKWebView 不走系统代理）
 *   · 加载 /lx-gen/index.js（平台接口实现）与 crypto-js
 *   · 加载 /lx-runtime/lx-sandbox.js + /lx-sources/xinghai.js（播放地址/歌词音源脚本）
 *   · 暴露 window.__lxSearch / __lxSongUrl / __sourceUrl / __sourcePic / __sourceLyric
 */
/* 2026-12-04：补齐 __andCall（导入音源加载器依赖它，而它从来没被定义过
 *   → 「设置里导入音源」写进本地后，运行时永远不会加载，属于静默失败）。
 *   桥接窗口：window.mine.streamSourcesList() 取清单，window.mine.readFile(path) 读脚本。 */
window.__andCall = async function (method, args) {
  try {
    if (!window.mine) return null;
    if (method === 'listImportedSources') {
      const list = await window.mine.streamSourcesList();
      const arr = Array.isArray(list) ? list.filter(function (s) { return s && s.enabled }) : [];
      return JSON.stringify(arr);
    }
    if (method === 'readSource') {
      const name = args && args[0];
      if (!name) return null;
      const list = await window.mine.streamSourcesList();
      const item = (list || []).filter(function (s) { return s && s.name === name; })[0];
      if (!item || !item.path) return null;
      const f = await window.mine.readFile(item.path);
      if (!f || !f.ok || !f.text) return null;
      return JSON.stringify(f.text);
    }
  } catch (e) {
    console.log('ANDCALL_ERR: ' + (e && e.message || e));
  }
  return null;
};

// 延迟加载洛雪 SDK（等页面就绪）
// ⚠️ 桥接 fetch（2026-10-21）：
//    WKWebView 的网络进程不走系统代理，导致所有外网请求失败。
//    解法：把 fetch 重定向到 Swift 的 URLSession（它走系统代理）。
(function() {
  const origFetch = window.fetch;
  window.__nativeFetch = async function(url, opts = {}) {
    const reqId = 'nf_' + Math.random().toString(36).slice(2);
    return new Promise((resolve, reject) => {
      window.__nfPending = window.__nfPending || {};
      window.__nfPending[reqId] = { resolve, reject };
      const body = opts.body ? String(opts.body) : null;
      window.webkit.messageHandlers.mine.postMessage({
        id: -1,
        method: 'nativeFetch',
        args: [{ reqId, url: String(url), method: opts.method || 'GET',
                 headers: opts.headers || {}, body }],
      });
      setTimeout(() => {
        if (window.__nfPending[reqId]) {
          delete window.__nfPending[reqId];
          reject(new Error('timeout'));
        }
      }, 30000);
    });
  };
  // Swift 回调
  window.__nfResolve = function(reqId, ok, payload) {
    const p = (window.__nfPending || {})[reqId];
    if (!p) return;
    delete window.__nfPending[reqId];
    if (!ok) { p.reject(new Error(payload || 'fetch failed')); return; }
    // 模拟 Response 对象
    p.resolve({
      ok: payload.status >= 200 && payload.status < 300,
      status: payload.status,
      headers: { get: k => payload.headers?.[k] ?? null, forEach: cb => Object.entries(payload.headers||{}).forEach(([k,v]) => cb(v,k)) },
      text: async () => payload.body,
      json: async () => JSON.parse(payload.body),
      arrayBuffer: async () => {
        // ⚠️ 文本响应在 body 里，二进制在 bodyB64 里（2026-10-21 修）
        if (payload.bodyB64) {
          const bin = atob(payload.bodyB64);
          const out = new Uint8Array(bin.length);
          for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
          return out.buffer;
        }
        return new TextEncoder().encode(payload.body || '').buffer;
      },
    });
  };
  // ⚠️ 只把外网请求转给 Swift（2026-10-21）：
  //    本地相对路径（/lx-sources/xxx.js 等）走原生 fetch，
  //    否则 Swift 的 URL(string:) 解析不了，报 unsupported URL。
  window.fetch = function(input, init) {
    const url = typeof input === 'string' ? input : (input && input.url) || '';
    const isExternal = /^https?:\/\//i.test(url);
    if (isExternal) return window.__nativeFetch(input, init);
    return origFetch(input, init);
  };
})();

// 洛雪 SDK 封装 —— 供 Swift 桥接调用
window.__lxSearch = async function(provider, keywords, page, limit) {
  for (let i = 0; i < 75 && !window.__lxSdk; i++) {
    await new Promise(r => setTimeout(r, 200));
  }
  if (!window.__lxSdk) throw new Error('音源服务未就绪');
  const sdk = window.__lxSdk;
  const src = sdk[provider];
  if (!src || !src.musicSearch) throw new Error('平台 ' + provider + ' 不支持搜索');
  const r = await src.musicSearch.search(keywords, page || 1, limit || 30);
  return r;
};
window.__lxSongUrl = async function(provider, songInfo, quality) {
  // 等 SDK 就绪（最多 15 秒）
  for (let i = 0; i < 75 && !window.__lxSdk; i++) {
    await new Promise(r => setTimeout(r, 200));
  }
  if (!window.__lxSdk) throw new Error('音源服务未就绪');
  const sdk = window.__lxSdk;
  const src = sdk[provider];
  if (!src || !src.getMusicUrl) throw new Error('平台 ' + provider + ' 不支持播放');
  return await src.getMusicUrl(songInfo, quality || '320k');
};
window.__lxLyric = async function(provider, songInfo) {
  if (!window.__lxSdk) throw new Error('SDK 未加载');
  const src = window.__lxSdk[provider];
  if (!src || !src.getLyric) return null;
  return await src.getLyric(songInfo);
};

(async () => {
  try {
    // 先加载 crypto-js（crypto shim 依赖它）
    const cjs = await import('/lx-gen/shims/crypto-js.js');
    window.CryptoJS = cjs.default;
    console.log('CRYPTOJS ready: ' + (cjs.default && cjs.default.MD5 ? 'yes' : 'no'));

    const mod = await import('/lx-gen/index.js');
    const sdk = mod.default || mod;
    window.__lxSdk = sdk;
    if (sdk.init) sdk.init({});

    // ---- 加载自定义音源脚本（洛雪格式）----
    try {
      const { createSandbox } = await import('/lx-runtime/lx-sandbox.js');
      const sb = createSandbox();
      globalThis.lx = sb.lx;
      window.__lxSandbox = sb;

      /* 2026-11-16：kulao.js 换进来之后在线播放整个不通（它的 lx 协议初始化与我们的沙箱冲突），
       *   先回退到 xinghai.js —— kg/kw/wy 之前实测能出直链、能播。
       *   tx/mg 的替代源另外单独验证通过再开，不再混在一起改。 */
      const srcPath = '/lx-sources/xinghai.js';
      const srcCode = await (await fetch(srcPath)).text();
      console.log('LX_SOURCE_FILE: ' + srcPath);
      // 脚本用 globalThis.lx，直接在函数作用域里求值
      const fn = new Function('globalThis', srcCode);
      fn(globalThis);
      console.log('LX_SOURCE: 已加载，handlers=' + Object.keys(sb.handlers).join(','));

      // 告诉脚本初始化完成
      sb.lx.send(sb.EVENT_NAMES.inited, {
        status: true,
        openDevTools: false,
        sources: {
          kw: { name: '酷我音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
          kg: { name: '酷狗音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
          tx: { name: 'QQ音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
          wy: { name: '网易云', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
          mg: { name: '咪咕音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac'] },
        },
      });

      /* ===== 2026-11-16 主人：多找点公开音源（洛雪那种）=====
       * 每个脚本单独一个沙箱（各自注册 lx 处理器，共用一份会互相覆盖），
       * 取播放地址时按顺序挨个试，谁先给出可用 url 就用谁。
       * 全部失败就当没源，不影响原有 xinghai 链路。 */
      window.__lxSbx = [];
      var PUB_SOURCES = [
        'pub-1010.js',
        'pub-nianxin.js', 'pub-ikun.js', 'pub-grass.js',
        'pub-flower.js', 'pub-huibq.js', 'pub-yiyin.js', 'pub-juhe.js'
      ];
      (async function loadPublicSources() {
        for (var i = 0; i < PUB_SOURCES.length; i++) {
          var name = PUB_SOURCES[i];
          try {
            var r404 = await fetch('/lx-sources/' + name);
            if (!r404 || !r404.ok) continue;   // 2026-12-04：bundle 里没这个文件就静默跳过（以前会去 eval 404 页面 → SyntaxError 噪音）
            var code = await r404.text();
            var sbx = createSandbox();
            var prevLx = globalThis.lx;
            globalThis.lx = sbx.lx;
            try { new Function('globalThis', code)(globalThis); } finally { globalThis.lx = prevLx; }
            try {
              sbx.lx.send(sbx.EVENT_NAMES.inited, {
                status: true, openDevTools: false,
                sources: {
                  kw: { name: '酷我音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                  kg: { name: '酷狗音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                  tx: { name: 'QQ音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                  wy: { name: '网易云', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                  mg: { name: '咪咕音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] }
                }
              });
            } catch (e2) {}
            window.__lxSbx.push({ name: name, sb: sbx });
            console.log('LX_PUB: 已加载 ' + name);
          } catch (e) {
            console.log('LX_PUB: 加载失败 ' + name + ' ' + e);
          }
        }
      })();

      /* ===== 用户从外部导入的音源（2026-11-17 主人要求）=====
       * 原生把脚本存在私有目录，这里启动时拉清单、逐个注入独立沙箱，
       * 和内置公开源一起参与取流兜底。 */
      /* 单个导入源的注入逻辑抽出来，导入后可以**立刻生效**，不用重启 */
      async function injectImported(name) {
        try {
          var code = await window.__andCall('readSource', [name]);
          code = code && JSON.parse(code);
          if (!code) return false;
          var sbx = createSandbox();
          var prev = globalThis.lx;
          globalThis.lx = sbx.lx;
          try { new Function('globalThis', code)(globalThis); } finally { globalThis.lx = prev; }
          try {
            sbx.lx.send(sbx.EVENT_NAMES.inited, {
              status: true, openDevTools: false,
              sources: {
                kw: { name: '酷我音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                kg: { name: '酷狗音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                tx: { name: 'QQ音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                wy: { name: '网易云', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                mg: { name: '咪咕音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] }
              }
            });
          } catch (e2) {}
          window.__lxSbx.push({ name: '导入:' + name, sb: sbx });
          console.log('LX_IMPORT: 已加载 ' + name);
          return true;
        } catch (e) { console.log('LX_IMPORT: 失败 ' + e); return false; }
      }
      window.__lxInjectSource = injectImported;

      (async function loadImportedSources() {
        try {
          if (!window.__andCall) return;
          var list = await window.__andCall('listImportedSources');
          list = (list && JSON.parse(list)) || [];
          for (var i = 0; i < list.length; i++) {
            try {
              var code = await window.__andCall('readSource', [list[i].name]);
              code = code && JSON.parse(code);
              if (!code) continue;
              var sbx = createSandbox();
              var prev = globalThis.lx;
              globalThis.lx = sbx.lx;
              try { new Function('globalThis', code)(globalThis); } finally { globalThis.lx = prev; }
              try {
                sbx.lx.send(sbx.EVENT_NAMES.inited, {
                  status: true, openDevTools: false,
                  sources: {
                    kw: { name: '酷我音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                    kg: { name: '酷狗音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                    tx: { name: 'QQ音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                    wy: { name: '网易云', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] },
                    mg: { name: '咪咕音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k','320k','flac','flac24bit'] }
                  }
                });
              } catch (e2) {}
              window.__lxSbx.push({ name: '导入:' + list[i].name, sb: sbx });
              console.log('LX_IMPORT: 已加载 ' + list[i].name);
            } catch (e) { console.log('LX_IMPORT: 失败 ' + e); }
          }
        } catch (e) { }
      })();

      // 对外接口：拿封面
      window.__sourcePic = async function(provider, info) {
        try {
          return await sb.invoke('pic', provider, { musicInfo: info });
        } catch(e) { return ''; }
      };
      // 对外接口：拿歌词
      window.__sourceLyric = async function(provider, info) {
        try {
          return await sb.invoke('lyric', provider, { musicInfo: info });
        } catch(e) { return null; }
      };

      // 对外接口：拿播放地址
      window.__sourceUrl = async function(provider, info, quality) {
        var type = quality || '320k';
        var direct = '';
        try {
          direct = await sb.invoke('musicUrl', provider, { type: type, musicInfo: info });
        } catch (e) {}
        if (direct && typeof direct === 'string' && direct.length > 8) return direct;
        /* 公开音源挨个试（主人要求：多源兜底） */
        var list = window.__lxSbx || [];
        for (var i = 0; i < list.length; i++) {
          try {
            var u = await list[i].sb.invoke('musicUrl', provider, { type: type, musicInfo: info });
            if (u && typeof u === 'string' && u.length > 8) {
              console.log('LX_PUB: 取流成功 ' + list[i].name + ' / ' + provider);
              return u;
            }
          } catch (e) {}
        }
        return direct || '';
      };

      console.log('LX_SOURCE: 就绪');
    } catch (e) {
      console.error('LX_SOURCE_ERR: ' + e.message);
    }
    console.log('SDK_OK: ' + Object.keys(sdk).join(','));
    if (sdk.sources?.sources) {
      console.log('SOURCES: ' + sdk.sources.sources.map(s => s.name + '(' + s.id + ')').join(', '));
    }
  } catch (e) {
    console.error('SDK_ERR: ' + e.message);
  }
})();
