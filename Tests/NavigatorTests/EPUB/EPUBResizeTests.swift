//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import Testing
import UIKit
import WebKit

/// aanel: the text at the top of the screen stays on screen when the text
/// re-wraps, because the navigator's size or the font size changed, and it does
/// not drift however many times that happens.
@MainActor
@Suite(.serialized)
struct EPUBResizeTests {
    private static let portrait = CGSize(width: 820, height: 1180)
    private static let landscape = CGSize(width: 1180, height: 820)
    private static let small = CGSize(width: 430, height: 850)
    private static let half = CGSize(width: 600, height: 1180)

    /// `share` is the depth in the chapter; the last chapter covers the end of
    /// the book, where the surface cannot scroll further.
    @Test(arguments: [
        (scroll: true, rtl: false, chapter: 1, share: 0.3),
        (scroll: true, rtl: false, chapter: 1, share: 0.93),
        (scroll: true, rtl: false, chapter: 2, share: 0.8),
        (scroll: true, rtl: true, chapter: 1, share: 0.6),
        (scroll: false, rtl: false, chapter: 1, share: 0.6),
        (scroll: false, rtl: false, chapter: 1, share: 0.95),
        (scroll: false, rtl: true, chapter: 1, share: 0.6),
    ])
    func keepsTheTopLineAcrossWindowSizes(scroll: Bool, rtl: Bool, chapter: Int, share: Double) async throws {
        let reader = try await Reader(scroll: scroll, rtl: rtl, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: chapter, share: share)
        let start = try #require(try await reader.visibleWords().first)

        for size in [Self.small, Self.portrait, Self.half, Self.small, Self.landscape, Self.portrait] {
            reader.resize(to: size)
            try await reader.settle()
            let words = try await reader.visibleWords()
            #expect(words.contains(start), "\(start) at \(size), on screen \(words.first ?? "-")...\(words.last ?? "-")")
        }
        #expect(try await reader.visibleWords().first == start)
    }

    @Test(arguments: [true, false])
    func keepsTheTopLineAcrossFontSizes(scroll: Bool) async throws {
        let reader = try await Reader(scroll: scroll, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0.6)
        let start = try #require(try await reader.visibleWords().first)

        for fontSize in [1.5, 1.0, 0.7, 1.75, 1.0] {
            reader.setFontSize(fontSize)
            try await reader.settle()
            let words = try await reader.visibleWords()
            #expect(words.contains(start), "\(start) at \(fontSize), on screen \(words.first ?? "-")...\(words.last ?? "-")")
        }
        #expect(try await reader.visibleWords().first == start)
    }

    /// WebKit can report offset 0 for a frame after a resize, though the page was
    /// put back. The script does what was recorded in the app.
    @Test(arguments: [false, true])
    func keepsThePageWhenAnOutdatedOffsetIsReported(readerTurnsAfterwards: Bool) async throws {
        let reader = try await Reader(scroll: false, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0.3)
        let start = try #require(try await reader.visibleWords().first)
        await reader.runInPage("""
        window.addEventListener("resize", () => setTimeout(() => {
          const x = window.scrollX;
          window.scrollTo(0, 0);
          setTimeout(() => window.scrollTo(x, 0), 50);
        }, 50), { once: true });
        """)

        reader.resize(to: Self.small)
        try await reader.settle()
        // The page has to start with other text, or losing the place cannot show.
        let small = try await reader.visibleWords()
        #expect(small.first != start)
        #expect(small.contains(start))

        if readerTurnsAfterwards {
            // A scroll the page is not told about, as a finger's.
            await reader.runInPage("window.scrollBy(window.innerWidth, 0);")
            try await reader.settle()
            try await Task.sleep(nanoseconds: 600_000_000)
            let turned = try #require(try await reader.visibleWords().first)
            #expect(!small.contains(turned))
            reader.resize(to: Self.portrait)
            try await reader.settle()
            #expect(try await reader.visibleWords().contains(turned))
        } else {
            reader.resize(to: Self.portrait)
            try await reader.settle()
            #expect(try await reader.visibleWords().first == start)
        }
    }

    /// A finger turns the page right after a resize, and the window or the text
    /// changes again at once, as in the middle of a window drag.
    @Test func keepsAPageTurnedBetweenTwoSizeChanges() async throws {
        let reader = try await Reader(scroll: false, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0.3)
        await reader.runInPage("""
        window.addEventListener("resize", () => setTimeout(() => {
          window.dispatchEvent(new Event("touchmove"));
          window.scrollBy(window.innerWidth, 0);
          setTimeout(() => {
            window.turnedTo = [...document.querySelectorAll("span")].find((word) => {
              const { left } = word.getClientRects()[0];
              return left >= 0 && left < window.innerWidth;
            }).id;
            setFontSize();
          }, 100);
        }, 100), { once: true });
        """)

        reader.resize(to: Self.small)
        try await Task.sleep(nanoseconds: 700_000_000)
        try await reader.settle()
        let turnedTo = try #require(await reader.runInPage("return window.turnedTo;") as? String)
        #expect(try await reader.visibleWords().contains("1:" + turnedTo.dropFirst()))
    }

    /// Smaller text takes the chapter's last page away, and WebKit can then report
    /// the old offset, now past the end, after the page was put back. The test
    /// scrolls there itself, because WebKit does not do it every time.
    @Test func keepsTheLastPageWhenAnOffsetPastTheEndIsReported() async throws {
        let reader = try await Reader(scroll: false, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0.9)
        let start = try #require(try await reader.visibleWords().first)

        reader.setFontSize(0.9)
        try await reader.settle()
        // The page has to start with other text, or losing the place cannot show.
        #expect(try await reader.visibleWords().first != start)
        #expect(try await reader.scrollPastTheEndAndBack())

        reader.setFontSize(1)
        try await reader.settle()
        #expect(try await reader.visibleWords().first == start)
    }

    /// An app that fades the top of the surface names where the text can first be
    /// read. The line there stays readable, whichever way the text re-wraps.
    @Test(arguments: [0.3, 0.6], [EPUBResizeTests.portrait, EPUBResizeTests.small])
    func keepsTheFirstReadableLine(share: Double, size: CGSize) async throws {
        let top = 0.12
        let reader = try await Reader(scroll: true, size: size, readingTop: top)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: share)
        let start = try #require(try await reader.visibleWords(below: top).first)

        for next in [Self.small, Self.portrait, Self.landscape, Self.half, size] {
            reader.resize(to: next)
            try await reader.settle()
            #expect(try await reader.visibleWords(below: top - 0.005).contains(start), "\(start) at \(next)")
        }
        for fontSize in [0.7, 1.75, 1.0] {
            reader.setFontSize(fontSize)
            try await reader.settle()
            #expect(try await reader.visibleWords(below: top - 0.005).contains(start), "\(start) at \(fontSize)")
        }
        #expect(try await reader.visibleWords(below: top - 0.005).first == start)
    }

    /// A move made while the page has not seen its new layout yet, or that is
    /// still animated when the new layout comes, is not undone by it.
    @Test(arguments: [
        "setFontSize(); readium.scrollToId('w1900', false);",
        "readium.scrollToId('w1900', true); setTimeout(setFontSize, 60);",
        "setFontSize(); readium.scrollToId('w1900', true);",
        "readium.scrollToId('w1900', true); setTimeout(function () { setFontSize(); for (var t = Date.now(); Date.now() - t < 1500;) {} }, 60);",
    ])
    func keepsAJumpMadeDuringARewrap(script: String) async throws {
        let reader = try await Reader(scroll: false, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0.2)

        await reader.runInPage(script)
        try await reader.settle()

        #expect(try await reader.visibleWords().contains("1:1900"))
    }

    /// As above for a page turn: the reader is on the page after the one that
    /// holds the old page's first word in the new layout.
    @Test(arguments: [
        "setFontSize(); readium.turnPage(window.innerWidth, false);",
        "readium.turnPage(window.innerWidth, true); setTimeout(setFontSize, 60);",
        "setFontSize(); readium.turnPage(window.innerWidth, true);",
    ])
    func keepsAPageTurnMadeDuringARewrap(script: String) async throws {
        let reader = try await Reader(scroll: false, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0.6)
        let number = { (word: String) in Int(word.split(separator: ":")[1]) ?? 0 }
        let before = try await number(#require(reader.visibleWords().first))

        await reader.runInPage(script)
        try await reader.settle()

        let after = try await number(#require(reader.visibleWords().first))
        #expect(after > before)

        // One page only: the page before holds the old page's first word.
        await reader.runInPage("readium.turnPage(-window.innerWidth, false);")
        try await reader.settle()
        #expect(try await reader.visibleWords().contains("1:\(before)"))
    }

    /// Read-along follows the narration with jumps to text that is often on the
    /// page already. Such a jump moves nothing, so it does not change the place.
    @Test(arguments: [0.3, 0.45, 0.6, 0.75])
    func keepsThePlaceAcrossAJumpWithinThePage(share: Double) async throws {
        let reader = try await Reader(scroll: false, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: share)
        let start = try #require(try await reader.visibleWords().first)

        reader.resize(to: Self.small)
        try await reader.settle()
        let last = try #require(try await reader.visibleWords().last).split(separator: ":")[1]
        await reader.runInPage("readium.scrollToId('w\(last)', true);")
        try await reader.settle()
        reader.resize(to: Self.portrait)
        try await reader.settle()

        #expect(try await reader.visibleWords().first == start)
    }

    /// A follow can come between a page's landing and its capture. The page before
    /// is then not the place that it keeps.
    @Test func followsAJumpWithinAPageThatHasJustLanded() async throws {
        let reader = try await Reader(scroll: false, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0.5)

        let word = await reader.runInPage("""
        window.scrollBy(window.innerWidth, 0);
        var words = Array.from(document.querySelectorAll("span[id^=w]")).filter(function (word) {
          var left = word.getBoundingClientRect().left;
          return left >= 0 && left < window.innerWidth;
        });
        var last = words[words.length - 1].id;
        readium.scrollToId(last, true);
        setFontSize();
        return last.slice(1);
        """) as? String
        try await reader.settle()

        #expect(try await reader.visibleWords().contains("1:\(#require(word))"))
    }

    /// A page of a wide image has no text to hold. The turn is still one page, from
    /// the page at the same share of the chapter.
    @Test(arguments: [1, -1], [true, false])
    func turnsOnePageWithoutTextToHold(direction: Int, resizing: Bool) async throws {
        let reader = try await Reader(scroll: false, size: Self.small)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0.5)

        // Text that cannot be hit is not found as the page's start. Animations do
        // not run in the test host, so the script moves the page part of the way.
        await reader.runInPage("""
        document.caretRangeFromPoint = function () { return null; };
        window.scrollBy(window.innerWidth, 0);
        """)
        try await reader.settle()
        await reader.runInPage("""
        window.fromShare = window.scrollX / document.scrollingElement.scrollWidth;
        readium.turnPage(\(direction) * window.innerWidth, true);
        window.scrollBy(\(direction) * 0.7 * window.innerWidth, 0);
        \(resizing ? "" : "setFontSize();")
        """)
        if resizing {
            reader.resize(to: Self.portrait)
        }
        try await reader.settle()

        let turned = await reader.runInPage("""
        var from = Math.round(window.fromShare * document.scrollingElement.scrollWidth / window.innerWidth);
        return Math.round(window.scrollX / window.innerWidth) - from;
        """) as? Int
        #expect(turned == direction)
    }

    /// In right-to-left text the bounding box of a paragraph that runs over
    /// several pages starts on the last of them.
    @Test func jumpsToTheFirstPageOfARightToLeftParagraph() async throws {
        let reader = try await Reader(scroll: false, rtl: true, size: Self.small)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0)

        await reader.runInPage("""
        var p = Array.from(document.querySelectorAll("p")).find(function (p) {
          return p.children.length === 100 && p.getBoundingClientRect().width > window.innerWidth;
        });
        window.firstWord = p.children[0].id;
        p.id = "long";
        readium.scrollToId("long", false);
        """)
        try await reader.settle()

        let word = await reader.runInPage("return window.firstWord.slice(1);") as? String
        #expect(try await reader.visibleWords().contains("1:\(#require(word))"))
    }

    /// A place the reader moves to after a size change is the one that is kept
    /// from then on.
    @Test(arguments: [true, false])
    func followsTheReaderAfterASizeChange(scroll: Bool) async throws {
        let reader = try await Reader(scroll: scroll, size: Self.portrait)
        defer { reader.close() }
        try await reader.move(chapter: 1, share: 0.3)
        let before = try #require(try await reader.visibleWords().first)
        reader.resize(to: Self.small)
        try await reader.settle()

        #expect(await reader.navigator.goForward(options: .init(animated: false)))
        try await reader.settle()
        let moved = try #require(try await reader.visibleWords().first)
        #expect(moved != before)

        for size in [Self.portrait, Self.small] {
            reader.resize(to: size)
            try await reader.settle()
            #expect(try await reader.visibleWords().contains(moved))
        }
    }
}

@MainActor
private final class Reader {
    let navigator: EPUBNavigatorViewController
    let window: UIWindow
    private let scroll: Bool

    /// Opens a book of three chapters. In each, short lines come first and long
    /// paragraphs after them, so a width change does not lengthen it evenly.
    init(scroll: Bool, rtl: Bool = false, size: CGSize, readingTop: CGFloat = 0) async throws {
        self.scroll = scroll
        func chapter(_ index: Int) -> String {
            var word = 0
            func words(_ count: Int) -> String {
                (0 ..< count).map { _ in
                    word += 1
                    return "<span id=\"w\(word)\">sana\(word)</span>"
                }.joined(separator: " ")
            }
            let short = (0 ..< 60).map { _ in "<p>\(words(2))</p>" }.joined()
            let long = (0 ..< 20).map { _ in "<p>\(words(100))</p>" }.joined()
            return "<html xmlns=\"http://www.w3.org/1999/xhtml\"\(rtl ? " dir=\"rtl\" lang=\"ar\"" : "")><head><title>\(index)</title></head><body>\(short)\(long)</body></html>"
        }
        let hrefs = (0 ..< 3).map { AnyURL(string: "chapter\($0).xhtml")! }
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Resize", languages: [rtl ? "ar" : "fi"], readingProgression: rtl ? .rtl : .ltr),
                readingOrder: hrefs.map { Link(href: $0.string, mediaType: .xhtml) }
            ),
            container: CompositeContainer(hrefs.enumerated().map { index, href in
                SingleResourceContainer(resource: DataResource(string: chapter(index)), at: href)
            })
        )
        navigator = try EPUBNavigatorViewController(
            publication: publication,
            initialLocation: nil,
            config: .init(preferences: .init(scroll: scroll), aanelContinuousReadingTop: readingTop)
        )
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = navigator
        window.makeKeyAndVisible()
        try await settle()
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    func resize(to size: CGSize) {
        window.frame = CGRect(origin: .zero, size: size)
        window.layoutIfNeeded()
    }

    func setFontSize(_ fontSize: Double) {
        navigator.submitPreferences(.init(fontSize: fontSize, scroll: scroll))
    }

    /// Runs a script in the current page; its `setFontSize()` re-wraps the text.
    @discardableResult
    func runInPage(_ script: String) async -> Any? {
        try? await navigator.evaluateJavaScript("""
        (function () {
          function setFontSize() { readium.setCSSProperties({ "--USER__fontSize": "150%" }); }
          \(script)
        })();
        """).get()
    }

    /// Whether the page reported an offset past its last page meanwhile.
    func scrollPastTheEndAndBack() async throws -> Bool {
        let scrollView = try #require(views(of: WKWebView.self).first {
            window.bounds.contains(CGPoint(x: origin($0).x + 1, y: origin($0).y + 1))
        }).scrollView
        let offset = scrollView.contentOffset
        scrollView.contentOffset.x = scrollView.contentSize.width
        try await Task.sleep(nanoseconds: 300_000_000)
        let isPast = await runInPage("return window.scrollX >= document.scrollingElement.scrollWidth;") as? Bool
        scrollView.contentOffset = offset
        try await settle()
        return isPast == true
    }

    /// Moves to `share` of a chapter: Sivut by a jump, Rulla by moving the
    /// scroll surface itself, as a finger does.
    func move(chapter: Int, share: Double) async throws {
        let locator = Locator(
            href: AnyURL(string: "chapter\(chapter).xhtml")!, mediaType: .xhtml,
            locations: .init(progression: scroll ? 0 : share)
        )
        _ = await navigator.go(to: locator, options: .init(animated: false))
        try await settle()
        guard scroll else { return }

        let surface = try #require(views(of: UIScrollView.self).first)
        let page = try #require(views(of: WKWebView.self).compactMap(\.superview).first {
            abs($0.frame.minY - surface.contentOffset.y) < 2
        })
        surface.contentOffset.y = page.frame.minY + page.frame.height * share
        try await settle()
    }

    /// Waits until the words on screen have stayed the same for 0.8 seconds. The
    /// limit is long because the first web view of a run can start slowly on CI.
    func settle() async throws {
        var previous: [String] = []
        var stable = 0
        for _ in 0 ..< 600 {
            try await Task.sleep(nanoseconds: 100_000_000)
            let current = try await visibleWords()
            stable = (!current.isEmpty && current == previous) ? stable + 1 : 0
            previous = current
            if stable >= 8 { return }
        }
        throw Failure.timeout
    }

    /// The words that are whole on the screen, in reading order, as
    /// `chapter:number`. `top` leaves out a share of the screen's height.
    func visibleWords(below top: CGFloat = 0) async throws -> [String] {
        var words: [String] = []
        var screen = navigator.view.bounds
        screen.origin.y += screen.height * top
        screen.size.height *= 1 - top
        for webView in views(of: WKWebView.self).sorted(by: { origin($0).y < origin($1).y }) {
            let rect = webView.convert(screen, from: navigator.view).intersection(webView.bounds)
            guard !rect.isNull, rect.width > 1, rect.height > 1 else { continue }
            let script = """
            (function () {
              var ids = [];
              var spans = document.querySelectorAll('span[id^=w]');
              for (var i = 0; i < spans.length; i++) {
                var r = spans[i].getBoundingClientRect();
                if (r.left >= \(rect.minX - 1) && r.right <= \(rect.maxX + 1) && r.top >= \(rect.minY - 1) && r.bottom <= \(rect.maxY + 1)) { ids.push(spans[i].id.slice(1)); }
              }
              return ids.map(function (id) { return document.title + ':' + id; });
            })()
            """
            await words += (try? webView.evaluateJavaScript(script) as? [String]) ?? []
        }
        return words
    }

    private func origin(_ view: UIView) -> CGPoint {
        view.convert(CGPoint.zero, to: navigator.view)
    }

    private func views<T: UIView>(of type: T.Type) -> [T] {
        func find(_ view: UIView) -> [T] {
            ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap(find)
        }
        return find(navigator.view)
    }

    private enum Failure: Error { case timeout }
}
