import AppKit
import SwiftUI
import WebKit

struct WebViewContainer: NSViewRepresentable {
    let url: URL
    let reloadToken: UUID
    var hermesTab: String? = nil
    var hideWebTopbar: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.preferences.isElementFullscreenEnabled = true

        let controller = WKUserContentController()
        controller.addUserScript(
            WKUserScript(
                source: Self.earlyLightScript(),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        controller.addUserScript(
            WKUserScript(
                source: Self.lateLightAndTabScript(hermesTab: hermesTab, hideTopbar: hideWebTopbar),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )
        cfg.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.setValue(true, forKey: "drawsBackground")
        webView.underPageBackgroundColor = NSColor(red: 0.961, green: 0.969, blue: 0.984, alpha: 1.0)

        context.coordinator.lastURL = url
        context.coordinator.lastReloadToken = reloadToken
        context.coordinator.lastHermesTab = hermesTab
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastURL != url || context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastURL = url
            context.coordinator.lastReloadToken = reloadToken
            context.coordinator.lastHermesTab = hermesTab
            webView.load(URLRequest(url: url))
            return
        }
        if context.coordinator.lastHermesTab != hermesTab, let tab = hermesTab {
            context.coordinator.lastHermesTab = hermesTab
            let js = """
            (function() {
              var btn = document.querySelector('.tab[data-tab="\(tab)"]');
              if (btn) btn.click();
            })();
            """
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private static func earlyLightScript() -> String {
        """
        (function() {
          try {
            localStorage.setItem('wxr_sendapi_theme', 'light');
            document.documentElement.setAttribute('data-theme', 'light');
          } catch (e) {}
        })();
        """
    }

    private static func lateLightAndTabScript(hermesTab: String?, hideTopbar: Bool) -> String {
        let hideTopbarCSS = hideTopbar ? """
          .shell > .topbar { display: none !important; }
          .app-shell > .topbar .brand,
          .app-shell > .topbar .topbar-right { display: none !important; }
          .app-shell > .topbar {
            height: 44px !important;
            background: #ffffff !important;
            border-bottom: 1px solid rgba(15, 23, 42, 0.08) !important;
          }
        """ : ""

        let switchTabJS: String
        if let tab = hermesTab {
            switchTabJS = """
            (function() {
              function activateTab() {
                var btn = document.querySelector('.tab[data-tab="\(tab)"]');
                if (btn) { btn.click(); return true; }
                return false;
              }
              if (!activateTab()) {
                setTimeout(activateTab, 120);
                setTimeout(activateTab, 400);
              }
            })();
            """
        } else {
            switchTabJS = ""
        }

        return """
        (function() {
          try {
            localStorage.setItem('wxr_sendapi_theme', 'light');
            document.documentElement.setAttribute('data-theme', 'light');
            var btn = document.getElementById('btn-theme');
            if (btn) btn.style.display = 'none';
          } catch (e) {}

          if (!document.getElementById('hermeswx-pure-light')) {
            var style = document.createElement('style');
            style.id = 'hermeswx-pure-light';
            style.textContent = `
              :root {
                --bg: #f5f7fb !important;
                --panel: #ffffff !important;
                --panel-2: #f1f4f9 !important;
                --line: rgba(15, 23, 42, 0.08) !important;
                --fg: #0f172a !important;
                --dim: #64748b !important;
                --acc: #2563eb !important;
                --ok: #16a34a !important;
                --warn: #d97706 !important;
                --err: #dc2626 !important;
                --bg-1: #f5f7fb !important;
                --bg-2: #ffffff !important;
                --bg-3: #edf1f7 !important;
                --bg-elevated: #e2e8f0 !important;
                --fg-1: #0f172a !important;
                --fg-2: #475569 !important;
                --fg-3: #64748b !important;
                --border-1: rgba(15, 23, 42, 0.08) !important;
                --border-2: rgba(15, 23, 42, 0.16) !important;
                --code-bg: #f8fafc !important;
                --code-surface: #f1f5f9 !important;
                --code-border: rgba(15, 23, 42, 0.09) !important;
                --code-fg: #1e293b !important;
                --code-muted: #475569 !important;
                --code-subtle: #64748b !important;
                --json-key: #0369a1 !important;
                --json-str: #15803d !important;
                --json-num: #b45309 !important;
                --json-bool: #7e22ce !important;
                --json-null: #64748b !important;
              }
              html, body, .shell, .app-shell, .main {
                background: #f5f7fb !important;
                color: #0f172a !important;
              }
              /* Keep SendAPI full web view airy instead of squished 3 columns */
              @media (max-width: 1280px) {
                .explorer-layout {
                  grid-template-columns: 240px 1fr !important;
                  grid-template-rows: auto auto !important;
                  overflow-y: auto !important;
                  height: auto !important;
                }
                .explorer-layout .pane-sidebar {
                  grid-row: 1 / span 2 !important;
                  max-height: calc(100vh - 44px) !important;
                }
                .explorer-right {
                  grid-column: 2 !important;
                  min-height: 360px !important;
                  border-top: 1px solid rgba(15, 23, 42, 0.08) !important;
                }
              }
              .pane-scroll { padding: 22px 24px 32px !important; }
              \(hideTopbarCSS)
              .card, .kpi-card, .draft-box, .mood-card, .ev-node, .step-node, .cite-item,
              .neon-kpi, .pipeline-strip, .trace-row, .draft-card, .pipe-node {
                background: #ffffff !important;
                background-image: none !important;
                border-color: rgba(15, 23, 42, 0.08) !important;
                box-shadow: 0 1px 4px rgba(15, 23, 42, 0.04) !important;
              }
              .neon-kpi::after { display: none !important; }
              .card-head {
                background: #f8fafc !important;
                color: #334155 !important;
              }
              .trace-row.selected, .ev-node.selected, .mood-card.selected {
                background: rgba(37, 99, 235, 0.07) !important;
                border-color: #2563eb !important;
                box-shadow: none !important;
              }
              .code-box, pre, code, .code-block, .json-panel {
                background: #f8fafc !important;
                color: #1e293b !important;
                border-color: rgba(15, 23, 42, 0.09) !important;
              }
              .input, .textarea, .select, input, textarea, select {
                background: #ffffff !important;
                color: #0f172a !important;
                border-color: rgba(15, 23, 42, 0.14) !important;
              }
              .btn {
                background: #ffffff !important;
                color: #0f172a !important;
                border-color: rgba(15, 23, 42, 0.14) !important;
              }
              .btn.primary {
                background: #2563eb !important;
                border-color: #2563eb !important;
                color: #ffffff !important;
              }
              .meter-track, .waterfall-bar-wrap, .heat-bar {
                background: rgba(15, 23, 42, 0.07) !important;
              }
              .bubble-row.other .bubble-msg {
                background: #f1f5f9 !important;
                color: #0f172a !important;
              }
              .bubble-row.mine .bubble-msg {
                background: rgba(22, 163, 74, 0.12) !important;
                color: #0f172a !important;
              }
              .bubble-chip {
                background: rgba(22, 163, 74, 0.12) !important;
                color: #15803d !important;
              }
              .dir-in { color: #0369a1 !important; }
              .dir-out { color: #15803d !important; }
              .mood-happy { color: #15803d !important; }
              .mood-warm { color: #0e7490 !important; }
              .mood-calm { color: #1d4ed8 !important; }
              .mood-tired { color: #7e22ce !important; }
              .mood-stress { color: #c2410c !important; }
              .mood-cold { color: #b91c1c !important; }
              .json-hl .jk { color: #0369a1 !important; }
              .json-hl .js { color: #15803d !important; }
              .json-hl .jn { color: #b45309 !important; }
              .json-hl .jb { color: #7e22ce !important; }
              .toast {
                background: #ffffff !important;
                color: #0f172a !important;
                box-shadow: 0 4px 16px rgba(15, 23, 42, 0.12) !important;
              }
            `;
            document.head.appendChild(style);
          }

          \(switchTabJS)
        })();
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var lastURL: URL?
        var lastReloadToken: UUID?
        var lastHermesTab: String?

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let targetURL = navigationAction.request.url {
                if targetURL.host == "127.0.0.1" || targetURL.host == "localhost" {
                    webView.load(URLRequest(url: targetURL))
                } else {
                    NSWorkspace.shared.open(targetURL)
                }
            }
            return nil
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            if let targetURL = navigationAction.request.url,
               navigationAction.navigationType == .linkActivated,
               targetURL.host != "127.0.0.1",
               targetURL.host != "localhost" {
                NSWorkspace.shared.open(targetURL)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
