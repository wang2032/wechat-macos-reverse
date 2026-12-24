/**
 * HTTP / SSE 客户端工具 + JSON 树折叠/高亮 + 多语言代码片段生成
 */

const TOKEN_STORAGE_KEY = "wxr_sendapi_token";

export function getToken() {
  const fromUrl = new URLSearchParams(location.search).get("token");
  if (fromUrl) return fromUrl;
  return localStorage.getItem(TOKEN_STORAGE_KEY) || "";
}

export function setToken(val) {
  const clean = (val || "").trim();
  if (clean) localStorage.setItem(TOKEN_STORAGE_KEY, clean);
  else localStorage.removeItem(TOKEN_STORAGE_KEY);
}

export function withTokenQuery(url) {
  const tk = getToken();
  if (!tk) return url;
  return url + (url.includes("?") ? "&" : "?") + "token=" + encodeURIComponent(tk);
}

export function buildPathWithQuery(basePath, queryObj) {
  const sp = new URLSearchParams();
  Object.entries(queryObj || {}).forEach(([k, v]) => {
    const s = String(v ?? "").trim();
    if (s !== "") sp.set(k, s);
  });
  const qs = sp.toString();
  return qs ? `${basePath}?${qs}` : basePath;
}

export async function apiRequest(method, path, bodyObj = null, signal = undefined) {
  const headers = {};
  const tk = getToken();
  if (tk) headers["X-WXR-Token"] = tk;

  const opts = { method, headers, cache: "no-store", signal };
  if (method !== "GET" && method !== "HEAD" && bodyObj !== null && bodyObj !== undefined) {
    headers["Content-Type"] = "application/json";
    opts.body = typeof bodyObj === "string" ? bodyObj : JSON.stringify(bodyObj);
  }

  const t0 = performance.now();
  const resp = await fetch(path, opts);
  const elapsedMs = Math.round(performance.now() - t0);
  const rawText = await resp.text();
  const bytes = new Blob([rawText]).size;

  let json = null;
  try {
    json = JSON.parse(rawText);
  } catch {
    json = null;
  }

  return {
    status: resp.status,
    ok: resp.ok,
    elapsedMs,
    bytes,
    rawText,
    json,
    headers: Object.fromEntries(resp.headers.entries()),
  };
}

export function escapeHtml(str) {
  return String(str ?? "").replace(/[&<>"]/g, (c) => ({
    "&": "&amp;",
    "<": "&lt;",
    ">": "&gt;",
    '"': "&quot;",
  }[c]));
}

export function highlightJson(objOrText) {
  const text = typeof objOrText === "string" ? objOrText : JSON.stringify(objOrText, null, 2);
  const esc = escapeHtml(text);
  return esc.replace(
    /(&quot;(\\u[a-zA-Z0-9]{4}|\\[^u]|[^\\&])*&quot;(\s*:)?|\b(true|false|null)\b|-?\d+(?:\.\d*)?(?:[eE][+-]?\d+)?)/g,
    (match) => {
      if (match.startsWith("&quot;")) {
        return match.endsWith(":") ? `<span class="jk">${match}</span>` : `<span class="js">${match}</span>`;
      }
      if (match === "true" || match === "false") return `<span class="jb">${match}</span>`;
      if (match === "null") return `<span class="jl">${match}</span>`;
      return `<span class="jn">${match}</span>`;
    }
  );
}

/**
 * 可折叠交互式 JSON 树渲染（默认展开前 2 层，深层或长数组可点击展开）
 */
export function renderJsonTree(val, keyName = null, depth = 0) {
  const keyHtml = keyName !== null ? `<span class="jk">"${escapeHtml(keyName)}"</span>: ` : "";

  if (val === null) return `<div class="jrow">${keyHtml}<span class="jl">null</span></div>`;
  if (typeof val === "boolean") return `<div class="jrow">${keyHtml}<span class="jb">${val}</span></div>`;
  if (typeof val === "number") return `<div class="jrow">${keyHtml}<span class="jn">${val}</span></div>`;
  if (typeof val === "string") {
    return `<div class="jrow">${keyHtml}<span class="js">"${escapeHtml(val)}"</span></div>`;
  }

  const isArr = Array.isArray(val);
  const entries = isArr ? val.map((v, i) => [String(i), v]) : Object.entries(val);
  const openBr = isArr ? "[" : "{";
  const closeBr = isArr ? "]" : "}";

  if (!entries.length) {
    return `<div class="jrow">${keyHtml}<span class="jmeta">${openBr}${closeBr}</span></div>`;
  }

  const collapsed = depth >= 2 || (isArr && entries.length > 25);
  const summary = isArr ? `${entries.length} items` : `${entries.length} keys`;
  const children = entries
    .map(([k, v]) => renderJsonTree(v, isArr ? null : k, depth + 1))
    .join("");

  return `
    <div class="jwrap" data-jcollapsed="${collapsed ? "1" : "0"}">
      <div class="jrow">
        <button type="button" class="jtoggle" data-jtoggle="1">${collapsed ? "▸" : "▾"}</button>
        <span>${keyHtml}${openBr}</span>
        <span class="jmeta ${collapsed ? "" : "hidden"}" data-jmeta="1"> ${summary} ${closeBr}</span>
      </div>
      <div class="jnode ${collapsed ? "hidden" : ""}" data-jbody="1">${children}</div>
      <div class="${collapsed ? "hidden" : ""}" data-jend="1">${closeBr}</div>
    </div>`;
}

export function generateSnippet(lang, method, fullPath, bodyText) {
  const origin = location.origin;
  const url = `${origin}${fullPath}`;
  const tk = getToken();
  const isSSE = method === "SSE";
  const httpMethod = isSSE ? "GET" : method;

  if (lang === "curl") {
    const parts = [`curl -s`];
    if (isSSE) parts[0] = "curl -N";
    else if (httpMethod !== "GET") parts.push(`-X ${httpMethod}`);
    if (tk) parts.push(`-H 'X-WXR-Token: ${tk}'`);
    if (!isSSE && httpMethod !== "GET" && bodyText) {
      parts.push(`-H 'Content-Type: application/json'`);
      parts.push(`-d '${bodyText.replace(/'/g, "'\\''")}'`);
    }
    parts.push(`"${url}"`);
    return parts.join(" \\\n  ");
  }

  if (lang === "js") {
    if (isSSE) {
      return `const es = new EventSource("${withTokenQuery(url)}");\nes.onmessage = (ev) => console.log(JSON.parse(ev.data));`;
    }
    const hdrs = {};
    if (tk) hdrs["X-WXR-Token"] = tk;
    if (httpMethod !== "GET" && bodyText) hdrs["Content-Type"] = "application/json";
    const optLines = [`method: "${httpMethod}"`];
    if (Object.keys(hdrs).length) optLines.push(`headers: ${JSON.stringify(hdrs, null, 2)}`);
    if (httpMethod !== "GET" && bodyText) optLines.push(`body: JSON.stringify(${bodyText})`);
    return `const res = await fetch("${url}", {\n  ${optLines.join(",\n  ").replace(/\n/g, "\n  ")}\n});\nconst data = await res.json();\nconsole.log(data);`;
  }

  if (isSSE) {
    return `import urllib.request\n\nwith urllib.request.urlopen("${withTokenQuery(url)}") as resp:\n    for line in resp:\n        print(line.decode().rstrip())`;
  }
  const hdrLine = tk ? `, headers={"X-WXR-Token": "${tk}"}` : "";
  if (httpMethod === "GET") {
    return `import requests\n\nres = requests.get("${url}"${hdrLine})\nprint(res.json())`;
  }
  return `import requests\n\nres = requests.${httpMethod.toLowerCase()}(\n    "${url}",\n    json=${bodyText || "{}"}${hdrLine}\n)\nprint(res.json())`;
}

export function downloadJsonFile(filename, data) {
  const txt = typeof data === "string" ? data : JSON.stringify(data, null, 2);
  const blob = new Blob([txt], { type: "application/json;charset=utf-8" });
  const a = document.createElement("a");
  a.href = URL.createObjectURL(blob);
  a.download = filename;
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}

export const WEBHOOK_9000_CMD = `python3 - <<'PY'
import hashlib, hmac, json
from http.server import BaseHTTPRequestHandler, HTTPServer

SECRET = b"123456"

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        sig = self.headers.get("X-WXR-Signature", "")
        ok = hmac.compare_digest("sha256=" + hmac.new(SECRET, body, hashlib.sha256).hexdigest(), sig)
        print(f"\\n=== {self.path} | sig_ok={ok} ===", flush=True)
        print(json.dumps(json.loads(body), ensure_ascii=False, indent=2), flush=True)
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a): pass

HTTPServer(("127.0.0.1", 9000), H).serve_forever()
PY`;
