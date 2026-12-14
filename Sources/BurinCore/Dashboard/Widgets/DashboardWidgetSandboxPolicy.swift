import Foundation

/// Renders the security headers and JS helpers a sandboxed widget runtime
/// must apply when hosting a manifest. Keeping this in `BurinCore` lets it be
/// unit-tested without WebKit, so the WKWebView wrapper in `BurinApp` only
/// has to plumb the policy through `WKWebViewConfiguration`.
public enum DashboardWidgetSandboxPolicy {
    /// JS shim exposed as `window.burinHost.request(action, payload)` returning
    /// a Promise that resolves with the host's typed response.
    public static let bridgeBootstrapScript: String = #"""
    (function () {
      if (window.burinHost) return;
      window.__burinHostPending = window.__burinHostPending || {};
      window.__burinHostCounter = 0;
      window.burinHost = {
        request: function (action, payload) {
          return new Promise(function (resolve, reject) {
            window.__burinHostCounter += 1;
            var id = 'host:' + window.__burinHostCounter;
            window.__burinHostPending[id] = { resolve: resolve, reject: reject };
            try {
              window.webkit.messageHandlers.burinHost.postMessage({
                id: id,
                action: action,
                payload: payload === undefined ? null : payload,
                envelope_version: 1
              });
            } catch (err) {
              delete window.__burinHostPending[id];
              reject({ code: 'bridge_unavailable', message: String(err) });
            }
          });
        }
      };
      window.__burinHostResolve = function (response) {
        var pending = window.__burinHostPending[response.id];
        if (!pending) return;
        delete window.__burinHostPending[response.id];
        if (response.ok) {
          pending.resolve(response.result == null ? null : response.result);
        } else {
          pending.reject(response.error || { code: 'unknown', message: 'unknown error' });
        }
      };
    })();
    """#

    /// Build the Content-Security-Policy that a widget's HTML page should
    /// carry. Keeps `default-src 'none'`, only opens the doors the manifest
    /// explicitly asked for.
    public static func contentSecurityPolicy(
        for manifest: DashboardWidgetManifest
    ) -> String {
        var directives: [String] = []
        directives.append("default-src 'none'")
        directives.append("script-src 'unsafe-inline'")
        directives.append("style-src 'unsafe-inline'")
        directives.append("img-src 'self' \(imgConnectExtensions(manifest))")
        directives.append("font-src 'self' \(imgConnectExtensions(manifest))")
        directives.append("connect-src \(connectSrcDirective(manifest))")
        directives.append("frame-src 'none'")
        directives.append("object-src 'none'")
        directives.append("form-action 'none'")
        directives.append("base-uri 'none'")
        return directives.joined(separator: "; ")
    }

    /// Convert the manifest network policy to a WKContentRuleList compatible
    /// JSON spec. An empty allow-list collapses to a single block-all rule.
    public static func contentRuleListJSON(
        for manifest: DashboardWidgetManifest
    ) throws -> String {
        let policy = manifest.networkPolicy
        var rules: [[String: Any]] = []

        if !policy.allowedHosts.isEmpty {
            for host in policy.allowedHosts {
                rules.append([
                    "trigger": [
                        "url-filter": "^https://\(NSRegularExpression.escapedPattern(for: host))(/|$)"
                    ],
                    "action": ["type": "ignore-previous-rules"]
                ])
            }
        }

        rules.append([
            "trigger": [
                "url-filter": ".*",
                "resource-type": ["script", "image", "style-sheet", "font", "media", "raw", "document", "fetch", "xmlhttprequest", "websocket"]
            ],
            "action": ["type": "block"]
        ])

        if !policy.allowDataURIs {
            rules.append([
                "trigger": ["url-filter": "^data:"],
                "action": ["type": "block"]
            ])
        }
        if !policy.allowBlobURIs {
            rules.append([
                "trigger": ["url-filter": "^blob:"],
                "action": ["type": "block"]
            ])
        }

        let data = try JSONSerialization.data(
            withJSONObject: rules,
            options: [.sortedKeys]
        )
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    /// Wrap a manifest's inline HTML with the policy headers and bootstrap
    /// script in a deterministic way. The wrapper preserves the user's `<head>`
    /// content but always sets a CSP and viewport.
    public static func wrappedInlineHTML(for manifest: DashboardWidgetManifest, html: String) -> String {
        let csp = contentSecurityPolicy(for: manifest)
        let meta = """
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        """

        let lowercased = html.lowercased()
        if lowercased.contains("<head") {
            return html.replacingOccurrences(
                of: "<head>",
                with: "<head>\n\(meta)",
                options: .caseInsensitive,
                range: html.range(of: "<head>", options: .caseInsensitive)
            )
        }

        return """
        <!DOCTYPE html>
        <html><head>
        \(meta)
        </head>
        <body>
        \(html)
        </body></html>
        """
    }

    /// Encode a host response into the JS call that resolves the widget's
    /// pending promise.
    public static func responseDispatchJavaScript(_ response: DashboardWidgetBridgeResponse) throws -> String {
        let encoder = JSONEncoder()
        let data = try encoder.encode(response)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        return "window.__burinHostResolve(\(json));"
    }

    private static func connectSrcDirective(_ manifest: DashboardWidgetManifest) -> String {
        var entries: [String] = []
        for host in manifest.networkPolicy.allowedHosts {
            entries.append("https://\(host)")
        }
        if manifest.networkPolicy.allowDataURIs { entries.append("data:") }
        if manifest.networkPolicy.allowBlobURIs { entries.append("blob:") }
        return entries.isEmpty ? "'none'" : entries.joined(separator: " ")
    }

    private static func imgConnectExtensions(_ manifest: DashboardWidgetManifest) -> String {
        var extras: [String] = []
        if manifest.networkPolicy.allowDataURIs { extras.append("data:") }
        if manifest.networkPolicy.allowBlobURIs { extras.append("blob:") }
        return extras.joined(separator: " ")
    }
}
