/**
 * HTTP / SSE 客户端工具 + JSON 语法高亮 + 多语言代码片段生成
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

  // python
  if (isSSE) {
    return `import urllib.request\n\nwith urllib.request.urlopen("${withTokenQuery(url)}") as resp:\n    for line in resp:\n        print(line.decode().rstrip())`;
  }
  const hdrLine = tk ? `, headers={"X-WXR-Token": "${tk}"}` : "";
  if (httpMethod === "GET") {
    return `import requests\n\nres = requests.get("${url}"${hdrLine})\nprint(res.json())`;
  }
  return `import requests\n\nres = requests.${httpMethod.toLowerCase()}(\n    "${url}",\n    json=${bodyText || "{}"}${hdrLine}\n)\nprint(res.json())`;
}
