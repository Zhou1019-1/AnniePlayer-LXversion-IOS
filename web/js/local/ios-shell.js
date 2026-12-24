'use strict';
/* iOS 适配层脚本（2026-11-11）
 *
 * 做四件事：
 *   1. 给 <html> 打 ios / ios-phone / ios-tablet 标记（CSS 靠它生效）
 *   2. iOS 上固定用 AM 主题（另外两套是桌面窗口布局，没有移动版）
 *   3. 往 AM 顶栏注入「抽屉」按钮，把侧栏做成抽屉；点遮罩或点导航即收起
 *   4. 视口变化（横竖屏）时更新 phone/tablet 标记
 *
 * 桌面端不会执行任何注入：非 iOS 直接 return。
 */
(function () {
  var ua = navigator.userAgent || '';
  var isIPadOS = navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1;
  var isIOS = /iPad|iPhone|iPod/.test(ua) || isIPadOS;
  if (!isIOS) return;

  var html = document.documentElement;
  html.classList.add('ios');
  window.__ANNIE_IOS = true;

  // ---- 2) 固定 AM 主题（桌面窗口布局的 plus/fb2k 没有移动版）----
  try {
    var theme = localStorage.getItem('annieplayer.theme');
    if (theme !== 'am') {
      localStorage.setItem('annieplayer.theme', 'am');
      html.dataset.theme = 'am';
    }
  } catch (e) { }

  function updateFormFactor() {
    var w = Math.min(window.innerWidth, window.innerHeight);
    var phone = w < 700;
    html.classList.toggle('ios-phone', phone);
    html.classList.toggle('ios-tablet', !phone);
  }
  updateFormFactor();
  window.addEventListener('resize', updateFormFactor);
  window.addEventListener('orientationchange', function () {
    setTimeout(updateFormFactor, 120);
  });

  // ---- 3) 抽屉 ----
  function openDrawer() {
    html.classList.add('ios-drawer');
  }
  function closeDrawer() {
    html.classList.remove('ios-drawer');
  }
  window.__annieIOSDrawer = { open: openDrawer, close: closeDrawer };

  function installDrawer() {
    var root = document.getElementById('am-root');
    if (!root) return false;
    var body = root.querySelector('.am-body');
    var topbar = root.querySelector('.am-topbar');
    if (!body || !topbar) return false;

    // 遮罩
    if (!document.getElementById('ios-scrim')) {
      var scrim = document.createElement('div');
      scrim.id = 'ios-scrim';
      scrim.addEventListener('click', closeDrawer);
      body.appendChild(scrim);
    }

    // 顶栏最左侧的抽屉按钮
    if (!document.getElementById('ios-drawer-btn')) {
      var btn = document.createElement('button');
      btn.id = 'ios-drawer-btn';
      btn.className = 'am-tbtn';
      btn.title = '曲库 / 歌单';
      btn.setAttribute('aria-label', '打开侧栏');
      btn.innerHTML =
        '<svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" ' +
        'stroke-width="1.8" stroke-linecap="round" aria-hidden="true">' +
        '<path d="M4 7h16M4 12h16M4 17h16"/></svg>';
      btn.addEventListener('click', function (e) {
        e.stopPropagation();
        if (html.classList.contains('ios-drawer')) closeDrawer();
        else openDrawer();
      });
      topbar.insertBefore(btn, topbar.firstChild);
    }

    // 点侧栏里的任意导航项就收起抽屉
    if (!body.__iosNavBound) {
      body.__iosNavBound = true;
      body.addEventListener('click', function (e) {
        var t = e.target;
        while (t && t !== body) {
          if (t.classList && (t.classList.contains('am-nav') || t.classList.contains('am-side-h'))) {
            closeDrawer();
            return;
          }
          t = t.parentNode;
        }
      }, true);
    }
    return true;
  }

  // ---- 4) iPhone 首启收起歌词面板 ----
  //   AM 主题默认把歌词面板开着（桌面是右侧一栏，没影响）；
  //   iPhone 上它变成全屏浮层，会把整个界面盖住（半透明磨砂 → 看起来像白屏）。
  //   只在本次页面加载里关一次，之后用户自己开就保持。
  var lyricsClosedOnce = false;
  function closeLyricsOnPhone() {
    if (lyricsClosedOnce) return;
    if (!html.classList.contains('ios-phone')) return;
    var root = document.getElementById('am-root');
    if (!root) return;
    lyricsClosedOnce = true;
    if (!root.classList.contains('am-lyr-on')) return;
    root.classList.remove('am-lyr-on');
    var fold = document.querySelector('.am-lyr-fold');
    if (fold) {
      fold.textContent = '❮';
      fold.title = '展开歌词面板';
    }
  }

  // ---- 5) 图标字形：强制「文本风格」----
  //   AM 主题的按钮用的是 Unicode 符号（⏮ ▶ ⏭ 🗕 💬 …）。macOS 的 WebKit 默认按文本字形画，
  //   iOS 会按 emoji 字形画（蓝色圆角方块）——顶栏那排按钮全变成蓝方块。
  //   Unicode 文本变体选择符 VS15(U+FE0E) 可以强制文本风格；纯 emoji 字符（🔒🔊）无文本字形，
  //   这里用 CSS font-variant-emoji: text 兜底（iOS 17+ 支持）。
  var GLYPHS = '⏮▶⏭⏸⇥🗕💬🔗🌙🎨🔊⤢⚙⏲🔓🔒🎤📥📋🗑📁←→↑↓';
  function normalizeGlyphs() {
    var root = document.getElementById('am-root');
    if (!root) return;
    var nodes = root.querySelectorAll('.am-tbtn, .am-nav-ico, .am-lyr-fold, .am-lyr-set, .am-btn, .am-mini-btn');
    for (var i = 0; i < nodes.length; i++) {
      var t = (nodes[i].textContent || '').trim();
      if (t.length === 1 && GLYPHS.indexOf(t) >= 0) {
        // ⏸ 在 iOS 上没有可用的文本字形（VS15 无效，永远画成蓝色 emoji），
        // 直接换成两根竖条，和 ▶ 的视觉重量对齐。
        nodes[i].textContent = (t === '\u23F8') ? '\u275A\u275A' : t + '\uFE0E';
      }
    }
  }

  // AM 主题的 DOM 由 am-dom.js 构建，可能晚于本脚本；这里轮询 + MutationObserver 双保险
  var tries = 0;
  var timer = setInterval(function () {
    tries++;
    closeLyricsOnPhone();
    normalizeGlyphs();
    if ((installDrawer() && lyricsClosedOnce) || tries > 100) clearInterval(timer);
  }, 100);

  // 字形会被播放/暂停等状态切换重写成 emoji 字形 → 持续（节流）复检
  var glyphTimer = setInterval(normalizeGlyphs, 800);
  setTimeout(function () { clearInterval(glyphTimer); }, 120000);

  if (window.MutationObserver) {
    var pending = false;
    var mo = new MutationObserver(function () {
      if (pending) return;
      pending = true;
      // 渲染风暴时不要每次都跑；合并到下一帧
      requestAnimationFrame(function () {
        pending = false;
        closeLyricsOnPhone();
        normalizeGlyphs();
        if (installDrawer()) mo.disconnect();
      });
    });
    var observeRoot = function () {
      var r = document.getElementById('am-root');
      if (!r) { setTimeout(observeRoot, 200); return; }
      mo.observe(r, { childList: true, subtree: true });
    };
    observeRoot();
  }
})();
