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
/// bounded below by the viewport: if it is, a smaller font keeps the old
/// height and the reader sees blank space below the shortened text.
@MainActor
struct EPUBContinuousContentHeightTests {
    private static let width: CGFloat = 400

    private static let html: String = {
        let paragraph = "<p>Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua.</p>"
        return """
        <!DOCTYPE html>
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>html { font-size: 20px; } body { margin: 0; padding: 0 0 40px 0; }</style>
        </head><body>\(String(repeating: paragraph, count: 40))</body></html>
        """
    }()

    @Test func shrinksWhenTheFontGetsSmaller() async throws {
        let webView = try await Self.loadedWebView()

        let before = try await Self.contentHeight(in: webView)
        // The fork sizes the web view to the measure.
        webView.frame.size.height = before
        webView.layoutIfNeeded()

        _ = try await webView.evaluateJavaScript("document.documentElement.style.fontSize = '16px'; 0")
        let after = try await Self.contentHeight(in: webView)

        #expect(after < before * 0.9)
    }

    @Test func growsWhenTheFontGetsLarger() async throws {
        let webView = try await Self.loadedWebView()

        let before = try await Self.contentHeight(in: webView)
        webView.frame.size.height = before
        webView.layoutIfNeeded()

        _ = try await webView.evaluateJavaScript("document.documentElement.style.fontSize = '24px'; 0")
        let after = try await Self.contentHeight(in: webView)

        #expect(after > before * 1.1)
    }

    @Test func includesTheBodysBottomPadding() async throws {
        let webView = try await Self.loadedWebView()

        let height = try await Self.contentHeight(in: webView)
        let lastTextBottom = try await Self.number(
            in: webView,
            "var p = document.body.lastElementChild; p.getBoundingClientRect().bottom + window.scrollY"
        )

        #expect(height >= lastTextBottom + 40)
    }

    // MARK: - Helpers

    /// A web view showing `html`, with the continuous script installed. The
    /// script goes in after the navigation finishes: a new web view starts on
    /// `about:blank`, whose `readyState` is already `complete`, and the loaded
    /// page replaces anything installed there.
    private static func loadedWebView() async throws -> WKWebView {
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

    private static func contentHeight(in webView: WKWebView) async throws -> CGFloat {
        try await number(in: webView, "readiumContinuous.contentHeight()")
    }

    private static func number(in webView: WKWebView, _ expression: String) async throws -> CGFloat {
        let value = try await webView.evaluateJavaScript(expression)
        let number = try #require(value as? NSNumber)
        return CGFloat(truncating: number)
    }
}
