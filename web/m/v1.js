/* ============================================================================
 * 安妮 V1 · 只有播放页的逻辑
 *
 * 原则（照 AM 的工程做法）：
 *   · 这一页只做三件事：显示当前曲目、控制播放、拖动进度
 *   · 所有原生能力都走既有桥接（window.mine.*），不新开一套
 *   · 失败一律显示在界面上（不静默失败）
 * 曲目来源：测试版没有曲库 UI，所以启动就搜一首固定关键词，取第一条能播的。
 * ========================================================================== */

const $ = (id) => document.getElementById(id);
const QUALITY = '320k';
const DEMO_KEYWORD = '周杰伦';
/* 酷狗/网易的搜索结果带真封面，酷我只有艺人头像（常常不是图）——先试带封面的 */
const DEMO_PROVIDERS = ['kg', 'wy', 'kw', 'tx', 'mg'];

const state = {
  list: [],
  index: 0,
  playing: false,
  duration: 0,
  position: 0,
  dragging: false,
  quality: '',
};

/* ---------- 小工具 ---------- */
function fmt(sec) {
  if (!isFinite(sec) || sec < 0) sec = 0;
  const m = Math.floor(sec / 60);
  const s = Math.floor(sec % 60);
  return m + ':' + String(s).padStart(2, '0');
}
function setHint(text) { $('hint').textContent = text || ''; }
function setSrc(text) { $('src-line').textContent = text || ''; }
function waitFor(cond, timeout = 8000, step = 60) {
  return new Promise((resolve, reject) => {
    const t0 = Date.now();
    (function tick() {
      if (cond()) return resolve();
      if (Date.now() - t0 > timeout) return reject(new Error('等待原生桥接超时'));
      setTimeout(tick, step);
    })();
  });
}

/* ---------- 画面 ---------- */
function paintArt(url) {
  const img = $('art-img');
  const bg = $('bg-img');
  if (!url) {
    img.removeAttribute('src');
    $('art-empty').style.display = 'grid';
    bg.style.backgroundImage = 'none';
    return;
  }
  $('art-empty').style.display = 'none';
  let settled = false;
  const fail = () => { if (settled) return; settled = true; $('art-empty').style.display = 'grid'; };
  img.onload = () => { settled = true; };
  img.onerror = fail;
  /* 酷我的艺人图接口有时很慢：4 秒还没到就当没有封面，别让界面一直空着 */
  setTimeout(() => { if (!settled && !img.complete) fail(); }, 4000);
  img.src = url;
  bg.style.backgroundImage = 'url("' + String(url).replace(/"/g, '\\"') + '")';
}
function paintTrack() {
  const t = state.list[state.index] || null;
  $('title').textContent = t ? (t.title || t.name || '未知曲目') : '没有可播放的歌';
  $('artist').textContent = t ? (t.artist || t.singer || '未知歌手') : '—';
  paintArt(t ? (t.cover || t.img || '') : '');
  setSrc(state.quality ? '正在播放 · ' + state.quality.toUpperCase() : '正在准备');
}
function paintPlayIcon() {
  $('ico-play').style.display = state.playing ? 'none' : 'block';
  $('ico-pause').style.display = state.playing ? 'block' : 'none';
  document.body.classList.toggle('paused', !state.playing);
}
function paintTimes() {
  if (state.dragging) return;
  const d = state.duration || 0;
  $('t-cur').textContent = fmt(state.position);
  $('t-rem').textContent = '-' + fmt(Math.max(0, d - state.position));
  if (d > 0) $('scrubber').value = String(Math.round((state.position / d) * 1000));
}

function applyProgress(d) {
  if (!d || typeof d !== 'object') return;
  if (typeof d.duration === 'number' && d.duration > 0) state.duration = d.duration;
  if (typeof d.position === 'number') state.position = d.position;
  if (typeof d.playing === 'boolean' && d.playing !== state.playing) {
    state.playing = d.playing;
    paintPlayIcon();
  }
  paintTimes();
}

/* ---------- 播放 ---------- */
async function findFirstPlayable() {
  for (const pf of DEMO_PROVIDERS) {
    setSrc('正在搜索 ' + pf.toUpperCase());
    let res = null;
    try {
      res = await window.mine.streamSearch({ provider: pf, keywords: DEMO_KEYWORD, page: 1, limit: 20 });
    } catch (e) {
      console.warn('[V1] search fail', pf, e);
    }
    const songs = (res && res.songs) || [];
    if (!songs.length) continue;
    state.list = songs.map((s) => Object.assign({}, s, { provider: pf }));
    state.index = 0;
    return true;
  }
  return false;
}

async function loadAndPlay(index) {
  if (!state.list.length) return;
  const i = (index + state.list.length) % state.list.length;
  state.index = i;
  const song = state.list[i];
  paintTrack();
  setSrc('正在取地址 · ' + song.provider.toUpperCase());
  setHint('测试版 · ' + (song.provider || '').toUpperCase());

  let r = null;
  try {
    r = await window.mine.streamSongUrl({ provider: song.provider, quality: QUALITY, song });
  } catch (e) {
    console.warn('[V1] songUrl fail', e);
  }
  const url = r && (r.url || r.src);
  if (!url) {
    setSrc('取不到播放地址（这个来源暂时没有）');
    setHint('换下一首再试…');
    setTimeout(() => loadAndPlay(i + 1), 600);
    return;
  }
  state.quality = (r.quality || QUALITY);

  try {
    await window.mine.engine('volume', { volume: 0 });
    await window.mine.engine('play', { path: url });
    // 淡入（和主版本一致：不留一刀切的开头）
    let v = 0;
    const t0 = Date.now();
    (function fade() {
      const k = Math.min(1, (Date.now() - t0) / 260);
      v = k;
      window.mine.engine('volume', { volume: v });
      if (k < 1) requestAnimationFrame(fade);
    })();
    state.playing = true;
    paintPlayIcon();
    setSrc('正在播放 · ' + state.quality.toUpperCase());
  } catch (e) {
    setSrc('播放失败：' + (e && e.message ? e.message : e));
  }
}

/* ---------- 事件绑定 ---------- */
function bindControls() {
  $('btn-play').addEventListener('click', async () => {
    state.playing = !state.playing;
    paintPlayIcon();
    try {
      await window.mine.engine(state.playing ? 'resume' : 'pause');
    } catch (e) {
      setSrc('操作失败：' + (e && e.message ? e.message : e));
      state.playing = !state.playing;
      paintPlayIcon();
    }
  });
  $('btn-prev').addEventListener('click', () => loadAndPlay(state.index - 1));
  $('btn-next').addEventListener('click', () => loadAndPlay(state.index + 1));

  const sc = $('scrubber');
  const beginDrag = () => { state.dragging = true; };
  const endDrag = async () => {
    if (!state.dragging) return;
    state.dragging = false;
    const d = state.duration || 0;
    if (d <= 0) return;
    const target = (Number(sc.value) / 1000) * d;
    state.position = target;
    paintTimes();
    try { await window.mine.engine('seek', { position: target }); }
    catch (e) { setSrc('跳转失败：' + (e && e.message ? e.message : e)); }
  };
  sc.addEventListener('pointerdown', beginDrag);
  sc.addEventListener('touchstart', beginDrag, { passive: true });
  sc.addEventListener('pointerup', endDrag);
  sc.addEventListener('touchend', endDrag);
  sc.addEventListener('input', () => {
    const d = state.duration || 0;
    if (!d) return;
    const p = (Number(sc.value) / 1000) * d;
    $('t-cur').textContent = fmt(p);
    $('t-rem').textContent = '-' + fmt(Math.max(0, d - p));
  });

  $('btn-collapse').addEventListener('click', () => {
    // 测试版只有这一页，"收起"就是暂停并显示提示（不做假跳转）
    setHint('V1 测试版没有主界面，这里是唯一一页');
  });
  $('btn-more').addEventListener('click', () => {
    setHint('V1 测试版：只有播放页，暂无菜单');
  });
}

/* ---------- 启动 ---------- */
async function boot() {
  paintPlayIcon();
  paintTimes();
  try {
    await waitFor(() => window.mine && typeof window.mine.engine === 'function');
  } catch (e) {
    setSrc('原生桥接没起来');
    setHint(String(e.message || e));
    return;
  }

  /* 这一版只有播放页：把原生底栏和 mini 播放条收起来（它们本来是给主界面用的） */
  try { if (window.mine.nativeBarsMode) window.mine.nativeBarsMode({ mode: 'none' }); } catch (e) {}

  /* 进度：桥接里没有 onPlayerProgress（只有 playerProgress 这个命令），
   *   所以接管 __mineEmit 拿到 Swift 推上来的进度，再补 500ms 轮询兜底。 */
  const prevEmit = window.__mineEmit;
  window.__mineEmit = function (ev, data) {
    if (ev === 'playerProgress' && data && typeof data === 'object') applyProgress(data);
    if (typeof prevEmit === 'function') { try { prevEmit(ev, data); } catch (e) {} }
  };
  setInterval(async () => {
    try {
      const st = await window.mine.engine('state');
      if (st && typeof st === 'object') applyProgress(st);
    } catch (e) {}
  }, 500);

  const ok = await findFirstPlayable();
  if (!ok) {
    $('title').textContent = '搜不到可播放的歌';
    $('artist').textContent = '检查网络或音源后端';
    setSrc('搜索失败');
    return;
  }
  await loadAndPlay(0);
}

bindControls();
boot();
