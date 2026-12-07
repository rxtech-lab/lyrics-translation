import SwiftUI
import WebKit
import cmark_gfm
import cmark_gfm_extensions

enum ModelCardHTML {
    static func document(_ markdown: String) -> String {
        cmark_gfm_core_extensions_ensure_registered()
        // Keep raw HTML for model comparison tables and media. WebKit disables page
        // scripts, and the document policy restricts what the README can load.
        let options = CMARK_OPT_UNSAFE
        let parser = cmark_parser_new(options)
        defer { cmark_parser_free(parser) }
        for name in ["table", "strikethrough", "autolink", "tasklist"] {
            cmark_parser_attach_syntax_extension(parser, cmark_find_syntax_extension(name))
        }
        cmark_parser_feed(parser, markdown, markdown.utf8.count)
        let root = cmark_parser_finish(parser)
        defer { cmark_node_free(root) }
        guard let html = cmark_render_html(root, options, cmark_parser_get_syntax_extensions(parser)) else {
            return "Unable to display this model card."
        }
        defer { free(html) }
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src https: data:; media-src https:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <meta name="referrer" content="no-referrer">
        <style>
        :root { color-scheme: light dark; font: 14px/1.5 -apple-system, sans-serif; overflow: hidden; }
        body { margin: 0; overflow-wrap: anywhere; display: flow-root; }
        body > :first-child { margin-top: 0; }
        body > :last-child { margin-bottom: 0; }
        h1, h2, h3 { line-height: 1.2; }
        a { color: LinkText; }
        img, video, audio { max-width: 100%; }
        video { width: 100%; }
        pre { white-space: pre-wrap; padding: .7em; background: color-mix(in srgb, CanvasText 7%, transparent); }
        table { border-collapse: collapse; max-width: 100%; }
        td, th { padding: .45em; border: 1px solid color-mix(in srgb, CanvasText 20%, transparent); }
        .missing-media { font-size: .85em; color: color-mix(in srgb, CanvasText 72%, Canvas); }
        </style></head><body>\(String(cString: html))</body></html>
        """
    }
}

private final class ModelCardContentView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        // The card's measured height is part of the surrounding form's scroll content.
        nextResponder?.scrollWheel(with: event)
    }
}

struct ModelCardWebView: NSViewRepresentable {
    let markdown: String
    let baseURL: URL
    @Binding var height: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        let controller = config.userContentController
        controller.add(context.coordinator, contentWorld: .defaultClient, name: "cardHeight")
        controller.addUserScript(WKUserScript(source: Self.observeContent, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: .defaultClient))
        let view = ModelCardContentView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        guard markdown != coordinator.markdown || baseURL != coordinator.baseURL else { return }
        coordinator.markdown = markdown
        coordinator.baseURL = baseURL
        coordinator.loadingDocument = true
        view.loadHTMLString(ModelCardHTML.document(markdown), baseURL: baseURL)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "cardHeight", contentWorld: .defaultClient)
    }

    private static let observeContent = """
    function showUnavailable(element) {
        if (!element.matches?.('img,video,audio')) return;
        const label = document.createElement('span');
        label.className = 'missing-media';
        const name = element.getAttribute('alt') || (element.currentSrc || element.src || '').split('/').pop();
        label.textContent = name ? 'Unavailable · ' + name : 'Media unavailable';
        element.replaceWith(label);
    }
    document.addEventListener('error', event => showUnavailable(event.target), true);
    for (const element of document.querySelectorAll('img,video,audio')) {
        if (element.error || (element.complete && !element.naturalWidth)) showUnavailable(element);
    }
    new ResizeObserver(() => {
        window.webkit.messageHandlers.cardHeight.postMessage(Math.ceil(document.body.getBoundingClientRect().height));
    }).observe(document.body);
    """

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var markdown: String?
        var baseURL: URL?
        var loadingDocument = false
        @Binding var height: CGFloat

        init(height: Binding<CGFloat>) { _height = height }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let value = message.body as? Double, value.isFinite else { return }
            height = max(1, value)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if action.navigationType == .linkActivated, ["https", "http", "mailto"].contains(url.scheme?.lowercased()) {
                NSWorkspace.shared.open(url)
            }
            // Only load the locally supplied document inside the sheet.
            if loadingDocument, action.navigationType == .other, action.targetFrame?.isMainFrame == true,
               url == baseURL || url.absoluteString == "about:blank" {
                loadingDocument = false
                return .allow
            }
            return .cancel
        }
    }
}
