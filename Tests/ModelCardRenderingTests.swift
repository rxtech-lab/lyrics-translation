import SwiftUI
import WebKit
import XCTest
@testable import LyricStudio

@MainActor
final class ModelCardRenderingTests: XCTestCase {
    func testModelCardRendersMixedMarkupInWebKit() async throws {
        let markdown = """
        ## Cases
        A **comparison** with inline <sup>1</sup>.

        <table class="center">
          <tr><td>Image</td><td>MuseV</td><td>+MuseTalk</td></tr>
          <tr><td><img src="data:image/gif;base64,R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw=="></td>
          <td><video src=assets/demo.mp4 controls preload="none"></video></td>
          <td><a href="docs/example.md">Example</a></td></tr>
        </table>

        `<td>literal example</td>`

        <script>document.title = 'executed'</script>
        """
        var height: CGFloat = 0
        let baseURL = try XCTUnwrap(URL(string: "https://example.invalid/org/model/resolve/revision/"))
        let card = ModelCardWebView(markdown: markdown, baseURL: baseURL,
                                    height: Binding(get: { height }, set: { height = $0 }))
        let host = NSHostingView(rootView: card.frame(width: 540, height: 400))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while height == 0, clock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(height, 100)
        let webView = try XCTUnwrap(descendantWebView(host))
        let result = try await webView.callAsyncJavaScript("""
            return [
                document.querySelector('h2')?.textContent,
                document.querySelector('strong')?.textContent,
                document.querySelector('sup')?.textContent,
                document.querySelector('table')?.rows[0].cells.length.toString(),
                document.querySelector('td img')?.tagName,
                document.querySelector('video[controls]')?.src,
                document.querySelector('td a')?.href,
                document.querySelector('code')?.textContent,
                document.title
            ]
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(result as? [String], [
            "Cases", "comparison", "1", "3", "IMG", baseURL.appending(path: "assets/demo.mp4").absoluteString,
            baseURL.appending(path: "docs/example.md").absoluteString, "<td>literal example</td>", ""
        ])
    }

    private func descendantWebView(_ view: NSView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        return view.subviews.lazy.compactMap { self.descendantWebView($0) }.first
    }
}
