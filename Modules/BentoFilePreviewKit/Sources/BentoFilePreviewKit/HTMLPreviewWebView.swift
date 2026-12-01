import Foundation
import SwiftUI
import WebKit
import BentoFoundationKit
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Prepends an offline Content-Security-Policy `<meta>` tag so rendered HTML
/// previews can execute self-contained inline CSS/JS (interactive UI specs,
/// local reports) without making any network requests or reading `file://` URLs.
public enum HTMLPreviewSanitizer {
    public static let offlineCSPMeta =
        #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:;">"#

    public static func injectOfflineCSP(_ html: String) -> String {
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        if let headRegex = try? NSRegularExpression(pattern: #"<head(?:\s[^>]*)?>"#, options: .caseInsensitive),
           let match = headRegex.firstMatch(in: html, range: range),
           let swiftRange = Range(match.range, in: html) {
            var out = html
            out.insert(contentsOf: "\n" + offlineCSPMeta, at: swiftRange.upperBound)
            return out
        }
        if let doctypeRegex = try? NSRegularExpression(pattern: #"<!doctype[^>]*>"#, options: .caseInsensitive),
           let match = doctypeRegex.firstMatch(in: html, range: range),
           let swiftRange = Range(match.range, in: html) {
            var out = html
            out.insert(contentsOf: "\n" + offlineCSPMeta, at: swiftRange.upperBound)
            return out
        }
        return offlineCSPMeta + "\n" + html
    }
}

/// Offline sandboxed WebView for `.html` / `.htm` file previews.
@MainActor
final class HTMLPreviewWebView: WKWebView, WKNavigationDelegate {
    private var didLoadInitial = false

    static func makePreview() -> HTMLPreviewWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        let view = HTMLPreviewWebView(frame: .zero, configuration: cfg)
        view.navigationDelegate = view
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        view.allowsMagnification = true
        #endif
        return view
    }

    func render(html: String) {
        didLoadInitial = false
        loadHTMLString(HTMLPreviewSanitizer.injectOfflineCSP(html), baseURL: nil)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        didLoadInitial = true
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .other,
           !didLoadInitial,
           navigationAction.request.url == nil || navigationAction.request.url?.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }
        if navigationAction.navigationType == .linkActivated,
           let url = navigationAction.request.url {
            LinkRouter.open(url.absoluteString)
        }
        decisionHandler(.cancel)
    }
}

/// Cross-platform SwiftUI wrapper for rendering self-contained `.html` files.
struct RenderedHTMLPreview {
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor fileprivate func update(_ view: HTMLPreviewWebView, _ coordinator: Coordinator) {
        let hash = html.hashValue
        guard coordinator.renderedHash != hash else { return }
        coordinator.renderedHash = hash
        view.render(html: html)
    }

    final class Coordinator {
        var renderedHash: Int?
    }
}

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
extension RenderedHTMLPreview: NSViewRepresentable {
    func makeNSView(context: Context) -> HTMLPreviewWebView { HTMLPreviewWebView.makePreview() }
    func updateNSView(_ view: HTMLPreviewWebView, context: Context) { update(view, context.coordinator) }
}
#elseif canImport(UIKit)
extension RenderedHTMLPreview: UIViewRepresentable {
    func makeUIView(context: Context) -> HTMLPreviewWebView { HTMLPreviewWebView.makePreview() }
    func updateUIView(_ view: HTMLPreviewWebView, context: Context) { update(view, context.coordinator) }
}
#endif
