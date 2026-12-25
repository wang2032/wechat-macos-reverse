import { API_GROUPS, ALL_ENDPOINTS } from "./catalog.js";
import { buildPathWithQuery, escapeHtml, generateSnippet, highlightJson, renderJsonTree } from "./api.js";

function renderEpRow(e, selectedId) {
  return `
    <button class="ep-item ${e.id === selectedId ? "active" : ""}" data-select-ep="${e.id}" title="${escapeHtml(e.method + " " + e.path)}">
      <span class="method-badge method-${e.method}">${e.method}</span>
      <span class="ep-info">
        <span class="ep-name">${escapeHtml(e.title)}</span>
        <span class="ep-subpath">${escapeHtml(e.path)}</span>
      </span>
      <span class="ep-key-dot ${e.keyless ? "keyless" : "dbkey"}" title="${e.keyless ? "免密钥" : "需 wxr init"}"></span>
    </button>`;
}

export function renderExplorer(root, state, actions) {
  const ep = ALL_ENDPOINTS.find((x) => x.id === state.selectedId) || ALL_ENDPOINTS[0];
  const kw = state.search.trim().toLowerCase();
  const filterMode = state.catalogFilter;
  const isFav = state.favorites.includes(ep.id);

  const matchEp = (e) => {
    if (filterMode === "keyless" && !e.keyless) return false;
    if (filterMode === "GET" && e.method !== "GET") return false;
    if (filterMode === "POST" && e.method !== "POST") return false;
    if (filterMode === "SSE" && e.method !== "SSE") return false;
    if (!kw) return true;
    return `${e.title} ${e.path} ${e.proto} ${e.desc}`.toLowerCase().includes(kw);
  };

  const favEps = ALL_ENDPOINTS.filter((e) => state.favorites.includes(e.id) && matchEp(e));
  const favBlock = favEps.length
    ? `
      <div class="group-block">
        <button class="group-title" data-toggle-group="__fav">
          <span>★ 常用收藏</span>
          <span>${favEps.length}</span>
        </button>
        ${state.collapsedGroups["__fav"] ? "" : favEps.map((e) => renderEpRow(e, ep.id)).join("")}
      </div>`
    : "";

  let matchedCount = 0;
  const sidebarHtml = API_GROUPS.map((g) => {
    const eps = g.endpoints.filter(matchEp);
    matchedCount += eps.length;
    if (!eps.length) return "";
    const collapsed = Boolean(state.collapsedGroups[g.id]) && !kw;
    return `
      <div class="group-block">
        <button class="group-title" data-toggle-group="${g.id}">
          <span>${collapsed ? "▸" : "▾"} ${escapeHtml(g.title)}</span>
          <span>${eps.length}</span>
        </button>
        ${collapsed ? "" : eps.map((e) => renderEpRow(e, ep.id)).join("")}
      </div>`;
  }).join("");

  const queryValues = state.queryMap[ep.id] || {};
  const queryFields = (ep.query || []).map((q) => {
    const val = queryValues[q.name] ?? q.default ?? "";
    return `
      <div class="param-row">
        <div>
          <div class="param-name">${escapeHtml(q.name)}${q.required ? '<span class="param-req">*</span>' : ""}</div>
          <div class="param-hint">${escapeHtml(q.hint || "")}</div>
        </div>
        <input class="input mono" data-q-name="${escapeHtml(q.name)}" value="${escapeHtml(val)}" placeholder="${escapeHtml(q.default || "")}">
      </div>`;
  });

  const fullPath = buildPathWithQuery(ep.path, getEffectiveQuery(ep, state));
  const hasBody = ep.method === "POST";
  const bodyText =
    state.bodyMap[ep.id] !== undefined
      ? state.bodyMap[ep.id]
      : hasBody
      ? JSON.stringify(ep.defaultBody ?? {}, null, 2)
      : "";

  const snippet = generateSnippet(state.snippetLang, ep.method, fullPath, bodyText);
  const resp = state.respMap[ep.id];

  root.innerHTML = `
    <div class="explorer-layout">
      <aside class="pane pane-sidebar">
        <div class="sidebar-search">
          <input id="ep-search" class="input" type="search" placeholder="搜索路径 / 名称 / cmdid… (⌘K)" value="${escapeHtml(state.search)}">
          <div class="filter-chips">
            ${[
              ["all", "全部"],
              ["keyless", "免密钥"],
              ["GET", "GET"],
              ["POST", "POST"],
              ["SSE", "SSE"],
            ]
              .map(
                ([k, label]) =>
                  `<button class="chip ${filterMode === k ? "active" : ""}" data-filter-chip="${k}">${label}</button>`
              )
              .join("")}
          </div>
          <div class="search-meta">
            <span>共 ${matchedCount} / ${ALL_ENDPOINTS.length} 个接口</span>
            <span>● 绿=免密钥 ● 黄=需库密钥</span>
          </div>
        </div>
        <div class="catalog-list">${favBlock}${sidebarHtml || '<div class="empty-hint">无匹配接口</div>'}</div>
      </aside>

      <section class="pane">
        <div class="pane-scroll">
          <div class="ep-header">
            <div class="ep-title-row">
              <span class="method-badge method-${ep.method}">${ep.method}</span>
              <h2 class="ep-title">${escapeHtml(ep.title)}</h2>
              <button class="star-btn ${isFav ? "on" : ""}" id="btn-star-ep" title="${isFav ? "取消收藏" : "收藏此接口"}">
                ${isFav ? "★" : "☆"}
              </button>
            </div>
            <p class="ep-desc">${escapeHtml(ep.desc)}</p>
            <div class="ep-meta-row">
              <span class="tag-pill">${escapeHtml(ep.groupTitle)}</span>
              <span class="tag-pill">协议：<code>${escapeHtml(ep.proto)}</code></span>
              <span class="tag-pill ${ep.keyless ? "keyless" : "dbkey"}">
                ${ep.keyless ? "免 SQLite 密钥" : "需 wxr init 密钥"}
              </span>
            </div>

            ${
              ep.presets && ep.presets.length
                ? `<div class="preset-row">
                    <span style="font-size:11px;color:var(--fg-3)">快捷预设：</span>
                    ${ep.presets
                      .map((p, idx) => `<button class="chip" data-ep-preset="${idx}">${escapeHtml(p.label)}</button>`)
                      .join("")}
                  </div>`
                : ""
            }

            <div class="url-bar">
              <span class="method-badge method-${ep.method}">${ep.method}</span>
              <div class="url-path" id="full-url-preview"><span class="url-origin">${escapeHtml(location.origin)}</span>${escapeHtml(fullPath)}</div>
              <button class="btn sm ghost" id="btn-copy-url" title="复制完整请求 URL">复制 URL</button>
              ${
                ep.method === "SSE"
                  ? `<button class="btn primary" id="btn-run-sse">${
                      state.sseActive ? "断开 SSE" : "连接实时流"
                    }</button>`
                  : `<button class="btn primary" id="btn-run-ep" ${state.loading ? "disabled" : ""}>
                      ${state.loading ? "请求中…" : "发送请求 ⌘↵"}
                    </button>`
              }
            </div>
          </div>

          ${
            queryFields.length
              ? `<div class="section-card">
                  <div class="section-head"><span>Query 参数</span><span>URL SearchParams</span></div>
                  <div class="section-body">${queryFields.join("")}</div>
                </div>`
              : ""
          }

          ${hasBody ? renderPostBodySection(ep, bodyText, state.bodyView) : ""}

          ${
            state.history.length
              ? `<div class="section-card">
                  <div class="section-head">
                    <span>最近请求历史（点击回溯参数与响应）</span>
                    <button class="btn sm ghost" id="btn-clear-hist">清空</button>
                  </div>
                  <div class="section-body" style="padding:0">
                    <ul class="list-ul" style="max-height:190px">
                      ${state.history
                        .slice(0, 15)
                        .map(
                          (h, idx) => `
                        <li class="list-li" data-hist-idx="${idx}">
                          <span class="method-badge method-${h.method}">${h.method}</span>
                          <span class="name mono">${escapeHtml(h.path)}</span>
                          <span class="sub">${h.status} · ${h.elapsedMs}ms</span>
                        </li>`
                        )
                        .join("")}
                    </ul>
                  </div>
                </div>`
              : ""
          }
        </div>
      </section>

      <aside class="pane pane-right explorer-right">
        <div class="code-card">
          <div class="code-head">
            <div class="subtabs">
              ${[
                ["curl", "cURL"],
                ["js", "JavaScript"],
                ["py", "Python"],
              ]
                .map(
                  ([k, label]) =>
                    `<button class="subtab ${state.snippetLang === k ? "active" : ""}" data-snippet-lang="${k}">${label}</button>`
                )
                .join("")}
            </div>
            <button class="btn sm" id="btn-copy-snippet">复制代码</button>
          </div>
          <pre class="code-pre" id="snippet-preview">${escapeHtml(snippet)}</pre>
        </div>

        <div class="resp-card">
          <div class="code-head">
            <div class="resp-status">
              <span>${ep.method === "SSE" ? "实时事件流" : "响应"}</span>
              ${renderStatusBadge(resp)}
              ${resp && resp.elapsedMs !== undefined ? `<span>${resp.elapsedMs} ms</span>` : ""}
              ${resp && resp.bytes !== undefined ? `<span>${resp.bytes} B</span>` : ""}
            </div>
            <div class="row">
              ${
                ep.method === "SSE"
                  ? `<button class="btn sm" id="btn-clear-ep-sse">清屏</button>`
                  : `<div class="subtabs">
                       ${[
                         ["tree", "Tree"],
                         ["pretty", "Pretty"],
                         ["headers", "Headers"],
                         ["raw", "Raw"],
                       ]
                         .map(
                           ([m, label]) =>
                             `<button class="subtab ${state.respTab === m ? "active" : ""}" data-resp-tab="${m}">${label}</button>`
                         )
                         .join("")}
                     </div>
                     <button class="btn sm" id="btn-dl-resp" title="下载 JSON 响应">导出</button>
                     <button class="btn sm" id="btn-copy-resp">复制</button>`
              }
            </div>
          </div>
          ${
            ep.method === "SSE"
              ? `<div class="resp-body" id="ep-sse-box">${
                  state.epSseLogs.length
                    ? state.epSseLogs.map((l) => `<div style="margin-bottom:6px">${l}</div>`).join("")
                    : `<div class="resp-empty"><div>点击「连接实时流」接收 newsync 实时推送帧</div><div style="font-size:11px">免 SQLite 密钥 · 支持按 chat 过滤</div></div>`
                }</div>`
              : `<div class="resp-body" id="resp-viewer">${renderResponseBody(resp, state.respTab)}</div>`
          }
        </div>
      </aside>
    </div>
  `;

  actions.bindExplorer(ep);
}

function renderPostBodySection(ep, bodyText, bodyView) {
  let parsed = null;
  try {
    parsed = bodyText.trim() ? JSON.parse(bodyText) : {};
  } catch {
    parsed = null;
  }

  const canForm = parsed && typeof parsed === "object" && !Array.isArray(parsed);
  const effectiveView = bodyView === "form" && canForm ? "form" : "json";

  let formHtml = "";
  if (effectiveView === "form" && canForm) {
    const keys = Object.keys(parsed);
    formHtml = keys.length
      ? keys
          .map((k) => {
            const v = parsed[k];
            const t = Array.isArray(v) ? "array" : typeof v;
            let control = "";
            if (t === "boolean") {
              control = `
                <label class="switch-label">
                  <input class="switch-input" type="checkbox" data-bf-key="${escapeHtml(k)}" data-bf-type="boolean" ${v ? "checked" : ""}>
                  <span>${v ? "true" : "false"}</span>
                </label>`;
            } else if (t === "number") {
              control = `<input class="input mono" type="number" data-bf-key="${escapeHtml(k)}" data-bf-type="number" value="${escapeHtml(v)}">`;
            } else if (t === "array" || t === "object") {
              control = `<input class="input mono" data-bf-key="${escapeHtml(k)}" data-bf-type="json" value="${escapeHtml(JSON.stringify(v))}">`;
            } else {
              control = `<input class="input mono" data-bf-key="${escapeHtml(k)}" data-bf-type="string" value="${escapeHtml(v)}">`;
            }
            return `
              <div class="param-row">
                <div>
                  <div class="param-name">${escapeHtml(k)}</div>
                  <div class="param-hint">${t}</div>
                </div>
                ${control}
              </div>`;
          })
          .join("")
      : '<div class="empty-hint">空 JSON 对象 {}，可切回 JSON 视图编辑</div>';
  }

  return `
    <div class="section-card">
      <div class="section-head">
        <div class="row">
          <span>Request Body</span>
          <div class="subtabs light-subtabs">
            <button class="subtab ${effectiveView === "form" ? "active" : ""}" data-body-view="form" ${canForm ? "" : "disabled"}>Form</button>
            <button class="subtab ${effectiveView === "json" ? "active" : ""}" data-body-view="json">JSON</button>
          </div>
        </div>
        <div class="row">
          <button class="btn sm ghost" id="btn-fmt-body">格式化</button>
          <button class="btn sm ghost" id="btn-reset-body">恢复示例</button>
        </div>
      </div>
      <div class="section-body">
        ${
          effectiveView === "form"
            ? formHtml
            : `<textarea id="ep-body-editor" class="textarea mono" spellcheck="false">${escapeHtml(bodyText)}</textarea>`
        }
      </div>
    </div>`;
}

export function getEffectiveQuery(ep, state) {
  const cur = state.queryMap[ep.id] || {};
  const out = {};
  (ep.query || []).forEach((q) => {
    const v = cur[q.name] !== undefined ? cur[q.name] : q.default;
    if (v !== undefined && String(v).trim() !== "") out[q.name] = v;
  });
  return out;
}

function renderStatusBadge(resp) {
  if (!resp || !resp.status) return "";
  const cls = resp.status < 300 ? "http-2xx" : resp.status < 500 ? "http-4xx" : "http-5xx";
  return `<span class="http-badge ${cls}">HTTP ${resp.status}</span>`;
}

function renderResponseBody(resp, respTab) {
  if (!resp) {
    return `<div class="resp-empty"><div>点击「发送请求」或按 ⌘↵ 查看响应</div><div style="font-size:11px">支持 Tree 折叠浏览 · Headers 查看 · 导出 JSON</div></div>`;
  }
  if (resp.error) return `<span style="color:#f87171">${escapeHtml(resp.error)}</span>`;
  if (respTab === "headers") {
    return `<pre style="margin:0;white-space:pre-wrap">${highlightJson(resp.headers || {})}</pre>`;
  }
  if (respTab === "raw" || !resp.json) {
    return `<pre style="margin:0;white-space:pre-wrap">${escapeHtml(resp.rawText || "")}</pre>`;
  }
  if (respTab === "tree") {
    return `<div class="jtree">${renderJsonTree(resp.json)}</div>`;
  }
  return `<pre style="margin:0;white-space:pre-wrap">${highlightJson(resp.json)}</pre>`;
}

export function renderConsole(root, state, actions) {
  const wh = state.webhook || {};
  const whStats = wh.stats || {};
  const whSync = wh.sync || {};
  const listSource = state.consoleListSource;
  const rows = listSource === "chats" ? state.chats || [] : state.friends || [];

  const filteredEvents = state.consoleEvents.filter((ev) => matchesStreamFilter(ev, state.streamFilter));

  root.innerHTML = `
    <div class="console-layout">
      <section class="pane">
        <div class="pane-scroll">
          <div class="panel-block">
            <div class="section-head">
              <span>发送消息 &amp; 互动</span>
              <span class="tag-pill keyless">免密钥</span>
            </div>
            <div class="section-body" style="display:flex;flex-direction:column;gap:9px">
              <input id="c-chat" class="input" placeholder="目标 wxid / 群@chatroom / filehelper / 备注" value="${escapeHtml(state.consoleChat)}">
              <textarea id="c-text" class="textarea" style="min-height:92px" placeholder="消息正文（⌘↵ 发送）">${escapeHtml(state.consoleText)}</textarea>
              <div class="row" style="flex-wrap:wrap">
                <select id="c-via" class="select" style="width:auto">
                  ${["core", "cgi", "auto", "slot", "key"]
                    .map((v) => `<option value="${v}" ${state.consoleVia === v ? "selected" : ""}>via=${v}</option>`)
                    .join("")}
                </select>
                <label class="switch-label">
                  <input id="c-dry" class="switch-input" type="checkbox" ${state.consoleDry ? "checked" : ""}>
                  <span>dry</span>
                </label>
                <span class="grow"></span>
                <button class="btn sm" id="c-pat-btn" title="向当前目标发拍一拍">拍一拍</button>
                <button class="btn primary" id="c-send-btn">发送</button>
              </div>
              <pre class="code-pre" id="c-send-out" style="border-radius:6px;max-height:135px">${
                state.consoleSendOut ? highlightJson(state.consoleSendOut) : "—"
              }</pre>
            </div>
          </div>

          <div class="panel-block" style="margin-top:14px">
            <div class="section-head">
              <div class="subtabs light-subtabs">
                <button class="subtab ${listSource === "friends" ? "active" : ""}" data-list-src="friends">在线通讯录</button>
                <button class="subtab ${listSource === "chats" ? "active" : ""}" data-list-src="chats">最近会话 (DB)</button>
              </div>
              <button class="btn sm ghost" id="c-load-list">刷新</button>
            </div>
            <div class="section-body" style="padding:8px">
              ${
                listSource === "friends"
                  ? `<div class="row" style="margin-bottom:8px">
                      <input id="c-fq" class="input" placeholder="过滤昵称 / 备注 / wxid" value="${escapeHtml(state.friendQ)}">
                      <select id="c-fkind" class="select" style="width:94px">
                        ${[
                          ["all", "全部"],
                          ["friend", "好友"],
                          ["chatroom", "群聊"],
                          ["official", "公众号"],
                        ]
                          .map(([k, l]) => `<option value="${k}" ${state.friendKind === k ? "selected" : ""}>${l}</option>`)
                          .join("")}
                      </select>
                    </div>`
                  : `<div style="font-size:11px;color:var(--fg-3);margin-bottom:6px">来自本地 session.db（需 wxr init）；点右侧「历史」可预览聊天记录</div>`
              }
              <ul class="list-ul" id="c-friends-list">
                ${
                  rows.length
                    ? rows
                        .map((item) => {
                          const id = item.wxid || item.username;
                          const label = item.remark || item.nickname || item.name || id;
                          return `
                            <li class="list-li" data-pick-wxid="${escapeHtml(id)}">
                              <span class="name">${escapeHtml(label)}</span>
                              <span class="sub">${escapeHtml(item.kind || "")}</span>
                              <button class="btn sm ghost" data-view-hist="${escapeHtml(id)}" data-view-name="${escapeHtml(label)}">历史</button>
                            </li>`;
                        })
                        .join("")
                    : `<li class="empty-hint">${escapeHtml(state.listHint || "点击「刷新」加载列表")}</li>`
                }
              </ul>
            </div>
          </div>
        </div>
      </section>

      <section class="pane">
        <div class="section-head" style="padding:10px 14px">
          <div class="row">
            <span>newsync 实时消息流</span>
            <span class="tag-pill ${state.consoleEs ? "keyless" : ""}">${escapeHtml(state.consoleSseStatus)}</span>
            <span class="tag-pill">${filteredEvents.length} / ${state.consoleEvents.length} 条</span>
          </div>
          <div class="row">
            <input id="c-filter" class="input" style="width:150px;padding:4px 8px" placeholder="按会话 wxid 重连过滤" value="${escapeHtml(state.consoleFilter)}">
            <button class="btn sm" id="c-sse-toggle">${state.consoleEs ? "断开" : "连接"}</button>
            <button class="btn sm ghost" id="c-sse-clear">清屏</button>
          </div>
        </div>
        <div class="stream-toolbar">
          ${[
            ["all", "全部"],
            ["chatroom", "仅群聊"],
            ["dm", "仅私聊"],
            ["text", "仅文本"],
            ["nogh", "隐藏公众号/系统"],
          ]
            .map(
              ([k, lbl]) =>
                `<button class="chip ${state.streamFilter === k ? "active" : ""}" data-stream-filter="${k}">${lbl}</button>`
            )
            .join("")}
          <span class="grow"></span>
          <label class="switch-label">
            <input id="c-autoscroll" class="switch-input" type="checkbox" ${state.autoScroll ? "checked" : ""}>
            <span>自动滚动</span>
          </label>
        </div>
        <div class="stream-box" id="c-stream-box">
          ${
            filteredEvents.length
              ? filteredEvents.map(renderStreamItem).join("")
              : '<div class="resp-empty"><div>等待微信新消息到达…</div><div style="font-size:11px">免 SQLite 密钥 · 直接拦截内存 NewSyncResponse</div></div>'
          }
        </div>
      </section>

      <aside class="pane">
        <div class="pane-scroll">
          <div class="panel-block">
            <div class="section-head">
              <span>Webhook 实时推送配置</span>
              <div class="row">
                <span class="tag-pill ${wh.enabled ? "keyless" : ""}">${wh.enabled ? "已启用" : "未启用"}</span>
                <button class="btn sm ghost" id="wh-copy-9000" title="复制本地 9000 测试接收脚本">9000脚本</button>
              </div>
            </div>
            <div class="section-body" style="display:flex;flex-direction:column;gap:8px">
              <label class="field-label" style="margin:0">接收 URL（逗号分隔可多个）</label>
              <input id="wh-urls" class="input mono" placeholder="http://127.0.0.1:9000/wechat-hook" value="${escapeHtml((wh.urls || []).join(", "))}">
              <label class="field-label" style="margin:0">HMAC Secret（可选）</label>
              <input id="wh-secret" class="input mono" placeholder="留空表示保持原值或无签名" value="">
              <label class="switch-label">
                <input id="wh-self" class="switch-input" type="checkbox" ${wh.self_echo ? "checked" : ""}>
                <span>推送自己发出的消息 (self_echo)</span>
              </label>
              <div class="row">
                <button class="btn primary grow" id="wh-save">保存配置</button>
                <button class="btn" id="wh-test" title="立即发一条测试事件验证 9000 连通性">测试投递</button>
                <button class="btn danger" id="wh-clear">清空</button>
              </div>
              <div style="font-size:11.5px;color:var(--fg-2);border-top:1px solid var(--border-1);padding-top:8px">
                <div>投递统计：成功 <code>${whStats.sent ?? 0}</code> / 失败 <code>${whStats.failed ?? 0}</code> / 队列 seq <code>${whSync.seq ?? 0}</code></div>
                ${whStats.last_error ? `<div style="color:var(--err);margin-top:4px;word-break:break-all">最近错误：${escapeHtml(whStats.last_error)}</div>` : ""}
              </div>
            </div>
          </div>

          <div class="panel-block" style="margin-top:14px">
            <div class="section-head">
              <span>Agent 调用日志环 (/api/log)</span>
              <button class="btn sm ghost" id="c-reload-log">刷新</button>
            </div>
            <div class="section-body" style="padding:8px">
              <pre class="code-pre" style="max-height:260px;border-radius:6px">${escapeHtml(state.agentLogText || "—")}</pre>
            </div>
          </div>
        </div>
      </aside>
    </div>
  `;

  actions.bindConsole();
}

export function matchesStreamFilter(ev, mode) {
  if (mode === "all") return true;
  if (ev.type !== "message") return false;
  const chat = ev.chat || "";
  if (mode === "chatroom") return chat.endsWith("@chatroom");
  if (mode === "dm") return !chat.endsWith("@chatroom") && !chat.startsWith("gh_");
  if (mode === "text") return Number(ev.msg_type) === 1;
  if (mode === "nogh") return !chat.startsWith("gh_") && chat !== "newsapp" && Number(ev.msg_type) !== 10002;
  return true;
}

export function renderStreamItem(ev) {
  if (ev.type !== "message") {
    return `<div class="ev-row"><div class="ev-meta"><span>${escapeHtml(ev.type || "event")}</span></div><div class="ev-text">${escapeHtml(JSON.stringify(ev))}</div></div>`;
  }
  const t = ev.ts ? new Date(ev.ts * 1000).toLocaleTimeString() : "";
  const chat = ev.chat || "";
  const chatTitle = ev.chat_name ? `${ev.chat_name} (${chat})` : chat;
  const senderTitle = ev.sender_name ? `${ev.sender_name} · ${ev.sender || ""}` : (ev.sender || "");
  return `
    <div class="ev-row ${ev.mine ? "mine" : ""}">
      <div class="ev-meta">
        <span>${escapeHtml(t)} · <strong>${escapeHtml(chatTitle)}</strong> · ${escapeHtml(senderTitle)}</span>
        <span class="row" style="gap:6px">
          <span class="ev-kind">${escapeHtml(ev.kind || "")}</span>
          <span>seq=${ev.seq ?? "?"} · new_msg_id=${ev.new_msg_id ?? "?"}</span>
        </span>
      </div>
      <div class="ev-text">${escapeHtml(ev.text || ev.push_content || "[非文本消息]")}</div>
      <div class="ev-actions">
        <button class="ev-chip-btn" data-reply-chat="${escapeHtml(chat)}">回复此会话</button>
        ${
          ev.new_msg_id
            ? `<button class="ev-chip-btn" data-fill-revoke='${escapeHtml(
                JSON.stringify({ chat, svr_msg_id: ev.new_msg_id, create_time: ev.ts || 0 })
              )}'>填入撤回</button>`
            : ""
        }
      </div>
    </div>`;
}

export function renderGuide(root) {
  root.innerHTML = `
    <div class="guide-grid">
      <div class="section-card" style="margin:0">
        <div class="section-head"><span>HTTP / Agent 状态码规范</span><span>Code 0 ~ 7</span></div>
        <div class="section-body">
          <table class="guide-table">
            <thead><tr><th>code</th><th>HTTP</th><th>含义与排查</th></tr></thead>
            <tbody>
              <tr><td><code>0</code></td><td>200</td><td>成功</td></tr>
              <tr><td><code>1</code></td><td>400</td><td>参数错误（缺必填项、非法 URL/mode）</td></tr>
              <tr><td><code>2</code></td><td>404</td><td>接口不存在或未定位到目标视图</td></tr>
              <tr><td><code>3</code></td><td>409</td><td>微信未登录，或调用 DB 接口前未跑 <code>wxr init</code></td></tr>
              <tr><td><code>4</code></td><td>500</td><td>微信 CGI 返回非零 err_code/ret</td></tr>
              <tr><td><code>6</code></td><td>409</td><td>二进制特征未解析，运行 <code>./build/wxprobe</code></td></tr>
              <tr><td><code>7</code></td><td>503</td><td>Agent 未连接（需先 <code>make agent-run</code>）</td></tr>
            </tbody>
          </table>
        </div>
      </div>

      <div class="section-card" style="margin:0">
        <div class="section-head"><span>Webhook HMAC-SHA256 验签示例</span><span>X-WXR-Signature</span></div>
        <div class="section-body">
          <p style="margin:0 0 8px;color:var(--fg-2)">配置 <code>--webhook-secret</code> 后，POST 请求头会附带 <code>X-WXR-Signature: sha256=&lt;hex&gt;</code>：</p>
          <pre class="code-pre" style="border-radius:6px;max-height:none">import hmac, hashlib

def verify_signature(body_bytes: bytes, sig_header: str, secret: str) -> bool:
    expected = "sha256=" + hmac.new(
        secret.encode("utf-8"), body_bytes, hashlib.sha256
    ).hexdigest()
    return hmac.compare_digest(expected, sig_header or "")</pre>
        </div>
      </div>

      <div class="section-card" style="margin:0">
        <div class="section-head"><span>独立前端联调提示</span><span>:8779 vs :8777</span></div>
        <div class="section-body" style="color:var(--fg-2)">
          <p style="margin:0 0 8px">1. <code>8779</code>（<code>wxr sendapi</code>）与 <code>8777</code>（<code>wxr web</code>）完全解耦，可分别独立开发前端与客户端。</p>
          <p style="margin:0 0 8px">2. 需要自建 React/Vue/Electron 前端从其它端口跨域直调 <code>8779</code> 时，加上 <code>--cors</code>：</p>
          <pre class="code-pre" style="border-radius:6px">./wxr sendapi --port 8779 --cors</pre>
          <p style="margin:8px 0 0">3. 也可通过 <code>--ui /path/to/dist</code> 覆盖此内置控制台。</p>
        </div>
      </div>
    </div>
  `;
}
