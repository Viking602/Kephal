package tern

const dagCanvasHTML = `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Kephal · 模板编辑器 & 节点编辑器</title>
<style>
  :root {
    --bg: #0e1018; --grid: rgba(255,255,255,0.055);
    --card: #171b29; --card-bd: rgba(255,255,255,0.12);
    --fg: #eef1f8; --muted: #8f98b2;
    --panel: rgba(22,26,40,0.95);
    --code-bg: #10131f;
    --accent: #6366f1; --green: #10b981; --amber: #f59e0b; --rose: #f43f5e; --cyan: #06b6d4;
  }
  html[data-theme="light"] {
    --bg: #f6f5fb; --grid: rgba(65,72,110,0.085);
    --card: #ffffff; --card-bd: rgba(76,56,150,0.15);
    --fg: #1c1f2e; --muted: #646d87;
    --panel: rgba(255,255,255,0.96);
    --code-bg: #fafafe;
  }
  * { box-sizing: border-box; user-select: none; }
  html, body {
    margin: 0; width: 100%; height: 100%; overflow: hidden;
    background-color: var(--bg);
    background-image: radial-gradient(var(--grid) 1.25px, transparent 1.25px);
    background-size: 22px 22px;
    color: var(--fg);
    font-family: system-ui, -apple-system, "PingFang SC", "Microsoft YaHei", sans-serif;
  }
  .btn {
    padding: 5px 10px; border-radius: 8px; font-size: 12px; font-weight: 560;
    border: 1px solid var(--card-bd); background: var(--card); color: var(--fg);
    cursor: pointer; transition: 0.14s; white-space: nowrap;
  }
  .btn:hover { border-color: var(--accent); }
  .btn.active { background: rgba(99,102,241,0.14); border-color: var(--accent); color: var(--accent); }
  .btn.primary { background: var(--accent); border-color: var(--accent); color: #fff; }
  .btn.danger { color: var(--rose); }
  .btn.danger:hover { border-color: var(--rose); background: rgba(244,63,94,0.1); }
  .sep { width: 1px; height: 16px; background: var(--card-bd); margin: 0 2px; }
  input, select, textarea {
    border-radius: 7px; border: 1px solid var(--card-bd);
    background: var(--card); color: var(--fg); font-size: 12px;
    padding: 5px 8px; user-select: text; font-family: inherit;
  }
  input:focus, select:focus, textarea:focus { outline: none; border-color: var(--accent); }

  /* ══════════════ STUDIO 1: TEMPLATE EDITOR (模板编辑器) ══════════════ */
  #template-studio { position: fixed; inset: 0; }
  #template-studio.hidden { display: none; }
  .pill-bar {
    position: fixed; z-index: 25;
    display: flex; align-items: center; gap: 6px;
    padding: 6px 9px; border-radius: 11px;
    background: var(--panel); border: 1px solid var(--card-bd);
    backdrop-filter: blur(12px);
    box-shadow: 0 6px 22px rgba(0,0,0,0.14);
  }
  #editor-top { left: 14px; top: 12px; }
  #canvas-controls { left: 14px; bottom: 14px; }
  #wf-name { width: 172px; font-weight: 600; }

  #add-menu {
    position: fixed; left: 14px; top: 54px; z-index: 30; width: 288px; max-height: 420px; overflow-y: auto;
    padding: 6px; border-radius: 12px; background: var(--panel);
    border: 1px solid var(--card-bd); box-shadow: 0 12px 32px rgba(0,0,0,0.22);
    display: none; flex-direction: column; gap: 3px;
  }
  #add-menu.open { display: flex; }
  .palette-item {
    display: flex; flex-direction: column; gap: 2px; padding: 7px 10px;
    border-radius: 8px; cursor: pointer; text-align: left; border: 0;
    background: transparent; color: var(--fg);
  }
  .palette-item:hover { background: rgba(99,102,241,0.12); }
  .palette-item strong { font-size: 12px; display: flex; align-items: center; gap: 6px; }
  .palette-item span { font-size: 10.5px; color: var(--muted); }

  #viewport { position: fixed; inset: 0; overflow: hidden; cursor: grab; }
  body.locked #viewport { cursor: default; }
  #viewport.panning { cursor: grabbing; }
  #world { position: absolute; left: 0; top: 0; width: 4000px; height: 2600px; transform-origin: 0 0; }
  svg#edges { position: absolute; inset: 0; width: 4000px; height: 2600px; overflow: visible; pointer-events: none; }
  svg#edges path.edge-hit { pointer-events: stroke; cursor: pointer; }

  .node {
    position: absolute; width: 262px; border-radius: 12px;
    background: var(--card); border: 1.5px solid var(--card-bd);
    box-shadow: 0 8px 24px rgba(0,0,0,0.13);
    cursor: move; transition: box-shadow 0.14s, border-color 0.14s;
  }
  body.locked .node { cursor: pointer; }
  .node.selected { border-color: var(--accent); box-shadow: 0 0 0 3px rgba(99,102,241,0.24), 0 10px 28px rgba(0,0,0,0.22); }
  .node-hdr {
    padding: 8px 11px; border-bottom: 1px solid var(--card-bd);
    display: flex; align-items: center; gap: 7px; font-size: 12.5px; font-weight: 650;
  }
  .ntitle { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .badge {
    font-size: 10px; padding: 1px 6px; border-radius: 99px; font-weight: 600;
    margin-left: auto; white-space: nowrap; flex-shrink: 0;
  }
  .node-body { padding: 8px 22px 9px 11px; font-size: 11.5px; color: var(--muted); line-height: 1.45; min-height: 68px; }
  .ndesc { display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
  .sandbox-tag {
    display: inline-block; margin-top: 6px; padding: 2px 6px; border-radius: 5px;
    font-family: ui-monospace, monospace; font-size: 10px;
    background: rgba(99,102,241,0.11); color: var(--fg);
  }
  .port {
    position: absolute; width: 11px; height: 11px; border-radius: 50%;
    background: var(--card); border: 2px solid var(--accent);
    cursor: crosshair; z-index: 6;
  }
  body.locked .port { pointer-events: none; opacity: 0.45; }
  .port.in { left: -6px; top: 54px; transform: translateY(-50%); }
  .port.out { right: -6px; transform: translateY(-50%); }
  .port:hover { transform: translateY(-50%) scale(1.3); background: var(--accent); }
  .port-lbl {
    position: absolute; right: 9px; transform: translateY(-50%);
    font-size: 9.5px; font-family: ui-monospace, monospace; color: var(--muted);
    background: var(--card); padding: 0 3px; border-radius: 4px; pointer-events: none;
  }

  #inspector {
    position: fixed; right: 14px; top: 12px; bottom: 14px; width: 348px; z-index: 26;
    padding: 14px; border-radius: 13px; background: var(--panel);
    border: 1px solid var(--card-bd); backdrop-filter: blur(14px);
    box-shadow: 0 12px 34px rgba(0,0,0,0.22);
    font-size: 12px; overflow-y: auto; display: none; flex-direction: column;
  }
  #inspector.open { display: flex; }
  #inspector h4 { margin: 0 0 8px 0; font-size: 13.5px; display: flex; align-items: center; justify-content: space-between; }
  #inspector label { display: block; color: var(--muted); margin: 8px 0 3px; font-size: 11px; font-weight: 560; }
  #inspector input, #inspector select, #inspector textarea { width: 100%; }
  #inspector textarea {
    resize: vertical; min-height: 104px; line-height: 1.48;
    font-family: ui-monospace, "JetBrains Mono", "SF Mono", monospace; font-size: 11.5px;
  }
  .prop-box {
    margin-top: 8px; padding: 8px 10px; border-radius: 9px;
    border: 1px dashed var(--card-bd); background: rgba(99,102,241,0.04);
  }

  #dsl-pane {
    position: fixed; inset: 58px 14px 14px 14px; z-index: 24;
    display: none; flex-direction: column; border-radius: 13px;
    background: var(--panel); border: 1px solid var(--card-bd);
    box-shadow: 0 10px 30px rgba(0,0,0,0.18); overflow: hidden;
  }
  #dsl-pane.open { display: flex; }
  #dsl-hdr {
    padding: 8px 14px; border-bottom: 1px solid var(--card-bd);
    display: flex; align-items: center; gap: 8px; font-size: 12px;
  }
  .code-area {
    flex: 1; width: 100%; border: 0; border-radius: 0; outline: none; resize: none; padding: 14px 16px;
    background: var(--code-bg); color: var(--fg); user-select: text;
    font-family: ui-monospace, "JetBrains Mono", "SF Mono", Menlo, monospace;
    font-size: 12.5px; line-height: 1.55;
  }

  /* ══════════════ STUDIO 2: NODE PLUGIN EDITOR (节点编辑器) ══════════════ */
  #node-studio {
    position: fixed; inset: 0; display: none;
    background: var(--bg);
  }
  #node-studio.active { display: grid; grid-template-columns: 256px minmax(340px, 1fr) 44%; }
  .ns-col { height: 100%; overflow-y: auto; border-right: 1px solid var(--card-bd); display: flex; flex-direction: column; }
  .ns-col:last-child { border-right: 0; overflow: hidden; }
  .ns-hdr {
    padding: 10px 14px; border-bottom: 1px solid var(--card-bd); background: var(--panel);
    display: flex; align-items: center; gap: 8px; flex-shrink: 0;
  }
  .node-list-item {
    margin: 4px 8px; padding: 9px 11px; border-radius: 9px; cursor: pointer;
    border: 1px solid transparent; background: transparent; text-align: left; color: var(--fg);
  }
  .node-list-item:hover { background: rgba(99,102,241,0.08); }
  .node-list-item.active { background: var(--card); border-color: var(--accent); box-shadow: 0 2px 10px rgba(0,0,0,0.08); }
  .ns-form { padding: 14px 18px 28px; display: flex; flex-direction: column; gap: 12px; }
  .ns-sec {
    padding: 12px 14px; border-radius: 11px; background: var(--card); border: 1px solid var(--card-bd);
  }
  .ns-sec h5 { margin: 0 0 8px 0; font-size: 12.5px; display: flex; align-items: center; justify-content: space-between; }
  .grid2 { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; }
  .grid2 label, .ns-sec label { display: block; font-size: 11px; color: var(--muted); margin-bottom: 3px; }
  .grid2 input, .grid2 select, .ns-sec input.full, .ns-sec select.full { width: 100%; }
  .dyn-row { display: flex; gap: 6px; align-items: center; margin-top: 6px; }
  .dyn-row input, .dyn-row select { flex: 1; min-width: 0; }
</style>
</head>
<body>

<!-- ══════════════════ 1. 模板编辑器 (WORKFLOW TEMPLATE EDITOR) ══════════════════ -->
<div id="template-studio">
  <div class="pill-bar" id="editor-top">
    <button class="btn active" id="tab-visual">画布组装</button>
    <button class="btn" id="tab-dsl">&lt;/&gt; 模板 JSON</button>
    <div class="sep"></div>
    <input id="wf-name" type="text" placeholder="模板名称" title="编排流模板名称">
    <button class="btn" id="btn-add-node">+ 从节点库添加 ▾</button>
    <button class="btn" id="btn-new-blank" title="新建空白编排模板">新建模板</button>
    <button class="btn" id="btn-dup-tpl" title="复制当前模板为新自定义模板">另存副本</button>
    <button class="btn primary" id="btn-save" title="保存当前编排模板 (Ctrl+S)">💾 保存模板</button>
    <button class="btn danger" id="btn-del-tpl" title="删除自定义模板（或恢复内置模板默认）">删除</button>
    <span id="save-badge" style="font-size:11px;color:var(--green);padding:0 4px;display:none">✓ 已保存</span>
  </div>

  <div id="add-menu"></div>

  <div id="viewport">
    <div id="world">
      <svg id="edges"></svg>
      <div id="nodes"></div>
    </div>
  </div>

  <div class="pill-bar" id="canvas-controls">
    <button class="btn" id="btn-center" title="将整个编排图自动缩放并正中对齐">⌖ 自动居中</button>
    <button class="btn" id="btn-lock" title="锁定时禁止拖动节点与画布，防止误触">🔓 允许拖拽</button>
    <div class="sep"></div>
    <button class="btn" id="btn-zoom-out" style="padding:5px 8px">−</button>
    <span id="zoom-lbl" style="font-size:11px;color:var(--muted);min-width:38px;text-align:center">100%</span>
    <button class="btn" id="btn-zoom-in" style="padding:5px 8px">+</button>
  </div>

  <div id="inspector">
    <h4><span id="insp-hdr-text">节点实例配置</span><span id="insp-close" style="cursor:pointer;color:var(--muted);font-weight:400">✕</span></h4>
    <div id="node-fields">
      <div style="display:flex;align-items:center;justify-content:space-between;gap:6px;padding:6px 8px;border-radius:8px;background:rgba(99,102,241,0.08)">
        <span style="font-size:11px;color:var(--muted)">原型插件: <strong id="insp-plugin-id" style="color:var(--fg)">-</strong></span>
        <button class="btn" id="insp-jump-node-ed" type="button" style="padding:3px 7px;font-size:11px">编辑节点原型 →</button>
      </div>

      <label>画布显示名称</label>
      <input id="insp-name" type="text">

      <div id="insp-props-wrap" class="prop-box" style="display:none">
        <div style="font-size:11px;font-weight:650;color:var(--accent);margin-bottom:4px">节点插件参数表单 (Properties)</div>
        <div id="insp-props-fields"></div>
      </div>

      <div class="grid2" style="margin-top:8px">
        <div>
          <label>执行器覆盖</label>
          <select id="insp-runner">
            <option value="claude">Claude Code</option>
            <option value="codex">OpenAI Codex</option>
            <option value="agy">Antigravity AGY</option>
            <option value="pi">Pi</option>
            <option value="dim">DimAgent</option>
            <option value="shell">Shell / 脚本 (无 AI)</option>
            <option value="mude-1.0">Mu (mude 1.0)</option>
            <option value="openjev-9b">OpenJev-9B</option>
            <option value="human">人工确认</option>
          </select>
        </div>
        <div>
          <label>多分支出口桩 (逗号分隔)</label>
          <input id="insp-outputs" type="text" placeholder="passed, retry">
        </div>
      </div>

      <label>沙盒隔离边界</label>
      <input id="insp-sandbox" type="text">

      <label id="insp-prompt-lbl">本实例指令 / 脚本覆盖</label>
      <textarea id="insp-prompt"></textarea>

      <div style="display:flex;gap:6px;margin-top:12px">
        <button class="btn primary" id="insp-launch" type="button" style="flex:1">单独运行节点</button>
        <button class="btn" id="insp-dup" type="button">复制</button>
        <button class="btn danger" id="insp-del-node" type="button">删除</button>
      </div>
      <div id="insp-msg" style="margin-top:7px;font-size:11px;color:var(--green);line-height:1.4;display:none"></div>
    </div>

    <div id="edge-fields" style="display:none">
      <label>连线起点 → 终点</label>
      <input id="edge-endpoints" type="text" disabled>
      <label>触发分支端口 / 流转条件</label>
      <input id="edge-label" type="text" placeholder="例如: accepted, retry < 3, passed">
      <button class="btn danger" id="edge-delete" type="button" style="margin-top:12px;width:100%">删除此连线</button>
    </div>
  </div>

  <div id="dsl-pane">
    <div id="dsl-hdr">
      <button class="btn" id="dsl-cancel" type="button">← 返回画布</button>
      <strong>模板 JSON DSL 编辑器</strong>
      <span style="color:var(--muted)">支持 Esc 快速退出 · 与可视化画布双向同步</span>
      <span id="dsl-err" style="color:var(--rose);margin-left:auto"></span>
      <button class="btn" id="dsl-format" type="button">格式化</button>
      <button class="btn primary" id="dsl-apply" type="button">应用到画布并保存</button>
      <button class="btn" id="dsl-close-x" type="button" title="关闭 JSON 编辑器 (Esc)">✕</button>
    </div>
    <textarea class="code-area" id="dsl-textarea" spellcheck="false"></textarea>
  </div>
</div>

<!-- ══════════════════ 2. 节点编辑器 (NODE PLUGIN STUDIO) ══════════════════ -->
<div id="node-studio">
  <!-- Left: Node Plugin Library -->
  <div class="ns-col" style="background:var(--panel)">
    <div class="ns-hdr">
      <strong style="font-size:13px;flex:1">节点插件库</strong>
      <button class="btn primary" id="ns-new-btn">+ 新建节点</button>
    </div>
    <div id="ns-list" style="padding:6px 0;flex:1;overflow-y:auto"></div>
  </div>

  <!-- Center: Declarative Schema, Ports, Sandbox & Form Designer -->
  <div class="ns-col">
    <div class="ns-hdr">
      <strong style="font-size:13px">节点声明与表单设计器</strong>
      <span style="font-size:11px;color:var(--muted)">保存后自动同步至「模板编辑器」节点库</span>
    </div>
    <div class="ns-form">
      <div class="ns-sec">
        <h5>1. 基础标识</h5>
        <div class="grid2">
          <div><label>节点插件 ID (目录名)</label><input id="np-id" type="text" placeholder="如 gui-fps-check"></div>
          <div><label>节点显示名称</label><input id="np-name" type="text" placeholder="如 播放器帧率黑盒检测"></div>
          <div>
            <label>分类</label>
            <select id="np-cat">
              <option value="agent">🤖 AI 角色节点 (agent)</option>
              <option value="exec">🐚 跨语言脚本工具 (exec)</option>
              <option value="verification">🧪 物理黑盒验收 (verification)</option>
              <option value="judge">⚖️ System-1 判断器 (judge)</option>
              <option value="trigger">⚡ 触发入口 (trigger)</option>
              <option value="gate">✅ 人工门禁 (gate)</option>
            </select>
          </div>
          <div><label>版本号</label><input id="np-ver" type="text" value="0.1.0"></div>
        </div>
        <label style="margin-top:8px">功能描述</label>
        <input class="full" id="np-desc" type="text" placeholder="说明该可复用节点的输入、职责与产出">
      </div>

      <div class="ns-sec">
        <h5>2. 输入桩与多分支输出桩 (Ports)</h5>
        <div class="grid2">
          <div><label>输入桩 Inputs (逗号分隔)</label><input id="np-inputs" type="text" placeholder="main"></div>
          <div><label>输出分支桩 Outputs (在模板画布生成对应连线桩)</label><input id="np-outputs" type="text" placeholder="passed, regression, retry"></div>
        </div>
      </div>

      <div class="ns-sec">
        <h5>3. 执行器与物理沙盒挂载 (Runner & Sandbox)</h5>
        <div class="grid2">
          <div>
            <label>执行形态 (runner.kind)</label>
            <select id="np-rkind">
              <option value="exec">exec · 脚本/二进制（纯人工确定性逻辑）</option>
              <option value="agent">agent · CLI Agent 角色模板</option>
              <option value="jev">jev · mude-1.0 本地判断门禁</option>
              <option value="human">human · 人工审批放行</option>
            </select>
          </div>
          <div>
            <label>默认运行时 / 解释器</label>
            <select id="np-rruntime">
              <option value="shell">Shell / Python (本地或容器)</option>
              <option value="claude">Claude Code</option>
              <option value="codex">OpenAI Codex</option>
              <option value="agy">Antigravity (AGY)</option>
              <option value="pi">Pi</option>
              <option value="dim">DimAgent</option>
              <option value="mude-1.0">Mu (mude 1.0)</option>
              <option value="human">Human</option>
            </select>
          </div>
          <div>
            <label>沙盒隔离模式</label>
            <select id="np-sbmode">
              <option value="worktree">worktree (白盒隔离工作树)</option>
              <option value="container">container (物理黑盒容器)</option>
              <option value="readonly">readonly (全仓只读审查)</option>
              <option value="host">host (宿主机直接执行)</option>
              <option value="blackboard">blackboard (零源码黑板判断)</option>
            </select>
          </div>
          <div>
            <label>启动命令 (exec 节点有效，空格分隔)</label>
            <input id="np-rcmd" type="text" placeholder="sh entrypoint.sh 或 python3 entrypoint.py">
          </div>
        </div>
        <div style="display:flex;gap:16px;margin-top:8px;font-size:11.5px">
          <label style="display:flex;align-items:center;gap:5px;cursor:pointer;color:var(--fg)"><input id="np-gpu" type="checkbox" style="width:auto"> 开启 GPU 渲染直通 (/dev/dri)</label>
          <label style="display:flex;align-items:center;gap:5px;cursor:pointer;color:var(--fg)"><input id="np-audio" type="checkbox" style="width:auto"> 挂载虚拟声卡 (null-sink)</label>
        </div>
        <div style="margin-top:8px">
          <div style="display:flex;align-items:center;justify-content:space-between">
            <label style="margin:0">目录读写隔离规则 (Mounts: rw / ro / deny)</label>
            <button class="btn" id="np-add-mount" type="button" style="padding:2px 8px;font-size:11px">+ 添加目录规则</button>
          </div>
          <div id="np-mounts-list"></div>
        </div>
      </div>

      <div class="ns-sec">
        <h5>
          <span>4. 节点配置表单设计器 (Properties Schema)</span>
          <button class="btn" id="np-add-prop" type="button" style="padding:3px 8px;font-size:11px">+ 添加表单参数</button>
        </h5>
        <div style="font-size:11px;color:var(--muted);margin-bottom:6px">在此定义的参数，会在「模板编辑器」选中该节点时自动渲染为可视化输入表单，并通过环境变量 <code>KEPHAL_NODE_PROPS_JSON</code> 注入脚本。</div>
        <div id="np-props-list"></div>
      </div>
    </div>
  </div>

  <!-- Right: Script / Prompt / node.json Code IDE -->
  <div class="ns-col">
    <div class="ns-hdr">
      <button class="btn active" id="ns-tab-script">脚本 / Prompt 源码</button>
      <button class="btn" id="ns-tab-json">node.json 声明</button>
      <input id="np-script-name" type="text" style="width:128px;font-family:ui-monospace,monospace;font-size:11.5px" placeholder="entrypoint.sh">
      <div style="margin-left:auto;display:flex;gap:6px;align-items:center">
        <span id="ns-msg" style="font-size:11px;color:var(--green)"></span>
        <button class="btn" id="ns-test-btn" type="button">⚡ 试跑节点</button>
        <button class="btn primary" id="ns-save-btn" type="button">💾 保存节点</button>
        <button class="btn danger" id="ns-del-btn" type="button">删除</button>
      </div>
    </div>
    <textarea class="code-area" id="ns-code" spellcheck="false"></textarea>
  </div>
</div>

<script>
(() => {
  // Preset Starter Templates: PR Merge 双盲验收流 · Bug 复现与修复流 · 新功能双轨契约流
  const params = new URLSearchParams(location.search);
  document.documentElement.setAttribute("data-theme", params.get("theme") || "dark");
  const token = params.get("token") || "";
  const terminalColors = params.has("terminalFg") && params.has("terminalBg")
    ? { Foreground: Number(params.get("terminalFg")), Background: Number(params.get("terminalBg")) }
    : undefined;
  const initTpl = params.get("tpl") || "pr_merge";
  let currentView = params.get("view") === "nodes" ? "nodes" : "template";

  const NODE_W = 262;
  let nodePlugins = [];

  const templates = {
    pr_merge: {
      id: "pr_merge",
      name: "PR Merge 双盲验收流",
      nodes: [
        { id: "n1", plugin_id: "supervisor-trigger", x: 55, y: 185, title: "主管发起 PR 验收", kind: "trigger", runner: "agy", sandbox: "readonly: . (ro)", outputs: ["contract", "diff_snapshot"], desc: "冻结 Base/PR 双产物与交互契约", prompt: "对比 main 分支梳理改动并冻结验收契约。" },
        { id: "n2", plugin_id: "gui-ab-pixel-bench", x: 385, y: 75, title: "GUI/行为黑盒测试", kind: "verification", runner: "shell", sandbox: "container: src=deny, tests=rw", outputs: ["passed", "regression"], desc: "物理屏蔽业务源码，测点击首帧与像素差分", prompt: "python3 entrypoint.py" },
        { id: "n3", plugin_id: "readonly-code-review", x: 385, y: 290, title: "强模型只读代码审查", kind: "agent", runner: "claude", sandbox: "readonly: . (ro)", outputs: ["approved", "revision"], desc: "审查架构边界、并发安全与测试覆盖", prompt: "执行全仓只读审查并输出结构化结论。" },
        { id: "n4", plugin_id: "mude-system1-gate", x: 720, y: 185, title: "Mu / Jev 门禁路由", kind: "jev", runner: "mude-1.0", sandbox: "blackboard", outputs: ["accepted", "retry", "human"], desc: "毫秒级分支路由 · max_loops=3", prompt: "Should this PR be accepted, retried, or escalated to human?" },
        { id: "n5", plugin_id: "human-merge-gate", x: 1045, y: 90, title: "人工终审 & Merge", kind: "gate", runner: "human", sandbox: "readonly: . (ro)", outputs: ["merged"], desc: "全部证据达标，确认合入", prompt: "汇总黑盒报告与审查结论等待人工确认。" },
        { id: "n6", plugin_id: "whitebox-coder", x: 1045, y: 275, title: "白盒修复 (禁改测试)", kind: "agent", runner: "codex", sandbox: "worktree: src=rw, tests=ro", outputs: ["done", "dispute"], desc: "修复业务源码，只读挂载 tests/", prompt: "根据门禁失败原因修复业务代码（严禁改动测试目录）。" }
      ],
      edges: [
        { from: "n1", fromPort: "contract", to: "n2", label: "contract" },
        { from: "n1", fromPort: "diff_snapshot", to: "n3", label: "diff_snapshot" },
        { from: "n2", fromPort: "passed", to: "n4", label: "黑盒证据" },
        { from: "n3", fromPort: "approved", to: "n4", label: "审查结论" },
        { from: "n4", fromPort: "accepted", to: "n5", label: "accepted" },
        { from: "n4", fromPort: "retry", to: "n6", label: "retry < 3" }
      ]
    },
    bug_fix: {
      id: "bug_fix",
      name: "Bug 复现与修复流",
      nodes: [
        { id: "b1", plugin_id: "supervisor-trigger", x: 60, y: 185, title: "解析 Bug / Issue", kind: "trigger", runner: "agy", sandbox: "readonly: . (ro)", outputs: ["repro_spec"], desc: "提取复现条件与期望行为", prompt: "提取 Issue 中的复现步骤。" },
        { id: "b2", plugin_id: "gui-ab-pixel-bench", x: 380, y: 185, title: "黑盒复现测试", kind: "verification", runner: "codex", sandbox: "container: src=deny, tests=rw", outputs: ["reproduced", "cannot_repro"], desc: "在无源码容器中编写失败复现用例", prompt: "编写稳定触发该 Bug 的黑盒测试。" },
        { id: "b3", plugin_id: "mude-system1-gate", x: 700, y: 185, title: "Mu 校验复现有效性", kind: "jev", runner: "mude-1.0", sandbox: "blackboard", outputs: ["matched", "retry"], desc: "判断报错特征是否命中 Issue", prompt: "Does the failing test accurately reproduce the bug?" },
        { id: "b4", plugin_id: "whitebox-coder", x: 1020, y: 185, title: "白盒修复源码", kind: "agent", runner: "claude", sandbox: "worktree: src=rw, tests=ro", outputs: ["done", "dispute"], desc: "只读挂载复现用例修复源码", prompt: "不修改测试的前提下修复源码使测试通过。" }
      ],
      edges: [
        { from: "b1", fromPort: "repro_spec", to: "b2", label: "repro_spec" },
        { from: "b2", fromPort: "reproduced", to: "b3", label: "失败日志" },
        { from: "b3", fromPort: "matched", to: "b4", label: "matched" }
      ]
    },
    feature: {
      id: "feature",
      name: "新功能双轨契约流",
      nodes: [
        { id: "f1", plugin_id: "supervisor-trigger", x: 60, y: 185, title: "冻结接口与交互契约", kind: "trigger", runner: "claude", sandbox: "readonly: . (ro)", outputs: ["track_src", "track_test"], desc: "输出接口 Schema 与行为规范", prompt: "定义清晰的接口契约供双轨并行实现。" },
        { id: "f2", plugin_id: "whitebox-coder", x: 390, y: 85, title: "白盒功能实现", kind: "agent", runner: "claude", sandbox: "worktree: src=rw, tests=ro", outputs: ["done"], desc: "按契约实现业务源码", prompt: "按契约实现核心业务源码。" },
        { id: "f3", plugin_id: "gui-ab-pixel-bench", x: 390, y: 285, title: "独立黑盒测试编写", kind: "verification", runner: "codex", sandbox: "container: src=deny, tests=rw", outputs: ["ready"], desc: "仅凭契约独立编写验收测试", prompt: "仅凭契约编写黑盒集成验收测试。" },
        { id: "f4", plugin_id: "shell-build-verify", x: 725, y: 185, title: "确定性构建与测试脚本", kind: "exec", runner: "shell", sandbox: "host: . (rw)", outputs: ["ok", "failed"], desc: "运行编译与全量测试命令", prompt: "go vet ./... && go test ./..." }
      ],
      edges: [
        { from: "f1", fromPort: "track_src", to: "f2", label: "契约" },
        { from: "f1", fromPort: "track_test", to: "f3", label: "契约" },
        { from: "f2", fromPort: "done", to: "f4", label: "源码" },
        { from: "f3", fromPort: "ready", to: "f4", label: "验收套件" }
      ]
    }
  };

  let state = JSON.parse(JSON.stringify(templates[initTpl] || templates.pr_merge));
  if (!templates[initTpl]) {
    state = {
      id: initTpl,
      name: "自定义编排模板",
      nodes: [
        { id: "n1", plugin_id: "supervisor-trigger", x: 160, y: 200, title: "开始触发", kind: "trigger", runner: "claude", sandbox: "worktree: rw", outputs: ["next"], desc: "模板入口节点", prompt: "在此编写第一步指令…" }
      ],
      edges: []
    };
  }

  const templateStudio = document.getElementById("template-studio");
  const nodeStudio = document.getElementById("node-studio");

  function switchStudio(view, focusPluginId) {
    currentView = view;
    if (view === "nodes") {
      templateStudio.classList.add("hidden");
      nodeStudio.classList.add("active");
      renderNodePluginList(focusPluginId);
    } else {
      nodeStudio.classList.remove("active");
      templateStudio.classList.remove("hidden");
      rebuildPaletteMenu();
      renderNodes();
      fitAndCenter();
    }
  }

  // ══════════════════ TEMPLATE STUDIO LOGIC ══════════════════
  let selectedNodeId = null;
  let selectedEdgeIdx = -1;
  let locked = false;
  let dslMode = false;
  let panX = 0, panY = 0, scale = 1;
  let connectingFrom = null;

  const world = document.getElementById("world");
  const nodesEl = document.getElementById("nodes");
  const edgesSvg = document.getElementById("edges");
  const viewport = document.getElementById("viewport");
  const wfNameInput = document.getElementById("wf-name");
  const addMenu = document.getElementById("add-menu");
  const saveBadge = document.getElementById("save-badge");
  const btnCenter = document.getElementById("btn-center");
  const btnLock = document.getElementById("btn-lock");
  const zoomLbl = document.getElementById("zoom-lbl");

  const insp = document.getElementById("inspector");
  const inspHdrText = document.getElementById("insp-hdr-text");
  const nodeFields = document.getElementById("node-fields");
  const edgeFields = document.getElementById("edge-fields");
  const inspPluginId = document.getElementById("insp-plugin-id");
  const inspName = document.getElementById("insp-name");
  const inspPropsWrap = document.getElementById("insp-props-wrap");
  const inspPropsFields = document.getElementById("insp-props-fields");
  const inspRunner = document.getElementById("insp-runner");
  const inspOutputs = document.getElementById("insp-outputs");
  const inspSandbox = document.getElementById("insp-sandbox");
  const inspPrompt = document.getElementById("insp-prompt");
  const inspLaunch = document.getElementById("insp-launch");
  const inspMsg = document.getElementById("insp-msg");
  const edgeEndpoints = document.getElementById("edge-endpoints");
  const edgeLabelInput = document.getElementById("edge-label");

  const dslPane = document.getElementById("dsl-pane");
  const dslTextarea = document.getElementById("dsl-textarea");
  const dslErr = document.getElementById("dsl-err");

  const kindMeta = {
    trigger:      { color: "#06b6d4", label: "Trigger" },
    verification: { color: "#f43f5e", label: "Blackbox" },
    blackbox:     { color: "#f43f5e", label: "Blackbox" },
    agent:        { color: "#6366f1", label: "Agent" },
    exec:         { color: "#14b8a6", label: "Exec Script" },
    shell:        { color: "#14b8a6", label: "Exec Script" },
    judge:        { color: "#f59e0b", label: "Judge" },
    jev:          { color: "#f59e0b", label: "Judge" },
    gate:         { color: "#10b981", label: "Gate" }
  };

  function formatMounts(sb) {
    if (!sb) return "worktree";
    const m = (sb.mounts || []).map(x => x.path + "=" + x.access).join(", ");
    return sb.mode + (m ? ": " + m : "");
  }

  function rebuildPaletteMenu() {
    addMenu.innerHTML = "";
    for (const np of nodePlugins) {
      const meta = kindMeta[np.category] || kindMeta[np.runner?.kind] || kindMeta.agent;
      const btn = document.createElement("button");
      btn.className = "palette-item";
      btn.innerHTML =
        '<strong><span style="width:8px;height:8px;border-radius:50%;background:' + meta.color + '"></span>' +
        '<span></span>' +
        '<span class="badge" style="background:' + meta.color + '22;color:' + meta.color + '">' + (np.runner?.kind || "node") + '</span></strong>' +
        '<span class="pdesc"></span>';
      btn.querySelectorAll("strong span")[1].textContent = np.name;
      btn.querySelector(".pdesc").textContent = np.description || np.id;
      btn.onclick = () => {
        addMenu.classList.remove("open");
        locked = false; syncLockUI();
        const id = "n" + Date.now().toString(36);
        const cx = Math.round(((window.innerWidth || 960) * 0.36 - panX) / scale);
        const cy = Math.round(((window.innerHeight || 640) * 0.42 - panY) / scale);
        const propVals = {};
        (np.properties || []).forEach(p => { if (p.default !== undefined) propVals[p.name] = p.default; });
        state.nodes.push({
          id,
          plugin_id: np.id,
          x: cx, y: cy,
          title: np.name,
          kind: np.category || np.runner?.kind || "agent",
          runner: np.runner?.runtime || (np.runner?.kind === "exec" ? "shell" : "claude"),
          sandbox: formatMounts(np.sandbox),
          outputs: (np.outputs && np.outputs.length) ? [...np.outputs] : ["next"],
          desc: np.description || "",
          prompt: np.script_body || "",
          prop_values: propVals
        });
        renderNodes();
        selectNode(id);
        saveState(false);
      };
      addMenu.appendChild(btn);
    }
    const createNodeJump = document.createElement("button");
    createNodeJump.className = "palette-item";
    createNodeJump.style.borderTop = "1px solid var(--card-bd)";
    createNodeJump.style.marginTop = "4px";
    createNodeJump.innerHTML = '<strong style="color:var(--accent)">+ 去「节点编辑器」创建新节点插件 →</strong><span>自定义脚本、多输出桩与参数表单</span>';
    createNodeJump.onclick = () => {
      addMenu.classList.remove("open");
      switchStudio("nodes");
    };
    addMenu.appendChild(createNodeJump);
  }

  function flashSaved() {
    saveBadge.style.display = "inline";
    clearTimeout(flashSaved._t);
    flashSaved._t = setTimeout(() => { saveBadge.style.display = "none"; }, 1800);
  }

  async function saveState(explicit) {
    state.name = wfNameInput.value.trim() || state.name || "未命名模板";
    if (dslMode) dslTextarea.value = JSON.stringify(state, null, 2);
    try {
      await fetch("/api/dag?token=" + encodeURIComponent(token), {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(state)
      });
      if (explicit) flashSaved();
    } catch (_) {}
  }

  function syncLockUI() {
    document.body.classList.toggle("locked", locked);
    btnLock.classList.toggle("active", locked);
    btnLock.textContent = locked ? "🔒 已锁定位置" : "🔓 允许拖拽";
  }

  function applyTransform() {
    world.style.transform = "translate(" + panX + "px," + panY + "px) scale(" + scale + ")";
    zoomLbl.textContent = Math.round(scale * 100) + "%";
  }

  function nodeHeight(n) {
    const outs = (n.outputs && n.outputs.length) ? n.outputs.length : 1;
    return Math.max(114, 48 + outs * 24);
  }

  function portYOffset(n, portName) {
    const outs = (n.outputs && n.outputs.length) ? n.outputs : ["next"];
    const idx = Math.max(0, outs.indexOf(portName));
    const h = nodeHeight(n);
    const bodyTop = 38;
    const span = h - bodyTop;
    return Math.round(bodyTop + ((idx + 1) / (outs.length + 1)) * span);
  }

  function fitAndCenter() {
    if (!state.nodes || !state.nodes.length) return;
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    for (const n of state.nodes) {
      const nh = nodeHeight(n);
      if (n.x < minX) minX = n.x;
      if (n.y < minY) minY = n.y;
      if (n.x + NODE_W > maxX) maxX = n.x + NODE_W;
      if (n.y + nh > maxY) maxY = n.y + nh;
    }
    const rightReserve = insp.classList.contains("open") ? 364 : 40;
    const vw = Math.max(360, (window.innerWidth || 1080) - rightReserve);
    const vh = window.innerHeight || 680;
    const graphW = Math.max(1, maxX - minX);
    const graphH = Math.max(1, maxY - minY);
    const fitScale = Math.min((vw - 90) / graphW, (vh - 150) / graphH);
    scale = Math.max(0.5, Math.min(1.04, fitScale));
    panX = Math.round((vw - graphW * scale) / 2 - minX * scale);
    panY = Math.round((vh - graphH * scale) / 2 - minY * scale + 12);
    applyTransform();
  }

  function renderEdges() {
    edgesSvg.innerHTML = "";
    const defs = document.createElementNS("http://www.w3.org/2000/svg", "defs");
    defs.innerHTML =
      '<marker id="arrow" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse"><path d="M 0 1 L 10 5 L 0 9 z" fill="#6366f1"/></marker>' +
      '<marker id="arrow-sel" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse"><path d="M 0 1 L 10 5 L 0 9 z" fill="#f59e0b"/></marker>';
    edgesSvg.appendChild(defs);
    (state.edges || []).forEach((e, idx) => {
      const a = state.nodes.find(n => n.id === e.from);
      const b = state.nodes.find(n => n.id === e.to);
      if (!a || !b) return;
      const x1 = a.x + NODE_W, y1 = a.y + portYOffset(a, e.fromPort || e.label);
      const x2 = b.x, y2 = b.y + 54;
      const dx = Math.max(60, Math.abs(x2 - x1) * 0.5);
      const d = "M " + x1 + " " + y1 + " C " + (x1 + dx) + " " + y1 + ", " + (x2 - dx) + " " + y2 + ", " + x2 + " " + y2;
      const isSel = idx === selectedEdgeIdx;

      const hit = document.createElementNS("http://www.w3.org/2000/svg", "path");
      hit.setAttribute("d", d);
      hit.setAttribute("fill", "none");
      hit.setAttribute("stroke", "transparent");
      hit.setAttribute("stroke-width", "14");
      hit.setAttribute("class", "edge-hit");
      hit.addEventListener("mousedown", (ev) => { ev.stopPropagation(); selectEdge(idx); });
      edgesSvg.appendChild(hit);

      const path = document.createElementNS("http://www.w3.org/2000/svg", "path");
      path.setAttribute("d", d);
      path.setAttribute("fill", "none");
      path.setAttribute("stroke", isSel ? "#f59e0b" : "#6366f1");
      path.setAttribute("stroke-width", isSel ? "3" : "2");
      path.setAttribute("marker-end", isSel ? "url(#arrow-sel)" : "url(#arrow)");
      edgesSvg.appendChild(path);

      if (e.label) {
        const txt = document.createElementNS("http://www.w3.org/2000/svg", "text");
        txt.setAttribute("x", String((x1 + x2) / 2));
        txt.setAttribute("y", String((y1 + y2) / 2 - 6));
        txt.setAttribute("text-anchor", "middle");
        txt.setAttribute("fill", isSel ? "#f59e0b" : "#8f98b2");
        txt.setAttribute("font-size", "10.5");
        txt.textContent = e.label;
        edgesSvg.appendChild(txt);
      }
    });
  }

  function renderInspectorProperties(n) {
    const plug = nodePlugins.find(p => p.id === n.plugin_id);
    const schema = (plug && plug.properties) ? plug.properties : [];
    if (!schema.length) {
      inspPropsWrap.style.display = "none";
      return;
    }
    inspPropsWrap.style.display = "block";
    inspPropsFields.innerHTML = "";
    if (!n.prop_values) n.prop_values = {};
    for (const prop of schema) {
      const lbl = document.createElement("label");
      lbl.textContent = (prop.label || prop.name) + " (" + prop.name + ")";
      const inp = document.createElement("input");
      inp.type = prop.type === "number" ? "number" : "text";
      inp.value = n.prop_values[prop.name] !== undefined ? n.prop_values[prop.name] : (prop.default || "");
      inp.addEventListener("input", () => {
        n.prop_values[prop.name] = inp.value;
        saveState(false);
      });
      inspPropsFields.appendChild(lbl);
      inspPropsFields.appendChild(inp);
    }
  }

  function selectNode(id) {
    selectedNodeId = id;
    selectedEdgeIdx = -1;
    for (const el of nodesEl.querySelectorAll(".node")) el.classList.toggle("selected", el.dataset.id === id);
    renderEdges();
    const n = state.nodes.find(x => x.id === id);
    if (!n) {
      insp.classList.remove("open");
      return;
    }
    insp.classList.add("open");
    inspHdrText.textContent = "节点实例配置";
    nodeFields.style.display = "block";
    edgeFields.style.display = "none";

    inspPluginId.textContent = n.plugin_id || "custom";
    inspName.value = n.title || "";
    inspRunner.value = n.runner || "claude";
    inspOutputs.value = (n.outputs || ["next"]).join(", ");
    inspSandbox.value = n.sandbox || "";
    inspPrompt.value = n.prompt || "";
    inspMsg.style.display = "none";
    renderInspectorProperties(n);
  }

  document.getElementById("insp-jump-node-ed").onclick = () => {
    const n = state.nodes.find(x => x.id === selectedNodeId);
    switchStudio("nodes", n ? n.plugin_id : null);
  };

  function selectEdge(idx) {
    selectedNodeId = null;
    selectedEdgeIdx = idx;
    for (const el of nodesEl.querySelectorAll(".node")) el.classList.remove("selected");
    renderEdges();
    const e = state.edges[idx];
    if (!e) { insp.classList.remove("open"); return; }
    const a = state.nodes.find(n => n.id === e.from);
    const b = state.nodes.find(n => n.id === e.to);
    insp.classList.add("open");
    inspHdrText.textContent = "连线条件配置";
    nodeFields.style.display = "none";
    edgeFields.style.display = "block";
    edgeEndpoints.value = (a ? a.title : e.from) + (e.fromPort ? " [" + e.fromPort + "]" : "") + " → " + (b ? b.title : e.to);
    edgeLabelInput.value = e.label || "";
  }

  document.getElementById("insp-close").onclick = () => {
    selectedNodeId = null; selectedEdgeIdx = -1;
    insp.classList.remove("open");
    renderNodes();
  };

  function renderNodes() {
    nodesEl.innerHTML = "";
    for (const n of (state.nodes || [])) {
      const meta = kindMeta[n.kind] || kindMeta.agent;
      const el = document.createElement("div");
      el.className = "node" + (n.id === selectedNodeId ? " selected" : "");
      el.dataset.id = n.id;
      el.style.left = n.x + "px";
      el.style.top = n.y + "px";
      el.style.minHeight = nodeHeight(n) + "px";
      el.innerHTML =
        '<div class="port in" data-port="in" title="输入桩"></div>' +
        '<div class="node-hdr">' +
          '<span style="width:8px;height:8px;border-radius:50%;flex-shrink:0;background:' + meta.color + '"></span>' +
          '<span class="ntitle"></span>' +
          '<span class="badge" style="background:' + meta.color + '22;color:' + meta.color + '">' + meta.label + '</span>' +
        '</div>' +
        '<div class="node-body">' +
          '<div class="ndesc"></div>' +
          '<span class="sandbox-tag"></span>' +
        '</div>';
      el.querySelector(".ntitle").textContent = n.title;
      el.querySelector(".ndesc").textContent = (n.desc || "") + " · [" + n.runner + "]";
      el.querySelector(".sandbox-tag").textContent = n.sandbox || "worktree";

      const outs = (n.outputs && n.outputs.length) ? n.outputs : ["next"];
      outs.forEach(pName => {
        const py = portYOffset(n, pName);
        if (outs.length > 1 || pName !== "next") {
          const pl = document.createElement("span");
          pl.className = "port-lbl";
          pl.style.top = py + "px";
          pl.textContent = pName;
          el.appendChild(pl);
        }
        const dot = document.createElement("div");
        dot.className = "port out";
        dot.dataset.port = "out";
        dot.dataset.portName = pName;
        dot.style.top = py + "px";
        dot.title = "从出口 [" + pName + "] 拖出连线";
        el.appendChild(dot);
      });

      el.addEventListener("mousedown", (e) => {
        e.stopPropagation();
        addMenu.classList.remove("open");
        if (!locked && e.target.dataset.port === "out") {
          connectingFrom = { id: n.id, port: e.target.dataset.portName || "next" };
          return;
        }
        selectNode(n.id);
        if (locked) return;
        const startX = e.clientX, startY = e.clientY;
        const origX = n.x, origY = n.y;
        let moved = false;
        const onMove = (ev) => {
          moved = true;
          n.x = Math.round(origX + (ev.clientX - startX) / scale);
          n.y = Math.round(origY + (ev.clientY - startY) / scale);
          el.style.left = n.x + "px";
          el.style.top = n.y + "px";
          renderEdges();
        };
        const onUp = () => {
          window.removeEventListener("mousemove", onMove);
          window.removeEventListener("mouseup", onUp);
          if (moved) saveState(false);
        };
        window.addEventListener("mousemove", onMove);
        window.addEventListener("mouseup", onUp);
      });

      el.querySelector(".port.in").addEventListener("mouseup", (e) => {
        if (locked) return;
        e.stopPropagation();
        if (connectingFrom && connectingFrom.id !== n.id) {
          state.edges.push({ from: connectingFrom.id, fromPort: connectingFrom.port, to: n.id, label: connectingFrom.port });
          renderEdges();
          selectEdge(state.edges.length - 1);
          saveState(false);
        }
        connectingFrom = null;
      });

      nodesEl.appendChild(el);
    }
    renderEdges();
  }

  viewport.addEventListener("mousedown", (e) => {
    addMenu.classList.remove("open");
    selectNode(null);
    if (locked) return;
    viewport.classList.add("panning");
    const sx = e.clientX - panX, sy = e.clientY - panY;
    const onMove = (ev) => { panX = ev.clientX - sx; panY = ev.clientY - sy; applyTransform(); };
    const onUp = () => {
      viewport.classList.remove("panning");
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
    };
    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
  });
  viewport.addEventListener("wheel", (e) => {
    e.preventDefault();
    if (locked) return;
    scale = Math.min(1.8, Math.max(0.45, scale * (e.deltaY < 0 ? 1.08 : 0.92)));
    applyTransform();
  }, { passive: false });

  btnCenter.onclick = () => fitAndCenter();
  btnLock.onclick = () => { locked = !locked; syncLockUI(); };
  document.getElementById("btn-zoom-in").onclick = () => { scale = Math.min(1.8, scale * 1.12); applyTransform(); };
  document.getElementById("btn-zoom-out").onclick = () => { scale = Math.max(0.45, scale / 1.12); applyTransform(); };
  window.addEventListener("resize", () => { if (currentView === "template") fitAndCenter(); });

  inspName.addEventListener("input", () => { const n = state.nodes.find(x => x.id === selectedNodeId); if (n) { n.title = inspName.value; renderNodes(); saveState(false); } });
  inspRunner.addEventListener("change", () => { const n = state.nodes.find(x => x.id === selectedNodeId); if (n) { n.runner = inspRunner.value; renderNodes(); saveState(false); } });
  inspOutputs.addEventListener("change", () => {
    const n = state.nodes.find(x => x.id === selectedNodeId);
    if (n) { n.outputs = inspOutputs.value.split(",").map(s => s.trim()).filter(Boolean); renderNodes(); saveState(false); }
  });
  inspSandbox.addEventListener("input", () => { const n = state.nodes.find(x => x.id === selectedNodeId); if (n) { n.sandbox = inspSandbox.value; renderNodes(); saveState(false); } });
  inspPrompt.addEventListener("input", () => { const n = state.nodes.find(x => x.id === selectedNodeId); if (n) { n.prompt = inspPrompt.value; saveState(false); } });

  document.getElementById("insp-dup").onclick = () => {
    const n = state.nodes.find(x => x.id === selectedNodeId);
    if (!n) return;
    const copy = JSON.parse(JSON.stringify(n));
    copy.id = "n" + Date.now().toString(36);
    copy.x += 36; copy.y += 36; copy.title += " (副本)";
    state.nodes.push(copy);
    renderNodes(); selectNode(copy.id); saveState(false);
  };

  function deleteSelected() {
    if (selectedNodeId) {
      state.nodes = state.nodes.filter(x => x.id !== selectedNodeId);
      state.edges = state.edges.filter(e => e.from !== selectedNodeId && e.to !== selectedNodeId);
      selectedNodeId = null; insp.classList.remove("open"); renderNodes(); saveState(false);
    } else if (selectedEdgeIdx >= 0) {
      state.edges.splice(selectedEdgeIdx, 1);
      selectedEdgeIdx = -1; insp.classList.remove("open"); renderEdges(); saveState(false);
    }
  }
  document.getElementById("insp-del-node").onclick = deleteSelected;
  document.getElementById("edge-delete").onclick = deleteSelected;
  edgeLabelInput.addEventListener("input", () => {
    if (selectedEdgeIdx >= 0 && state.edges[selectedEdgeIdx]) {
      state.edges[selectedEdgeIdx].label = edgeLabelInput.value;
      renderEdges(); saveState(false);
    }
  });

  document.getElementById("btn-add-node").onclick = (e) => { e.stopPropagation(); addMenu.classList.toggle("open"); };
  document.getElementById("btn-new-blank").onclick = () => {
    state = {
      id: "tpl_" + Date.now().toString(36),
      name: "新建编排模板 " + new Date().toLocaleTimeString("zh-CN", { hour: "2-digit", minute: "2-digit" }),
      nodes: [{ id: "n1", plugin_id: "supervisor-trigger", x: 140, y: 200, title: "开始触发", kind: "trigger", runner: "claude", sandbox: "worktree: rw", outputs: ["next"], desc: "模板起点", prompt: "" }],
      edges: []
    };
    wfNameInput.value = state.name;
    renderNodes(); selectNode("n1"); fitAndCenter(); saveState(true);
  };
  document.getElementById("btn-dup-tpl").onclick = () => {
    state = JSON.parse(JSON.stringify(state));
    state.id = "tpl_" + Date.now().toString(36);
    state.name = (state.name || "模板") + " (副本)";
    wfNameInput.value = state.name;
    saveState(true);
  };
  document.getElementById("btn-del-tpl").onclick = async () => {
    await fetch("/api/dag?token=" + encodeURIComponent(token) + "&id=" + encodeURIComponent(state.id), { method: "DELETE" });
    state = JSON.parse(JSON.stringify(templates[state.id] || templates.pr_merge));
    wfNameInput.value = state.name;
    renderNodes(); fitAndCenter(); flashSaved();
  };
  wfNameInput.addEventListener("change", () => saveState(true));
  document.getElementById("btn-save").onclick = () => saveState(true);

  const tabVisual = document.getElementById("tab-visual");
  const tabDSL = document.getElementById("tab-dsl");
  function closeDSLPaneWithoutSave() {
    dslMode = false;
    dslErr.textContent = "";
    dslPane.classList.remove("open");
    tabVisual.classList.add("active");
    tabDSL.classList.remove("active");
    renderNodes();
    fitAndCenter();
  }
  document.getElementById("dsl-cancel").onclick = closeDSLPaneWithoutSave;
  document.getElementById("dsl-close-x").onclick = closeDSLPaneWithoutSave;
  tabVisual.onclick = () => {
    if (!dslMode) return;
    try {
      const parsed = JSON.parse(dslTextarea.value);
      if (Array.isArray(parsed.nodes)) { state = parsed; wfNameInput.value = state.name || ""; }
    } catch (_) {
      // Never trap the user inside DSL view even if draft JSON has a typo; revert cleanly to last valid state
    }
    closeDSLPaneWithoutSave();
  };
  tabDSL.onclick = () => {
    dslMode = true; dslTextarea.value = JSON.stringify(state, null, 2); dslErr.textContent = "";
    dslPane.classList.add("open"); tabDSL.classList.add("active"); tabVisual.classList.remove("active");
  };
  document.getElementById("dsl-format").onclick = () => {
    try { dslTextarea.value = JSON.stringify(JSON.parse(dslTextarea.value), null, 2); dslErr.textContent = ""; }
    catch (e) { dslErr.textContent = "JSON 错误: " + e.message; }
  };
  document.getElementById("dsl-apply").onclick = () => {
    try {
      const parsed = JSON.parse(dslTextarea.value);
      if (!Array.isArray(parsed.nodes)) throw new Error("缺少 nodes 数组");
      state = parsed; wfNameInput.value = state.name || ""; dslMode = false; dslPane.classList.remove("open");
      tabVisual.classList.add("active"); tabDSL.classList.remove("active");
      renderNodes(); fitAndCenter(); saveState(true);
    } catch (e) { dslErr.textContent = "JSON 错误: " + e.message; }
  };

  inspLaunch.addEventListener("click", async () => {
    const n = state.nodes.find(x => x.id === selectedNodeId);
    if (!n) return;
    inspLaunch.disabled = true;
    try {
      const res = await fetch("/api/dag/launch-node?token=" + encodeURIComponent(token), {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ title: n.title, kind: n.kind, runner: n.runner, sandbox: n.sandbox, desc: n.desc, prompt: n.prompt, colors: terminalColors })
      });
      const data = await res.json();
      inspMsg.style.display = "block";
      inspMsg.style.color = data.ok ? "var(--green)" : "var(--amber)";
      inspMsg.textContent = data.message || "已启动";
    } catch (e) {
      inspMsg.style.display = "block"; inspMsg.style.color = "var(--rose)"; inspMsg.textContent = String(e);
    } finally { inspLaunch.disabled = false; }
  });

  // ══════════════════ NODE PLUGIN STUDIO LOGIC (节点编辑器) ══════════════════
  let curNode = null;
  let nsJsonMode = false;

  const nsList = document.getElementById("ns-list");
  const npId = document.getElementById("np-id");
  const npName = document.getElementById("np-name");
  const npCat = document.getElementById("np-cat");
  const npVer = document.getElementById("np-ver");
  const npDesc = document.getElementById("np-desc");
  const npInputs = document.getElementById("np-inputs");
  const npOutputs = document.getElementById("np-outputs");
  const npRKind = document.getElementById("np-rkind");
  const npRRuntime = document.getElementById("np-rruntime");
  const npSbMode = document.getElementById("np-sbmode");
  const npRCmd = document.getElementById("np-rcmd");
  const npGpu = document.getElementById("np-gpu");
  const npAudio = document.getElementById("np-audio");
  const npMountsList = document.getElementById("np-mounts-list");
  const npPropsList = document.getElementById("np-props-list");
  const npScriptName = document.getElementById("np-script-name");
  const nsCode = document.getElementById("ns-code");
  const nsMsg = document.getElementById("ns-msg");
  const nsTabScript = document.getElementById("ns-tab-script");
  const nsTabJson = document.getElementById("ns-tab-json");

  function collectFormIntoCurNode() {
    if (!curNode) return;
    if (nsJsonMode) {
      try { curNode = JSON.parse(nsCode.value); } catch (_) {}
      return;
    }
    curNode.id = npId.value.trim();
    curNode.name = npName.value.trim();
    curNode.category = npCat.value;
    curNode.version = npVer.value.trim() || "0.1.0";
    curNode.description = npDesc.value.trim();
    curNode.inputs = npInputs.value.split(",").map(s => s.trim()).filter(Boolean);
    curNode.outputs = npOutputs.value.split(",").map(s => s.trim()).filter(Boolean);
    curNode.runner = {
      kind: npRKind.value,
      runtime: npRRuntime.value,
      command: npRCmd.value.trim() ? npRCmd.value.trim().split(/\s+/) : []
    };
    curNode.sandbox = {
      mode: npSbMode.value,
      gpu: npGpu.checked,
      dummy_audio: npAudio.checked,
      mounts: curNode.sandbox?.mounts || []
    };
    curNode.script_name = npScriptName.value.trim() || "entrypoint.sh";
    curNode.script_body = nsCode.value;
  }

  function renderMountsEditor() {
    npMountsList.innerHTML = "";
    const mounts = curNode.sandbox?.mounts || [];
    mounts.forEach((m, idx) => {
      const row = document.createElement("div");
      row.className = "dyn-row";
      row.innerHTML = '<input type="text" placeholder="目录路径 (如 src 或 tests)"><select><option value="rw">rw (可读写)</option><option value="ro">ro (只读)</option><option value="deny">deny (完全屏蔽)</option></select><button class="btn danger" type="button" style="padding:4px 7px">✕</button>';
      const [inp, sel, del] = row.children;
      inp.value = m.path || "";
      sel.value = m.access || "rw";
      inp.oninput = () => { m.path = inp.value; };
      sel.onchange = () => { m.access = sel.value; };
      del.onclick = () => { mounts.splice(idx, 1); renderMountsEditor(); };
      npMountsList.appendChild(row);
    });
  }

  function renderPropsSchemaEditor() {
    npPropsList.innerHTML = "";
    const props = curNode.properties || [];
    props.forEach((p, idx) => {
      const row = document.createElement("div");
      row.className = "dyn-row";
      row.innerHTML = '<input type="text" placeholder="键名 name"><input type="text" placeholder="中文标签 label"><select style="max-width:94px"><option value="string">string</option><option value="number">number</option><option value="boolean">boolean</option><option value="file">file</option></select><input type="text" placeholder="默认值"><button class="btn danger" type="button" style="padding:4px 7px">✕</button>';
      const [kInp, lInp, tSel, dInp, del] = row.children;
      kInp.value = p.name || ""; lInp.value = p.label || ""; tSel.value = p.type || "string"; dInp.value = p.default || "";
      kInp.oninput = () => { p.name = kInp.value; };
      lInp.oninput = () => { p.label = lInp.value; };
      tSel.onchange = () => { p.type = tSel.value; };
      dInp.oninput = () => { p.default = dInp.value; };
      del.onclick = () => { props.splice(idx, 1); renderPropsSchemaEditor(); };
      npPropsList.appendChild(row);
    });
  }

  function loadNodeIntoEditor(np) {
    curNode = JSON.parse(JSON.stringify(np));
    if (!curNode.sandbox) curNode.sandbox = { mode: "worktree", mounts: [] };
    if (!curNode.sandbox.mounts) curNode.sandbox.mounts = [];
    if (!curNode.properties) curNode.properties = [];
    npId.value = curNode.id || "";
    npName.value = curNode.name || "";
    npCat.value = curNode.category || "agent";
    npVer.value = curNode.version || "0.1.0";
    npDesc.value = curNode.description || "";
    npInputs.value = (curNode.inputs || []).join(", ");
    npOutputs.value = (curNode.outputs || ["next"]).join(", ");
    npRKind.value = curNode.runner?.kind || "agent";
    npRRuntime.value = curNode.runner?.runtime || "claude";
    npSbMode.value = curNode.sandbox?.mode || "worktree";
    npRCmd.value = (curNode.runner?.command || []).join(" ");
    npGpu.checked = !!curNode.sandbox?.gpu;
    npAudio.checked = !!curNode.sandbox?.dummy_audio;
    npScriptName.value = curNode.script_name || "prompt.md";
    renderMountsEditor();
    renderPropsSchemaEditor();
    nsJsonMode = false;
    nsTabScript.classList.add("active");
    nsTabJson.classList.remove("active");
    nsCode.value = curNode.script_body || "";
    nsMsg.textContent = "";
  }

  function renderNodePluginList(selectId) {
    nsList.innerHTML = "";
    if (!nodePlugins.length) return;
    const targetId = selectId || (curNode && curNode.id) || nodePlugins[0].id;
    let chosen = nodePlugins.find(x => x.id === targetId) || nodePlugins[0];
    for (const np of nodePlugins) {
      const meta = kindMeta[np.category] || kindMeta.agent;
      const btn = document.createElement("button");
      btn.className = "node-list-item" + (np.id === chosen.id ? " active" : "");
      btn.style.width = "calc(100% - 16px)";
      btn.innerHTML =
        '<div style="display:flex;align-items:center;gap:6px;font-weight:620;font-size:12.5px">' +
          '<span style="width:8px;height:8px;border-radius:50%;background:' + meta.color + '"></span>' +
          '<span class="nl-name" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap"></span>' +
          '<span class="badge" style="background:' + meta.color + '22;color:' + meta.color + '">' + (np.runner?.kind || "node") + '</span>' +
        '</div>' +
        '<div class="nl-id" style="font-size:10.5px;color:var(--muted);font-family:ui-monospace,monospace;margin-top:3px"></div>';
      btn.querySelector(".nl-name").textContent = np.name;
      btn.querySelector(".nl-id").textContent = "nodes/" + np.id + "/node.json" + (np.builtin ? "" : " · 自定义");
      btn.onclick = () => renderNodePluginList(np.id);
      nsList.appendChild(btn);
    }
    loadNodeIntoEditor(chosen);
  }

  document.getElementById("np-add-mount").onclick = () => {
    if (!curNode) return;
    curNode.sandbox.mounts.push({ path: "src", access: "rw" });
    renderMountsEditor();
  };
  document.getElementById("np-add-prop").onclick = () => {
    if (!curNode) return;
    curNode.properties.push({ name: "param_" + (curNode.properties.length + 1), label: "参数标题", type: "string", default: "" });
    renderPropsSchemaEditor();
  };

  nsTabScript.onclick = () => {
    if (!nsJsonMode) return;
    try {
      const parsed = JSON.parse(nsCode.value);
      loadNodeIntoEditor(parsed);
    } catch (e) { nsMsg.style.color = "var(--rose)"; nsMsg.textContent = "JSON 错误: " + e.message; }
  };
  nsTabJson.onclick = () => {
    if (nsJsonMode) return;
    collectFormIntoCurNode();
    nsJsonMode = true;
    nsTabJson.classList.add("active");
    nsTabScript.classList.remove("active");
    nsCode.value = JSON.stringify(curNode, null, 2);
  };

  document.getElementById("ns-new-btn").onclick = () => {
    const id = "custom-node-" + Date.now().toString(36).slice(-4);
    const blank = {
      id,
      name: "新建自定义节点",
      version: "0.1.0",
      category: "exec",
      description: "人类自定义脚本或 Agent 节点插件",
      inputs: ["main"],
      outputs: ["passed", "failed"],
      properties: [{ name: "timeout_sec", type: "number", label: "超时秒数", default: "60" }],
      sandbox: { mode: "host", mounts: [{ path: ".", access: "rw" }] },
      runner: { kind: "exec", runtime: "shell", command: ["sh", "entrypoint.sh"] },
      script_name: "entrypoint.sh",
      script_body: "#!/usr/bin/env sh\nset -eu\necho \"Running custom node plugin...\"\n",
      builtin: false
    };
    nodePlugins.push(blank);
    renderNodePluginList(id);
  };

  async function saveCurrentNodePlugin() {
    collectFormIntoCurNode();
    try {
      const res = await fetch("/api/nodes?token=" + encodeURIComponent(token), {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(curNode)
      });
      const data = await res.json();
      if (!res.ok || !data.ok) throw new Error(data.message || "保存失败");
      nodePlugins = data.nodes || nodePlugins;
      rebuildPaletteMenu();
      renderNodePluginList(data.node.id);
      nsMsg.style.color = "var(--green)";
      nsMsg.textContent = "✓ 已写入 nodes/" + data.node.id + "/node.json";
    } catch (e) {
      nsMsg.style.color = "var(--rose)";
      nsMsg.textContent = String(e.message || e);
    }
  }
  document.getElementById("ns-save-btn").onclick = saveCurrentNodePlugin;

  document.getElementById("ns-del-btn").onclick = async () => {
    if (!curNode) return;
    const res = await fetch("/api/nodes?token=" + encodeURIComponent(token) + "&id=" + encodeURIComponent(curNode.id), { method: "DELETE" });
    const data = await res.json();
    nodePlugins = data.nodes || [];
    rebuildPaletteMenu();
    renderNodePluginList(nodePlugins[0]?.id);
    nsMsg.style.color = "var(--amber)";
    nsMsg.textContent = "已删除/重置";
  };

  document.getElementById("ns-test-btn").onclick = async () => {
    collectFormIntoCurNode();
    const res = await fetch("/api/dag/launch-node?token=" + encodeURIComponent(token), {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        title: curNode.name,
        colors: terminalColors,
        kind: curNode.runner.kind === "exec" ? "shell" : curNode.runner.kind,
        runner: curNode.runner.kind === "exec" ? "shell" : curNode.runner.runtime,
        sandbox: formatMounts(curNode.sandbox),
        desc: curNode.description,
        prompt: curNode.script_body
      })
    });
    const data = await res.json();
    nsMsg.style.color = data.ok ? "var(--green)" : "var(--amber)";
    nsMsg.textContent = data.message || "已启动终端试跑";
  };

  window.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      if (dslMode) { e.preventDefault(); closeDSLPaneWithoutSave(); return; }
      if (addMenu.classList.contains("open")) { addMenu.classList.remove("open"); return; }
      if (insp.classList.contains("open")) { selectNode(null); return; }
    }
    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "s") {
      e.preventDefault();
      if (currentView === "nodes") saveCurrentNodePlugin();
      else if (dslMode) document.getElementById("dsl-apply").click();
      else saveState(true);
      return;
    }
    const tag = (document.activeElement && document.activeElement.tagName || "").toLowerCase();
    if (tag === "input" || tag === "textarea" || tag === "select") return;
    if (currentView === "template" && !locked && !dslMode && (e.key === "Delete" || e.key === "Backspace")) {
      e.preventDefault();
      deleteSelected();
    }
  });

  // Bootstrap both Node Plugins & Active Workflow Template
  (async () => {
    try {
      const nRes = await fetch("/api/nodes?token=" + encodeURIComponent(token));
      if (nRes.ok) {
        const nData = await nRes.json();
        nodePlugins = nData.nodes || [];
      }
    } catch (_) {}
    try {
      const res = await fetch("/api/dag?token=" + encodeURIComponent(token) + "&id=" + encodeURIComponent(initTpl));
      if (res.ok) {
        const saved = await res.json();
        if (saved && Array.isArray(saved.nodes) && saved.nodes.length > 0) state = saved;
      }
    } catch (_) {}
    if (!state.id) state.id = initTpl;
    wfNameInput.value = state.name || initTpl;
    syncLockUI();
    rebuildPaletteMenu();
    switchStudio(currentView);
    saveState(false);
  })();
})();
</script>
</body>
</html>
`
