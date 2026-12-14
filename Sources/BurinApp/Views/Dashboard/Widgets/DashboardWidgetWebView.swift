//
//  DashboardWidgetWebView.swift
//  burin
//

import SwiftUI
import WebKit
import BurinCore

/// Sandboxed widget renderer. Uses a non-persistent WKWebsiteDataStore,
/// installs a strict Content-Security-Policy, blocks every navigation that
/// isn't the initial document load, denies popups, and only forwards bridge
/// messages whose action names appear in the manifest.
struct DashboardWidgetWebView: NSViewRepresentable {
    @ObservedObject var controller: DashboardWidgetController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let contentController = WKUserContentController()
        contentController.add(context.coordinator, name: DashboardWidgetWebView.bridgeMessageName)
        contentController.addUserScript(WKUserScript(
            source: DashboardWidgetSandboxPolicy.bridgeBootstrapScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        configuration.userContentController = contentController

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.webView = webView

        context.coordinator.installContentRulesThenLoad()

        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.refreshIfNeeded(webView: nsView)
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        nsView.uiDelegate = nil
        nsView.configuration.userContentController.removeScriptMessageHandler(
            forName: DashboardWidgetWebView.bridgeMessageName
        )
        coordinator.webView = nil
    }

    static let bridgeMessageName = "burinHost"

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        weak var webView: WKWebView?
        let controller: DashboardWidgetController
        private var hasLoadedInitialContent = false
        private var initialNavigationsRemaining = 0
        private var contentRuleList: WKContentRuleList?

        init(controller: DashboardWidgetController) {
            self.controller = controller
        }

        func loadInitialContent() {
            guard let webView, controller.isWebViewMounted else { return }
            controller.markLoading()
            initialNavigationsRemaining = 1
            switch controller.manifest.source {
            case .inlineHTML(let html):
                let wrapped = DashboardWidgetSandboxPolicy.wrappedInlineHTML(
                    for: controller.manifest,
                    html: html
                )
                webView.loadHTMLString(wrapped, baseURL: nil)
            case .bundle(let entry):
                guard let bundleRoot = controller.bundleRoot else {
                    controller.markFailed(DashboardWidgetBridgeError(
                        code: "missing_bundle",
                        message: "Widget manifest declares a bundle source but no bundle root is wired up."
                    ))
                    return
                }
                let entryURL = bundleRoot.appendingPathComponent(entry)
                webView.loadFileURL(entryURL, allowingReadAccessTo: bundleRoot)
            }
            hasLoadedInitialContent = true
        }

        func installContentRulesThenLoad() {
            do {
                let json = try DashboardWidgetSandboxPolicy.contentRuleListJSON(
                    for: controller.manifest
                )
                guard let store = WKContentRuleListStore.default() else {
                    controller.markFailed(DashboardWidgetBridgeError(
                        code: "rule_store_unavailable",
                        message: "WKContentRuleListStore is unavailable; refusing to load widget."
                    ))
                    return
                }
                let ruleIdentifier = [
                    "burin-widget",
                    controller.manifest.widgetID,
                    String(controller.manifest.contentHash.prefix(12))
                ].joined(separator: "-")
                store.compileContentRuleList(
                    forIdentifier: ruleIdentifier,
                    encodedContentRuleList: json
                ) { [weak self] list, error in
                    guard let self else { return }
                    guard self.controller.isWebViewMounted else { return }
                    if let error {
                        self.controller.markFailed(DashboardWidgetBridgeError(
                            code: "rule_compile_failed",
                            message: "Network policy could not be compiled: \(error.localizedDescription)"
                        ))
                        return
                    }
                    if let list {
                        self.contentRuleList = list
                        self.webView?.configuration.userContentController.add(list)
                    }
                    self.loadInitialContent()
                }
            } catch {
                controller.markFailed(DashboardWidgetBridgeError(
                    code: "rule_serialize_failed",
                    message: error.localizedDescription
                ))
            }
        }

        func refreshIfNeeded(webView: WKWebView) {
            if !hasLoadedInitialContent {
                self.webView = webView
                installContentRulesThenLoad()
            }
        }

        // The decisionHandler is annotated WK_SWIFT_UI_ACTOR (@MainActor) in the
        // current WebKit SDK; the @MainActor here makes the signature actually
        // satisfy the optional WKNavigationDelegate requirement (without it the
        // method only "nearly matches" and the navigation policy — which blocks
        // every non-initial navigation for sandboxed widget content — is never
        // installed).
        func webView(
            _: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            if initialNavigationsRemaining > 0,
               navigationAction.navigationType == .other,
               navigationAction.targetFrame?.isMainFrame == true {
                initialNavigationsRemaining -= 1
                decisionHandler(.allow)
                return
            }
            let urlString = navigationAction.request.url?.absoluteString ?? "<no url>"
            Task { @MainActor in
                self.controller.recordBlocked(.navigation(url: urlString))
            }
            decisionHandler(.cancel)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith _: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures _: WKWindowFeatures
        ) -> WKWebView? {
            Task { @MainActor in
                self.controller.recordBlocked(.popup(url: navigationAction.request.url?.absoluteString))
            }
            return nil
        }

        func webView(_: WKWebView, didFinish _: WKNavigation!) {
            Task { @MainActor in
                guard self.controller.isWebViewMounted else { return }
                self.controller.markActive()
            }
        }

        func webView(_: WKWebView, didFail _: WKNavigation!, withError error: Error) {
            let bridgeError = DashboardWidgetBridgeError(
                code: "navigation_failed",
                message: error.localizedDescription
            )
            Task { @MainActor in
                guard self.controller.isWebViewMounted else { return }
                self.controller.markFailed(bridgeError)
            }
        }

        func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
            let bridgeError = DashboardWidgetBridgeError(
                code: "provisional_navigation_failed",
                message: error.localizedDescription
            )
            Task { @MainActor in
                guard self.controller.isWebViewMounted else { return }
                self.controller.markFailed(bridgeError)
            }
        }

        func userContentController(
            _: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard message.name == DashboardWidgetWebView.bridgeMessageName else { return }
            guard controller.isWebViewMounted else { return }
            guard let dict = message.body as? [String: Any],
                  let data = try? JSONSerialization.data(
                    withJSONObject: dict,
                    options: [.sortedKeys]
                  ) else {
                Task { @MainActor in
                    self.controller.recordBlocked(.malformedEnvelope(
                        "Bridge expected a JSON-serializable object."
                    ))
                }
                return
            }
            Task { [weak self] in
                guard let self else { return }
                if let response = await self.controller.dispatchEnvelope(data) {
                    let script = (try? DashboardWidgetSandboxPolicy.responseDispatchJavaScript(response)) ?? ""
                    if !script.isEmpty {
                        await MainActor.run {
                            guard self.controller.isWebViewMounted else { return }
                            self.webView?.evaluateJavaScript(script, completionHandler: nil)
                        }
                    }
                }
            }
        }
    }
}
