'use strict';
/* VST实验区 —— VST3 效果器链（一期）
 * 引擎端：VstFxSlot/VstFxInstance（PcmFloatSource 内 EQ 之前块级处理，崩溃自动旁通）。
 * 本模块：localStorage 持久化槽位配置（路径/启用/插件状态 base64）→ 引擎 vst.* RPC；
 * 启动时自动恢复链（引擎就绪后排队的 RPC 会自然等待）；设置中心「效果器」页调用 mount 挂载 UI。 */
(function () {
  var LS_KEY = 'annieplayer.vstfx';

  function loadCfg() {
    try {
      var c = JSON.parse(localStorage.getItem(LS_KEY) || 'null');
      if (c && Array.isArray(c.slots)) return c;
    } catch (e) { }
    return { slots: [] };
  }
  var cfg = loadCfg();           // { slots: [{path, name, enabled, stateB64}] }
  var runtime = { restored: false, restoring: false };
  var listeners = [];
  var stateSaveTimers = {};      // path → timer（参数变更后防抖收编插件状态）

  function persist() { try { localStorage.setItem(LS_KEY, JSON.stringify(cfg)); } catch (e) { } }
  function emit() { for (var i = 0; i < listeners.length; i++) listeners[i](); }
  function cfgByPath(path) {
    for (var i = 0; i < cfg.slots.length; i++) if (cfg.slots[i].path === path) return cfg.slots[i];
    return null;
  }

  /* 引擎能力：macOS 后端 VST3 宿主是否真的在（第二阶段才有）。
   * 判定来自引擎 status.vstAvailable；后端明说 false 时，所有操作直接给中文原因，
   * 绝不让「添加成功但没加载」这种假象出现。 */
  var vstCaps = { known: false, available: false, reason: '正在读取 VST3 宿主状态…' };
  function probeVst() {
    // ⚠️ 只有「能力真变了」才 emit：面板 renderFxSlots 会订阅 onChange，
    //    而 ensureReady() 每次都 probeVst()；无条件 emit 会形成
    //    render → ensureReady → probe → emit → render 的无限异步循环（渲染进程直接被杀）。
    function apply(av, reason) {
      var changed = !vstCaps.known || vstCaps.available !== av || vstCaps.reason !== reason;
      vstCaps.known = true;
      vstCaps.available = av;
      vstCaps.reason = reason;
      if (changed) emit();
    }
    return window.mine.engine('status').then(function (s) {
      var av = !!(s && s.vstAvailable === true);
      apply(av, av ? '' : 'VST3 宿主尚未实现（macOS 后端第二阶段）');
      return vstCaps;
    }).catch(function (e) {
      apply(false, '读取引擎状态失败：' + ((e && e.message) ? e.message : '引擎未响应'));
      return vstCaps;
    });
  }

  /* 引擎调用：ok:false 视为失败抛错（带后端给的中文原因） */
  function E(method, params) {
    if (!window.mine || !window.mine.engine) {
      return Promise.reject(new Error('引擎桥不可用，无法操作 VST3'));
    }
    return window.mine.engine('vst.' + method, params || {}).then(function (r) {
      if (r && r.ok === false) throw new Error(r.error || r.reason || ('VST ' + method + ' 被引擎拒绝'));
      return r;
    }, function (e) {
      throw new Error('VST ' + method + ' 调用失败：' + ((e && e.message) ? e.message : '引擎未响应'));
    });
  }

  /* 启动恢复：按持久化配置顺序重建链（引擎未就绪时 RPC 排队等待）。
   * ⚠️ 每个 path 每会话只尝试一次（restoreTried）：
   *    旧写法失败时 runtime.restored 保持 false，而设置页每次渲染都会 ensureReady()→restore()，
   *    后端真接上后会把「已经加进引擎的插件再 add 一遍」→ 链里出现重复槽位。
   *    现在：尝试过的记下来，不再重试；用户在页面里手动添加/移除外，链以引擎为准。 */
  var restoreTried = {};
  function restore() {
    if (runtime.restored || runtime.restoring || !cfg.slots.length) return;
    var todo = cfg.slots.filter(function (s) { return !restoreTried[s.path]; });
    if (!todo.length) { runtime.restored = true; return; }
    runtime.restoring = true;
    (async function () {
      for (var i = 0; i < todo.length; i++) {
        var s = todo[i];
        restoreTried[s.path] = true;
        try {
          var r = await E('add', { path: s.path });
          if (r && r.slot && r.slot.name) s.name = r.slot.name;
          if (r && r.slot && s.stateB64) { try { await E('setState', { id: r.slot.id, stateB64: s.stateB64 }); } catch (e) { } }
          if (r && r.slot && s.enabled === false) { try { await E('enable', { id: r.slot.id, on: false }); } catch (e) { } }
        } catch (e) { /* 插件文件缺失/加载失败：保留配置，UI 显示为「未加载」，不重复重试 */ }
      }
      runtime.restored = true;
      runtime.restoring = false;
      persist(); emit();
    })();
  }

  /* 参数变更后 800ms 防抖：从引擎收编当前实例状态回持久化（切歌/重启后恢复） */
  function scheduleStateSave(id, path) {
    clearTimeout(stateSaveTimers[path]);
    stateSaveTimers[path] = setTimeout(function () {
      E('state', { id: id }).then(function (r) {
        var c = cfgByPath(path);
        if (c && r.stateB64) { c.stateB64 = r.stateB64; persist(); }
      }).catch(function () { });
    }, 800);
  }

  var fx = {
    get cfg() { return cfg; },
    onChange: function (cb) { listeners.push(cb); return function () { var i = listeners.indexOf(cb); if (i >= 0) listeners.splice(i, 1); }; },

    list: function () { return E('list').then(function (r) { return r.slots || []; }); },
    scan: function () { return E('scan').then(function (r) { return r.items || []; }); },

    addPath: async function (path) {
      if (!vstCaps.known) await probeVst();
      if (!vstCaps.available) throw new Error(vstCaps.reason || 'VST3 宿主尚未实现');
      if (cfgByPath(path)) throw new Error('该插件已在链中');
      var r = await E('add', { path: path });
      // 后端真加了槽位才算成功（老实现只看 ok:true，桩返回会被当成添加成功）
      if (!r || !r.slot || r.slot.id == null) {
        throw new Error('后端没有返回插件槽位（VST3 宿主可能尚未实现）');
      }
      cfg.slots.push({ path: path, name: (r.slot && r.slot.name) || path, enabled: true, stateB64: '' });
      restoreTried[path] = true;
      runtime.restored = true;   // 已经实时加进引擎了，别让后续 restore() 再 add 一遍
      persist(); emit();
      return r.slot;
    },

    remove: async function (id, path) {
      await E('remove', { id: id });
      var i = cfg.slots.findIndex(function (s) { return s.path === path; });
      if (i >= 0) cfg.slots.splice(i, 1);
      persist(); emit();
    },

    enable: async function (id, path, on) {
      await E('enable', { id: id, on: !!on });
      var c = cfgByPath(path);
      if (c) c.enabled = !!on;
      persist(); emit();
    },

    move: async function (id, path, dir) {
      await E('move', { id: id, dir: dir });
      var i = cfg.slots.findIndex(function (s) { return s.path === path; });
      var j = i + (dir < 0 ? -1 : 1);
      if (i >= 0 && j >= 0 && j < cfg.slots.length) {
        var t = cfg.slots[i]; cfg.slots[i] = cfg.slots[j]; cfg.slots[j] = t;
      }
      persist(); emit();
    },

    params: function (id) { return E('params', { id: id }); },

    /* 插件原生界面（独立悬浮窗，挂在播放中的活实例上；未播放引擎会拒绝） */
    openEditor: function (id) { return E('openEditor', { id: id }); },
    closeEditor: function (id) { return E('closeEditor', { id: id }); },

    setParam: function (id, path, paramId, value) {
      return E('setParam', { id: id, paramId: paramId, value: value }).then(function (r) {
        scheduleStateSave(id, path);
        return r;
      });
    },

    /* 打开面板时调用：确保已恢复 + 返回引擎侧槽位（附能力信息，供 UI 显示禁用理由） */
    ensureReady: function () {
      restore();
      return probeVst().then(function () {
        return fx.list().catch(function (e) {
          console.warn('[fx] 读取 VST 槽位失败：' + ((e && e.message) ? e.message : e));
          return [];
        });
      });
    },
    caps: function () { return vstCaps; },
    probe: probeVst,
  };

  /* ---------------- V3.5.9：效果器方案（整套链配置的保存/切换） ---------------- */
  var PRESET_KEY = 'annieplayer.vstfx.presets';
  function loadPresets() { try { var a = JSON.parse(localStorage.getItem(PRESET_KEY) || '[]'); return Array.isArray(a) ? a : []; } catch (e) { return []; } }
  function savePresets(list) { try { localStorage.setItem(PRESET_KEY, JSON.stringify(list.slice(0, 30))); } catch (e) { } }
  function deepCopy(o) { return JSON.parse(JSON.stringify(o)); }
  function findPreset(id) { var all = loadPresets(); for (var i = 0; i < all.length; i++) if (all[i].id === id) return all[i]; return null; }
  /* 收编当前链各槽状态并返回方案对象（不写预设列表） */
  async function captureCurrent(name) {
    var slots = await fx.list().catch(function () { return []; });
    for (var i = 0; i < slots.length; i++) {
      var s = slots[i];
      if (s.broken) continue;
      try {
        var r = await E('state', { id: s.id });
        var c = cfgByPath(s.path);
        if (c && r.stateB64) c.stateB64 = r.stateB64;
      } catch (e) { }
    }
    persist();
    return { id: 'p' + Date.now().toString(36), name: name, slots: deepCopy(cfg.slots), at: Date.now() };
  }
  async function applyPresetObject(p) {
    var cur = await fx.list().catch(function () { return []; });
    for (var j = 0; j < cur.length; j++) { try { await E('remove', { id: cur[j].id }); } catch (e) { } }
    cfg.slots = [];
    var failed = 0;
    for (var k = 0; k < p.slots.length; k++) {
      var ps = p.slots[k];
      try {
        var r = await E('add', { path: ps.path });
        if (ps.stateB64) { try { await E('setState', { id: r.slot.id, stateB64: ps.stateB64 }); } catch (e) { } }
        if (ps.enabled === false) { try { await E('enable', { id: r.slot.id, on: false }); } catch (e) { } }
        cfg.slots.push({ path: ps.path, name: ps.name, enabled: ps.enabled !== false, stateB64: ps.stateB64 || '' });
      } catch (e) { failed++; }
    }
    runtime.restored = true;
    p.slots.forEach(function (ps) { restoreTried[ps.path] = true; });
    persist(); emit();
    return { total: p.slots.length, failed: failed };
  }

  fx.presets = {
    list: loadPresets,
    /* 保存当前链为方案：先收编各槽最新参数状态（live 实例可能刚调过），再深拷贝快照 */
    saveAs: async function (name) {
      var preset = await captureCurrent(name);
      var list = loadPresets();
      list.unshift(preset);
      savePresets(list);
      return preset;
    },
    /* 切换方案：清空当前链 → 按方案逐槽重建（含参数状态与启停）；缺失插件跳过不中断 */
    apply: async function (id) {
      var p = findPreset(id);
      if (!p) throw new Error('方案不存在');
      return applyPresetObject(p);
    },
    remove: function (id) {
      savePresets(loadPresets().filter(function (x) { return x.id !== id; }));
    },
    /* V3.5.11：导出当前链为 .anniefx.json（不写预设列表） */
    exportCurrent: async function () {
      if (!cfg.slots.length) throw new Error('当前链为空，先添加插件');
      var p = await captureCurrent('导出方案 ' + new Date().toLocaleString());
      var text = JSON.stringify({ app: 'annie-player', kind: 'vstfx-preset', version: 1, preset: p }, null, 2);
      var out = await window.mine.vstPresetExport(text); // null = 用户取消
      if (out == null) return null;
      // 主进程桩会回 {ok:true}（没有文件路径）——不能当成「已导出」
      if (typeof out === 'object') {
        if (out.ok === false) throw new Error(out.error || out.reason || '导出被主进程拒绝');
        if (out.path) return out.path;
        throw new Error('主进程没有返回导出文件路径（效果器方案导出尚未实现）');
      }
      return out;
    },
    /* V3.5.11：导入 .anniefx.json 到预设列表（返回新方案，不自动应用） */
    import: async function () {
      var text = await window.mine.vstPresetImport();
      if (!text) return null;
      var obj; try { obj = JSON.parse(text); } catch (e) { throw new Error('文件不是有效 JSON'); }
      var p = obj && obj.preset ? obj.preset : obj;
      if (!p || !Array.isArray(p.slots)) throw new Error('文件不是有效的效果器方案');
      p.id = 'p' + Date.now().toString(36);
      p.name = String(p.name || '导入方案');
      var list = loadPresets();
      list.unshift(p);
      savePresets(list);
      return p;
    }
  };

  /* V3.5.11：A/B 快速对比——第一次点击存当前链快照，之后在当前链与快照间来回切换 */
  fx.ab = {
    snap: null,
    toggle: async function () {
      if (!fx.ab.snap) { fx.ab.snap = await captureCurrent('A/B 快照'); return { stored: true }; }
      var cur = await captureCurrent('A/B 当前');
      await applyPresetObject(fx.ab.snap);
      fx.ab.snap = cur;
      return { stored: false };
    },
    clear: function () { fx.ab.snap = null; }
  };

  window.annieFx = fx;

  /* 引擎崩溃旁通通知 → 刷新 UI 徽标 */
  try {
    window.mine.onEngineEvent(function (event, d) {
      if (event === 'notify' && d && typeof d.text === 'string' && d.text.indexOf('VST') >= 0) emit();
    });
  } catch (e) { }

  /* 启动即恢复（引擎 sidecar 就绪前排队的调用会在就绪后执行） */
  if (cfg.slots.length) setTimeout(restore, 0);
})();
