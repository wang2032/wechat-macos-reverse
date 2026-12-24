import { ALL_ENDPOINTS } from "./catalog.js";
import { apiRequest, buildPathWithQuery, generateSnippet, getToken, setToken, withTokenQuery } from "./api.js";
import { getEffectiveQuery, renderConsole, renderExplorer, renderGuide, renderStreamItem } from "./components.js";

const THEME_KEY = "wxr_sendapi_theme";

const state = {
  tab: "explorer", // explorer | console | guide
  selectedId: "resolve",
  search: "",
  catalogFilter: "all",
  queryMap: {},
  bodyMap: {},
  respMap: {},
  snippetLang: "curl",
  respTab: "pretty", // pretty | headers | raw
  loading: false,
  history: [],
  sseActive: null,
  epSseLogs: [],

  // Console state
  consoleChat: "filehelper",
  consoleText: "",
  consoleVia: "cgi",
  consoleDry: false,
  consoleSendOut: null,
  friends: [],
  friendQ: "",
  friendKind: "all",
  friendsHint: "",
  consoleEs: null,
  consoleSseStatus: "未连接",
  consoleFilter: "",
  consoleEvents: [],
  webhook: null,
  agentLogText: "",
};

const workspace = document.getElementById("workspace");
let toastTimer = null;

function showToast(msg, isErr = false) {
  const el = document.getElementById("toast");
  if (!el) return;
  el.textContent = msg;
  el.className = "toast show" + (isErr ? " err" : "");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => {
    el.className = "toast";
  }, 2200);
}

function initTheme() {
  const saved = localStorage.getItem(THEME_KEY) || "dark";
  document.documentElement.setAttribute("data-theme", saved);
}

function toggleTheme() {
  const cur = document.documentElement.getAttribute("data-theme") || "dark";
  const next = cur === "dark" ? "light" : "dark";
  document.documentElement.setAttribute("data-theme", next);
  localStorage.setItem(THEME_KEY, next);
  showToast(next === "dark" ? "已切换深色主题" : "已切换浅色主题");
}

function updateTokenBadge() {
  const tk = getToken();
  const el = document.getElementById("txt-token-badge");
  el.textContent = tk ? "Token ✓" : "Token";
  el.style.color = tk ? "var(--ok)" : "";
}

async function refreshGlobalStatus() {
  try {
    const [h, r, wh] = await Promise.all([
      apiRequest("GET", "/health"),
      apiRequest("GET", "/api/resolve"),
      apiRequest("GET", "/api/webhook"),
    ]);
    const dotA = document.getElementById("dot-agent");
    const txtA = document.getElementById("txt-agent");
    if (h.json && h.json.ok) {
      const a = h.json.agent || {};
      const res = r.json || {};
      const ready = res.core_live || res.cgi_ok;
      dotA.className = "dot " + (ready ? "ok" : "warn");
      txtA.textContent = `pid ${a.pid ?? "?"} · 微信 ${a.version ?? "?"}${res.self_wxid ? " · " + res.self_wxid : ""}`;
    } else {
      dotA.className = "dot err";
      txtA.textContent = h.status === 401 ? "Token 鉴权失败" : "wxagent 离线";
    }

    const dotS = document.getElementById("dot-sync");
    const txtS = document.getElementById("txt-sync");
    if (wh.json && wh.json.ok) {
      state.webhook = wh.json;
      const sync = wh.json.sync || {};
      dotS.className = "dot " + (sync.hooked ? "ok" : "warn");
      txtS.textContent = `sync seq=${sync.seq ?? 0}${wh.json.enabled ? " · WH" : ""}`;
    } else {
      dotS.className = "dot";
      txtS.textContent = "sync —";
    }
  } catch {
    document.getElementById("dot-agent").className = "dot err";
    document.getElementById("txt-agent").textContent = "服务不可达";
  }
}

function switchTab(tab) {
  state.tab = tab;
  document.querySelectorAll(".tab-btn").forEach((b) => {
    const active = b.dataset.tab === tab;
    b.classList.toggle("active", active);
    b.setAttribute("aria-selected", active ? "true" : "false");
  });
  render();
  if (tab === "console") {
    loadAgentLog();
    if (!state.consoleEs) startConsoleSse();
  }
}

function render() {
  if (state.tab === "explorer") renderExplorer(workspace, state, { bindExplorer });
  else if (state.tab === "console") renderConsole(workspace, state, { bindConsole });
  else renderGuide(workspace);
}

function currentEndpoint() {
  return ALL_ENDPOINTS.find((x) => x.id === state.selectedId) || ALL_ENDPOINTS[0];
}

async function runCurrentEndpoint() {
  const ep = currentEndpoint();
  if (ep.method === "SSE") return toggleExplorerSse(ep);
  const fullPath = buildPathWithQuery(ep.path, getEffectiveQuery(ep, state));

  let bodyObj = null;
  if (ep.method === "POST") {
    const raw =
      state.bodyMap[ep.id] !== undefined
        ? state.bodyMap[ep.id]
        : JSON.stringify(ep.defaultBody ?? {}, null, 2);
    try {
      bodyObj = raw.trim() ? JSON.parse(raw) : {};
    } catch (err) {
      state.respMap[ep.id] = { status: 400, error: `JSON 语法错误: ${err.message}` };
      showToast("JSON Body 语法有误", true);
      render();
      return;
    }
  }

  state.loading = true;
  render();
  try {
    const res = await apiRequest(ep.method, fullPath, bodyObj);
    state.respMap[ep.id] = res;
    state.history.unshift({
      epId: ep.id,
      method: ep.method,
      path: fullPath,
      status: res.status,
      elapsedMs: res.elapsedMs,
    });
    if (state.history.length > 30) state.history.length = 30;
  } catch (err) {
    state.respMap[ep.id] = { status: 0, error: String(err) };
  } finally {
    state.loading = false;
    render();
  }
}

function toggleExplorerSse(ep) {
  if (state.sseActive) {
    state.sseActive.close();
    state.sseActive = null;
    render();
    return;
  }
  const fullPath = buildPathWithQuery(ep.path, getEffectiveQuery(ep, state));
  const es = new EventSource(withTokenQuery(fullPath));
  state.sseActive = es;
  state.epSseLogs.push(`<span style="color:#a855f7">[connecting] ${fullPath}</span>`);
  es.onopen = () => {
    state.epSseLogs.push(`<span style="color:#4ade80">[open] SSE 已连接</span>`);
    if (state.tab === "explorer") render();
  };
  es.onmessage = (ev) => {
    state.epSseLogs.push(`<span style="color:#7dd3fc">${new Date().toLocaleTimeString()}</span> ${ev.data}`);
    if (state.epSseLogs.length > 150) state.epSseLogs.shift();
    const box = document.getElementById("ep-sse-box");
    if (box) {
      box.innerHTML = state.epSseLogs.map((l) => `<div style="margin-bottom:6px">${l}</div>`).join("");
      box.scrollTop = box.scrollHeight;
    }
  };
  es.onerror = () => {
    state.epSseLogs.push(`<span style="color:#facc15">[reconnect/error] 连接断开或重连中…</span>`);
  };
  render();
}

function bindExplorer(ep) {
  const searchEl = document.getElementById("ep-search");
  if (searchEl) {
    searchEl.oninput = (e) => {
      const pos = e.target.selectionStart;
      state.search = e.target.value;
      render();
      const next = document.getElementById("ep-search");
      if (next) {
        next.focus();
        next.setSelectionRange(pos, pos);
      }
    };
  }

  document.querySelectorAll("[data-filter-chip]").forEach((btn) => {
    btn.onclick = () => {
      state.catalogFilter = btn.dataset.filterChip;
      render();
    };
  });

  document.querySelectorAll("[data-select-ep]").forEach((btn) => {
    btn.onclick = () => {
      if (state.sseActive) {
        state.sseActive.close();
        state.sseActive = null;
      }
      state.selectedId = btn.dataset.selectEp;
      render();
    };
  });

  document.querySelectorAll("[data-q-name]").forEach((inp) => {
    inp.oninput = () => {
      if (!state.queryMap[ep.id]) state.queryMap[ep.id] = {};
      state.queryMap[ep.id][inp.dataset.qName] = inp.value;
      const fullPath = buildPathWithQuery(ep.path, getEffectiveQuery(ep, state));
      const preview = document.getElementById("full-url-preview");
      if (preview) preview.innerHTML = `<span class="url-origin">${location.origin}</span>${fullPath}`;
      updateSnippetBox(ep);
    };
  });

  const bodyEl = document.getElementById("ep-body-editor");
  if (bodyEl) {
    bodyEl.oninput = () => {
      state.bodyMap[ep.id] = bodyEl.value;
      updateSnippetBox(ep);
    };
    bodyEl.onkeydown = (e) => {
      if (e.key === "Tab") {
        e.preventDefault();
        const s = bodyEl.selectionStart;
        const end = bodyEl.selectionEnd;
        bodyEl.value = bodyEl.value.slice(0, s) + "  " + bodyEl.value.slice(end);
        bodyEl.selectionStart = bodyEl.selectionEnd = s + 2;
        state.bodyMap[ep.id] = bodyEl.value;
        updateSnippetBox(ep);
      }
    };
  }

  const fmtBtn = document.getElementById("btn-fmt-body");
  if (fmtBtn && bodyEl) {
    fmtBtn.onclick = () => {
      try {
        const formatted = JSON.stringify(JSON.parse(bodyEl.value), null, 2);
        state.bodyMap[ep.id] = formatted;
        bodyEl.value = formatted;
        updateSnippetBox(ep);
        showToast("JSON 已格式化");
      } catch (err) {
        showToast("JSON 格式化失败: " + err.message, true);
      }
    };
  }

  const rstBtn = document.getElementById("btn-reset-body");
  if (rstBtn) {
    rstBtn.onclick = () => {
      delete state.bodyMap[ep.id];
      render();
      showToast("已恢复默认示例");
    };
  }

  document.getElementById("btn-copy-url")?.addEventListener("click", () => {
    const fullPath = buildPathWithQuery(ep.path, getEffectiveQuery(ep, state));
    navigator.clipboard.writeText(`${location.origin}${fullPath}`);
    showToast("已复制完整 URL");
  });

  const runBtn = document.getElementById("btn-run-ep");
  if (runBtn) runBtn.onclick = runCurrentEndpoint;

  const sseBtn = document.getElementById("btn-run-sse");
  if (sseBtn) sseBtn.onclick = () => toggleExplorerSse(ep);

  const clrSse = document.getElementById("btn-clear-ep-sse");
  if (clrSse) {
    clrSse.onclick = () => {
      state.epSseLogs = [];
      render();
    };
  }

  document.querySelectorAll("[data-snippet-lang]").forEach((btn) => {
    btn.onclick = () => {
      state.snippetLang = btn.dataset.snippetLang;
      render();
    };
  });

  document.querySelectorAll("[data-resp-tab]").forEach((btn) => {
    btn.onclick = () => {
      state.respTab = btn.dataset.respTab;
      render();
    };
  });

  const copySnip = document.getElementById("btn-copy-snippet");
  if (copySnip) {
    copySnip.onclick = () => {
      const txt = document.getElementById("snippet-preview")?.textContent || "";
      navigator.clipboard.writeText(txt);
      showToast("已复制代码片段");
    };
  }

  const copyResp = document.getElementById("btn-copy-resp");
  if (copyResp) {
    copyResp.onclick = () => {
      const resp = state.respMap[ep.id];
      if (!resp) return;
      const txt = resp.json ? JSON.stringify(resp.json, null, 2) : resp.rawText || "";
      navigator.clipboard.writeText(txt);
      showToast("已复制响应内容");
    };
  }

  const clrHist = document.getElementById("btn-clear-hist");
  if (clrHist) {
    clrHist.onclick = () => {
      state.history = [];
      render();
    };
  }

  document.querySelectorAll("[data-hist-idx]").forEach((li) => {
    li.onclick = () => {
      const item = state.history[Number(li.dataset.histIdx)];
      if (item) {
        state.selectedId = item.epId;
        render();
      }
    };
  });
}

function updateSnippetBox(ep) {
  const fullPath = buildPathWithQuery(ep.path, getEffectiveQuery(ep, state));
  const bodyText =
    state.bodyMap[ep.id] !== undefined
      ? state.bodyMap[ep.id]
      : ep.method === "POST"
      ? JSON.stringify(ep.defaultBody ?? {}, null, 2)
      : "";
  const box = document.getElementById("snippet-preview");
  if (box) box.textContent = generateSnippet(state.snippetLang, ep.method, fullPath, bodyText);
}

/* ── Console Actions ──────────────────────────────────────── */
async function loadFriends() {
  state.friendsHint = "加载中…";
  render();
  const q = encodeURIComponent(state.friendQ.trim());
  const kind = encodeURIComponent(state.friendKind);
  const res = await apiRequest("GET", `/api/friends?kind=${kind}&q=${q}&detail=1&limit=80`);
  if (res.json && res.json.ok) {
    state.friends = res.json.friends || [];
    state.friendsHint = state.friends.length ? "" : "无匹配联系人";
  } else {
    state.friends = [];
    state.friendsHint = (res.json && res.json.error) || `HTTP ${res.status}`;
  }
  if (state.tab === "console") render();
}

async function loadAgentLog() {
  try {
    const res = await apiRequest("GET", "/api/log");
    state.agentLogText = res.json
      ? JSON.stringify(res.json.lines || res.json.log || res.json, null, 2)
      : res.rawText;
    if (state.tab === "console") render();
  } catch (err) {
    state.agentLogText = String(err);
  }
}

function startConsoleSse() {
  if (state.consoleEs) {
    state.consoleEs.close();
    state.consoleEs = null;
  }
  const f = state.consoleFilter.trim();
  const path = "/api/events?mode=sync&seconds=86400" + (f ? "&chat=" + encodeURIComponent(f) : "");
  const es = new EventSource(withTokenQuery(path));
  state.consoleEs = es;
  state.consoleSseStatus = "连接中…";
  es.onopen = () => {
    state.consoleSseStatus = "newsync 已连接";
    if (state.tab === "console") render();
  };
  es.onerror = () => {
    state.consoleSseStatus = "重连中…";
  };
  es.onmessage = (ev) => {
    let d;
    try {
      d = JSON.parse(ev.data);
    } catch {
      return;
    }
    state.consoleEvents.push(d);
    if (state.consoleEvents.length > 200) state.consoleEvents.shift();
    const box = document.getElementById("c-stream-box");
    if (box) {
      if (box.querySelector(".resp-empty")) box.innerHTML = "";
      box.insertAdjacentHTML("beforeend", renderStreamItem(d));
      box.scrollTop = box.scrollHeight;
    }
  };
}

function bindConsole() {
  const cChat = document.getElementById("c-chat");
  const cText = document.getElementById("c-text");
  const cVia = document.getElementById("c-via");
  const cDry = document.getElementById("c-dry");

  if (cChat) cChat.oninput = () => (state.consoleChat = cChat.value);
  if (cText) {
    cText.oninput = () => (state.consoleText = cText.value);
    cText.onkeydown = (e) => {
      if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) {
        e.preventDefault();
        document.getElementById("c-send-btn")?.click();
      }
    };
  }
  if (cVia) cVia.onchange = () => (state.consoleVia = cVia.value);
  if (cDry) cDry.onchange = () => (state.consoleDry = cDry.checked);

  const sendBtn = document.getElementById("c-send-btn");
  if (sendBtn) {
    sendBtn.onclick = async () => {
      sendBtn.disabled = true;
      try {
        const res = await apiRequest("POST", "/api/send", {
          chat: state.consoleChat.trim(),
          text: state.consoleText,
          via: state.consoleVia,
          dry: state.consoleDry,
        });
        state.consoleSendOut = res.json || { status: res.status, raw: res.rawText };
        showToast(res.json && res.json.ok ? "发送成功" : "发送失败", !(res.json && res.json.ok));
        render();
      } finally {
        sendBtn.disabled = false;
      }
    };
  }

  document.getElementById("c-load-friends")?.addEventListener("click", loadFriends);
  const fq = document.getElementById("c-fq");
  if (fq) fq.oninput = () => (state.friendQ = fq.value);
  const fk = document.getElementById("c-fkind");
  if (fk) {
    fk.onchange = () => {
      state.friendKind = fk.value;
      loadFriends();
    };
  }

  document.querySelectorAll("[data-pick-wxid]").forEach((li) => {
    li.onclick = () => {
      state.consoleChat = li.dataset.pickWxid;
      render();
      document.getElementById("c-text")?.focus();
    };
  });

  const streamBox = document.getElementById("c-stream-box");
  if (streamBox) {
    streamBox.onclick = (e) => {
      const replyBtn = e.target.closest("[data-reply-chat]");
      if (replyBtn) {
        state.consoleChat = replyBtn.dataset.replyChat;
        render();
        document.getElementById("c-text")?.focus();
        showToast(`已选中会话 ${state.consoleChat}`);
        return;
      }
      const revBtn = e.target.closest("[data-fill-revoke]");
      if (revBtn) {
        state.bodyMap["revoke"] = JSON.stringify(JSON.parse(revBtn.dataset.fillRevoke), null, 2);
        state.selectedId = "revoke";
        switchTab("explorer");
        showToast("已预填撤回参数");
      }
    };
  }

  const cFilter = document.getElementById("c-filter");
  if (cFilter) cFilter.oninput = () => (state.consoleFilter = cFilter.value);

  document.getElementById("c-sse-toggle")?.addEventListener("click", () => {
    if (state.consoleEs) {
      state.consoleEs.close();
      state.consoleEs = null;
      state.consoleSseStatus = "已断开";
      render();
    } else {
      startConsoleSse();
      render();
    }
  });

  document.getElementById("c-sse-clear")?.addEventListener("click", () => {
    state.consoleEvents = [];
    render();
  });

  document.getElementById("wh-save")?.addEventListener("click", async () => {
    const urls = (document.getElementById("wh-urls")?.value || "")
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);
    const body = {
      urls,
      self_echo: Boolean(document.getElementById("wh-self")?.checked),
    };
    const sec = document.getElementById("wh-secret")?.value;
    if (sec !== undefined && sec !== "") body.secret = sec;
    const res = await apiRequest("POST", "/api/webhook", body);
    if (res.json && res.json.ok) {
      state.webhook = res.json;
      refreshGlobalStatus();
      render();
      showToast("Webhook 配置已更新");
    } else {
      showToast((res.json && res.json.error) || `HTTP ${res.status}`, true);
    }
  });

  document.getElementById("wh-clear")?.addEventListener("click", async () => {
    const res = await apiRequest("DELETE", "/api/webhook");
    if (res.json && res.json.ok) {
      state.webhook = res.json;
      refreshGlobalStatus();
      render();
      showToast("Webhook 已清空");
    }
  });

  document.getElementById("c-reload-log")?.addEventListener("click", loadAgentLog);
}

/* ── Boot & Global Bindings ───────────────────────────────── */
function init() {
  initTheme();
  updateTokenBadge();

  document.querySelectorAll(".tab-btn").forEach((btn) => {
    btn.onclick = () => switchTab(btn.dataset.tab);
  });

  document.getElementById("btn-theme").onclick = toggleTheme;
  document.getElementById("pill-agent").onclick = () => {
    refreshGlobalStatus();
    showToast("已刷新状态");
  };
  document.getElementById("pill-sync").onclick = refreshGlobalStatus;

  const modal = document.getElementById("token-modal");
  const inp = document.getElementById("input-token");
  document.getElementById("btn-token").onclick = () => {
    inp.value = getToken();
    modal.classList.remove("hidden");
    inp.focus();
  };
  document.getElementById("btn-token-close").onclick = () => modal.classList.add("hidden");
  document.getElementById("btn-token-clear").onclick = () => {
    setToken("");
    inp.value = "";
    updateTokenBadge();
    modal.classList.add("hidden");
    refreshGlobalStatus();
    showToast("已清空 Token");
  };
  document.getElementById("btn-token-save").onclick = () => {
    setToken(inp.value);
    updateTokenBadge();
    modal.classList.add("hidden");
    refreshGlobalStatus();
    showToast("Token 已保存");
  };

  window.addEventListener("keydown", (e) => {
    if ((e.metaKey || e.ctrlKey) && e.key === "1") { e.preventDefault(); switchTab("explorer"); }
    if ((e.metaKey || e.ctrlKey) && e.key === "2") { e.preventDefault(); switchTab("console"); }
    if ((e.metaKey || e.ctrlKey) && e.key === "3") { e.preventDefault(); switchTab("guide"); }
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
      e.preventDefault();
      if (state.tab !== "explorer") switchTab("explorer");
      document.getElementById("ep-search")?.focus();
    }
    if ((e.metaKey || e.ctrlKey) && e.key === "Enter" && state.tab === "explorer") {
      e.preventDefault();
      runCurrentEndpoint();
    }
  });

  render();
  refreshGlobalStatus();
  setInterval(refreshGlobalStatus, 15000);
}

init();
