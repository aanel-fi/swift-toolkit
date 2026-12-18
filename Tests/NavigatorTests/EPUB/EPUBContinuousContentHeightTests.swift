//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import Testing
import UIKit
import WebKit

/// aanel: `readiumContinuous.contentHeight()`, the measure a Rulla (continuous
/// scroll) spread's web view is sized to.
///
/// The web view is as tall as the last measure, so the measure must not be
/// bounded below by the web view's own viewport: if it is, a smaller font
/// keeps the old height and the reader sees blank space below the shortened
/// text. For the same reason `vh` there means the measure, so content sized in
/// `vh` must not feed back into it.
@MainActor
struct EPUBContinuousContentHeightTests {
    private static let width: CGFloat = 400

    private static let paragraph = "<p>Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua.</p>"

    private static func page(style: String, body: String) -> String {
        """
        <!DOCTYPE html>
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>html { font-size: 20px; } body { margin: 0; } \(style)</style>
        </head><body>\(body)</body></html>
        """
    }

    private static let textPage = page(
        style: "body { padding: 0 0 40px 0; }",
        body: String(repeating: paragraph, count: 40)
    )

    @Test func shrinksWhenTheFontGetsSmaller() async throws {
        let webView = try await Self.loadedWebView(Self.textPage)

        let before = try await Self.contentHeight(in: webView)
        // The fork sizes the web view to the measure.
        webView.frame.size.height = before
        webView.layoutIfNeeded()

        _ = try await webView.evaluateJavaScript("document.documentElement.style.fontSize = '16px'; 0")
        let after = try await Self.contentHeight(in: webView)

        #expect(after < before * 0.9)
    }

    @Test func growsWhenTheFontGetsLarger() async throws {
        let webView = try await Self.loadedWebView(Self.textPage)

        let before = try await Self.contentHeight(in: webView)
        webView.frame.size.height = before
        webView.layoutIfNeeded()

        _ = try await webView.evaluateJavaScript("document.documentElement.style.fontSize = '24px'; 0")
        let after = try await Self.contentHeight(in: webView)

        #expect(after > before * 1.1)
    }

    @Test func includesTheBodysBottomPadding() async throws {
        let webView = try await Self.loadedWebView(Self.textPage)

        let height = try await Self.contentHeight(in: webView)
        let lastTextBottom = try await Self.number(
            in: webView,
            "var p = document.body.lastElementChild; p.getBoundingClientRect().bottom + window.scrollY"
        )

        #expect(height >= lastTextBottom + 40)
    }

    @Test func includesTheLastBlocksBottomMargin() async throws {
        let webView = try await Self.loadedWebView(Self.page(
            style: "p { margin: 0; } p:last-child { margin-bottom: 120px; }",
            body: String(repeating: Self.paragraph, count: 10)
        ))

        let height = try await Self.contentHeight(in: webView)
        let lastTextBottom = try await Self.number(
            in: webView,
            "document.body.lastElementChild.getBoundingClientRect().bottom + window.scrollY"
        )

        #expect(height >= lastTextBottom + 120)
    }

    @Test func includesAFloatThatEndsTheChapter() async throws {
        let webView = try await Self.loadedWebView(Self.page(
            style: "#figure { float: left; width: 100px; height: 1500px; }",
            body: Self.paragraph + "<div id=\"figure\"></div>"
        ))

        let height = try await Self.contentHeight(in: webView)
        let floatBottom = try await Self.number(
            in: webView,
            "document.getElementById('figure').getBoundingClientRect().bottom + window.scrollY"
        )

        #expect(height >= floatBottom)
    }

    /// An image capped by ReadiumCSS's `--RS__maxMediaHeight`, with a caption:
    /// sized to its measure again and again, the chapter keeps one height, and
    /// the image is capped at 95% of the scroll viewport.
    @Test func aCappedImageKeepsItsHeightAcrossMeasures() async throws {
        let viewportHeight: CGFloat = 600
        let webView = try await Self.loadedWebView(Self.page(
            style: ":root { --RS__maxMediaHeight: 95vh; } #image { display: block; width: 100px; height: 5000px; max-height: var(--RS__maxMediaHeight); }",
            body: "<div id=\"image\"></div><p>Caption</p>"
        ))

        let heights = try await Self.measureRepeatedly(webView, viewportHeight: viewportHeight)
        let imageHeight = try await Self.number(in: webView, "document.getElementById('image').getBoundingClientRect().height")

        #expect(Set(heights).count == 1)
        #expect(imageHeight == 570)
    }

    /// A page sized in `vh` by the book itself, shorter than the viewport:
    /// the floor keeps it from shrinking at every measure.
    @Test func aVhSizedPageKeepsItsHeightAcrossMeasures() async throws {
        let viewportHeight: CGFloat = 600
        let webView = try await Self.loadedWebView(Self.page(
            style: "#cover { height: 90vh; }",
            body: "<div id=\"cover\"></div>"
        ))

        let heights = try await Self.measureRepeatedly(webView, viewportHeight: viewportHeight)

        #expect(heights == Array(repeating: viewportHeight, count: heights.count))
    }

    @Test func theDocumentHeightIsNeverLessThanTheViewport() {
        #expect(EPUBReflowableSpreadView.aanelContinuousDocumentHeight(measured: 400, viewportHeight: 600) == 600)
        #expect(EPUBReflowableSpreadView.aanelContinuousDocumentHeight(measured: 4000, viewportHeight: 600) == 4000)
        #expect(EPUBReflowableSpreadView.aanelContinuousDocumentHeight(measured: 0, viewportHeight: 0) == 1)
    }

    // MARK: - Helpers

    /// A web view showing `html`, with the continuous script installed. The
    /// script goes in after the navigation finishes: a new web view starts on
    /// `about:blank`, whose `readyState` is already `complete`, and the loaded
    /// page replaces anything installed there.
    private static func loadedWebView(_ html: String) async throws -> WKWebView {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 600))
        webView.scrollView.isScrollEnabled = false
        let loader = NavigationWaiter()
        webView.navigationDelegate = loader
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            loader.continuation = continuation
            webView.loadHTMLString(html, baseURL: nil)
        }
        _ = try await webView.evaluateJavaScript(EPUBReflowableSpreadView.continuousScript + "\n0")
        return webView
    }

    private final class NavigationWaiter: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Error>?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            continuation?.resume()
            continuation = nil
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            continuation?.resume(throwing: error)
            continuation = nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }

    private static func contentHeight(in webView: WKWebView, viewportHeight: CGFloat = 0) async throws -> CGFloat {
        try await number(in: webView, "readiumContinuous.contentHeight(\(Int(viewportHeight)))")
    }

    /// Sizes the web view to its document height five times, as the spread
    /// view does after each layout change, and returns the heights.
    private static func measureRepeatedly(_ webView: WKWebView, viewportHeight: CGFloat) async throws -> [CGFloat] {
        var heights: [CGFloat] = []
        for _ in 0 ..< 5 {
            let height = try await EPUBReflowableSpreadView.aanelContinuousDocumentHeight(
                measured: contentHeight(in: webView, viewportHeight: viewportHeight),
                viewportHeight: viewportHeight
            )
            heights.append(height)
            webView.frame.size.height = height
            webView.layoutIfNeeded()
        }
        return heights
    }

    private static func number(in webView: WKWebView, _ expression: String) async throws -> CGFloat {
        let value = try await webView.evaluateJavaScript(expression)
        let number = try #require(value as? NSNumber)
        return CGFloat(truncating: number)
    }
}
