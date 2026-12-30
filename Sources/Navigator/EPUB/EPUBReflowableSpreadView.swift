//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumInternal
import ReadiumShared
import UIKit
import WebKit

/// A view rendering a spread of resources with a reflowable layout.
final class EPUBReflowableSpreadView: EPUBSpreadView {
    private var topConstraint: NSLayoutConstraint!
    private var bottomConstraint: NSLayoutConstraint!
    private var webViewHeightConstraint: NSLayoutConstraint!
    private var contentInsets: UIEdgeInsets = .zero
    private var measuredDocumentHeight: CGFloat?
    private var documentHeightTask: Task<Void, Never>?

    private static let reflowableScript = loadScript(named: "readium-reflowable")
    static let continuousScript = """
    (function () {
      if (window.readiumContinuous) {
        return;
      }

      function escapeCssIdentifier(value) {
        if (window.CSS && typeof window.CSS.escape === "function") {
          return window.CSS.escape(value);
        }
        return String(value).replace(/([^a-zA-Z0-9_-])/g, "\\\\$1");
      }

      function cssSelectorForElement(element) {
        if (!element || element.nodeType !== Node.ELEMENT_NODE) {
          return "body";
        }

        if (element.id) {
          return "#" + escapeCssIdentifier(element.id);
        }

        var segments = [];
        var current = element;
        while (current && current.nodeType === Node.ELEMENT_NODE && current !== document.documentElement) {
          var selector = current.nodeName.toLowerCase();
          if (current.id) {
            selector += "#" + escapeCssIdentifier(current.id);
            segments.unshift(selector);
            break;
          }

          var position = 1;
          var sibling = current.previousElementSibling;
          while (sibling) {
            if (sibling.nodeName === current.nodeName) {
              position += 1;
            }
            sibling = sibling.previousElementSibling;
          }

          selector += ":nth-of-type(" + position + ")";
          segments.unshift(selector);
          current = current.parentElement;
        }

        if (segments.length === 0) {
          return "body";
        }
        return segments.join(" > ");
      }

      function makeRectJSON(rect) {
        return {
          x: rect.x,
          y: rect.y,
          width: rect.width,
          height: rect.height,
          top: rect.top,
          right: rect.right,
          bottom: rect.bottom,
          left: rect.left,
        };
      }

      function rangeForTextNormalized(searchRoot, target, before, after, nearY) {
        var walker = document.createTreeWalker(searchRoot, NodeFilter.SHOW_TEXT, null);
        var nodes = [];
        var total = 0;
        var node;
        while ((node = walker.nextNode())) {
          var raw = node.textContent || "";
          if (!raw) { continue; }
          nodes.push({ node: node, start: total, raw: raw });
          total += raw.length;
        }
        if (nodes.length === 0) { return null; }
        var full = "";
        for (var i = 0; i < nodes.length; i += 1) { full += nodes[i].raw; }
        var norm = "";
        var map = [];
        var lastSpace = true;
        for (var j = 0; j < full.length; j += 1) {
          var ch = full[j];
          if (ch === "\\u00AD") { continue; }
          if (/[\\u2010-\\u2015\\u2212]/.test(ch)) { ch = "-"; }
          if (/\\s/.test(ch)) {
            if (lastSpace) { continue; }
            norm += " ";
            map.push(j);
            lastSpace = true;
          } else {
            norm += ch;
            map.push(j);
            lastSpace = false;
          }
        }
        function normStr(s) {
          return String(s || "")
            .replace(/\\u00AD/g, "")
            .replace(/[\\u2010-\\u2015\\u2212]/g, "-")
            .replace(/\\s+/g, " ")
            .trim();
        }
        var h = normStr(target);
        if (!h) { return null; }
        var b = normStr(before);
        var a = normStr(after);
        function occTop(occIdx) {
          var rawIdx = map[occIdx];
          for (var q = 0; q < nodes.length; q += 1) {
            if (rawIdx < nodes[q].start + nodes[q].raw.length) {
              var rr = document.createRange();
              rr.selectNodeContents(nodes[q].node);
              var rect = rectFromRange(rr);
              var body = (document.body || document.documentElement).getBoundingClientRect();
              return rect ? rect.top - body.top : 0;
            }
          }
          return 0;
        }
        var useNear = typeof nearY === "number";
        var best = -1;
        var bestScore = -1;
        var bestDist = Infinity;
        var idx = norm.indexOf(h);
        while (idx >= 0) {
          var score = 0;
          if (b && norm.slice(Math.max(0, idx - b.length - 2), idx).indexOf(b) >= 0) { score += 1; }
          if (a && norm.slice(idx + h.length, idx + h.length + a.length + 2).indexOf(a) >= 0) { score += 1; }
          var dist = useNear ? Math.abs(occTop(idx) - nearY) : 0;
          if (score > bestScore || (score === bestScore && useNear && dist < bestDist)) {
            bestScore = score;
            bestDist = dist;
            best = idx;
          }
          idx = norm.indexOf(h, idx + 1);
        }
        if (best < 0) { return null; }
        var rawStart = map[best];
        var rawEnd = map[best + h.length - 1] + 1;
        function locate(rawIndex) {
          for (var n = 0; n < nodes.length; n += 1) {
            var entry = nodes[n];
            if (rawIndex < entry.start + entry.raw.length) {
              return { node: entry.node, offset: rawIndex - entry.start };
            }
          }
          var last = nodes[nodes.length - 1];
          return { node: last.node, offset: last.raw.length };
        }
        var startPos = locate(rawStart);
        var endPos = locate(rawEnd - 1);
        var range = document.createRange();
        range.setStart(startPos.node, startPos.offset);
        range.setEnd(endPos.node, endPos.offset + 1);
        return range;
      }

      function rangeForText(root, highlight, before, after, nearY) {
        var target = String(highlight || "").trim();
        if (!target) {
          return null;
        }

        var searchRoot = root || document.body;
        var walker = document.createTreeWalker(searchRoot, NodeFilter.SHOW_TEXT, {
          acceptNode: function (node) {
            return node.textContent && node.textContent.trim()
              ? NodeFilter.FILTER_ACCEPT
              : NodeFilter.FILTER_REJECT;
          },
        });

        var matches = [];
        var node;
        while ((node = walker.nextNode())) {
          var text = node.textContent || "";
          var index = text.indexOf(target);
          while (index >= 0) {
            matches.push({ node: node, index: index, text: text });
            index = text.indexOf(target, index + 1);
          }
        }

        if (matches.length === 0) {
          // aanel: exact per-node match failed (footnote superscripts,
          // typographic spaces, soft hyphens split or alter the text
          // nodes) — fall back to a normalized cross-node search so the
          // follow resolves everything the decoration engine can.
          return rangeForTextNormalized(searchRoot, target, before, after, nearY);
        }

        function score(match) {
          var points = 0;
          if (before && match.text.slice(Math.max(0, match.index - before.length), match.index).indexOf(before) >= 0) {
            points += 1;
          }
          if (after && match.text.slice(match.index + target.length, match.index + target.length + after.length).indexOf(after) >= 0) {
            points += 1;
          }
          return points;
        }

        // aanel: repeated phrases used to resolve to the FIRST occurrence
        // in the document on score ties, teleporting follows to identical
        // sentences pages away. With a nearY hint (the current reading
        // position), equal-scoring candidates prefer the nearest one.
        var docTop = documentTopOffset();
        function matchTop(m) {
          var r = document.createRange();
          r.setStart(m.node, m.index);
          r.setEnd(m.node, Math.min(m.index + target.length, (m.node.textContent || "").length));
          var rect = rectFromRange(r);
          return rect ? rect.top - docTop : 0;
        }
        var useNear = typeof nearY === "number" && matches.length > 1;
        var best = matches[0];
        var bestScore = score(best);
        var bestDist = useNear ? Math.abs(matchTop(best) - nearY) : 0;
        for (var i = 1; i < matches.length; i += 1) {
          var candidateScore = score(matches[i]);
          if (candidateScore < bestScore) { continue; }
          var dist = useNear ? Math.abs(matchTop(matches[i]) - nearY) : 0;
          if (candidateScore > bestScore || (useNear && dist < bestDist)) {
            best = matches[i];
            bestScore = candidateScore;
            bestDist = dist;
          }
        }

        var range = document.createRange();
        range.setStart(best.node, best.index);
        range.setEnd(best.node, best.index + target.length);
        return range;
      }

      function rectFromRange(range) {
        if (!range) {
          return null;
        }

        // aanel: the union box, not getClientRects()[0] — the first-line
        // fragment reports ~one line of height, which collapsed the
        // sentence-mass centring for multi-line sentences (top is the
        // same in both).
        return range.getBoundingClientRect();
      }

      function rectFromNode(node) {
        if (!node) {
          return null;
        }

        if (node.nodeType === Node.TEXT_NODE) {
          var textRange = document.createRange();
          textRange.selectNodeContents(node);
          return rectFromRange(textRange);
        }

        if (node.nodeType !== Node.ELEMENT_NODE) {
          return null;
        }

        var rects = node.getClientRects();
        if (rects && rects.length > 0) {
          return rects[0];
        }

        for (var i = 0; i < node.childNodes.length; i += 1) {
          var childRect = rectFromNode(node.childNodes[i]);
          if (childRect) {
            return childRect;
          }
        }

        return node.getBoundingClientRect();
      }

      function fragmentCandidates(fragment) {
        var value = String(fragment || "").trim();
        if (!value) {
          return [];
        }

        if (value.charAt(0) === "#") {
          value = value.slice(1);
        }

        var candidates = [value];
        try {
          var decoded = decodeURIComponent(value);
          if (decoded && candidates.indexOf(decoded) < 0) {
            candidates.push(decoded);
          }
        } catch (_) {}

        return candidates;
      }

      function elementFromFragment(fragment) {
        var candidates = fragmentCandidates(fragment);

        for (var i = 0; i < candidates.length; i += 1) {
          var element = document.getElementById(candidates[i]);
          if (element) {
            return element;
          }
        }

        for (var j = 0; j < candidates.length; j += 1) {
          var namedElements = document.getElementsByName(candidates[j]);
          for (var k = 0; k < namedElements.length; k += 1) {
            return namedElements[k];
          }
        }

        return null;
      }

      function findHeadingByTitle(title) {
        var target = String(title || "").trim();
        if (!target) {
          return null;
        }

        var headings = document.querySelectorAll("h1, h2, h3, h4, h5, h6");
        for (var i = 0; i < headings.length; i += 1) {
          var text = String(headings[i].textContent || "").trim();
          if (text === target) {
            return headings[i];
          }
        }

        for (var j = 0; j < headings.length; j += 1) {
          var partial = String(headings[j].textContent || "").trim();
          if (partial && partial.indexOf(target) >= 0) {
            return headings[j];
          }
        }

        return null;
      }

      function rectFromLocator(locator, nearY) {
        try {
          var locations = locator && locator.locations ? locator.locations : {};
          var text = locator && locator.text ? locator.text : {};
          var root = document.body;
          var element = null;

          if (locations.cssSelector) {
            element = document.querySelector(locations.cssSelector);
            if (element) {
              root = element;
            }
          }

          if (!element && Array.isArray(locations.fragments)) {
            for (var i = 0; i < locations.fragments.length; i += 1) {
              element = elementFromFragment(locations.fragments[i]);
              if (element) {
                break;
              }
            }
          }

          if (element) {
            return rectFromNode(element);
          }

          if (text && text.highlight) {
            var aanelTextRect = rectFromRange(
              rangeForText(root, text.highlight, text.before, text.after, nearY));
            if (aanelTextRect) {
              return aanelTextRect;
            }
          }

          // aanel: a TOC title is a LAST resort, and only for a locator that
          // carries no geometry of its own.
          //
          // `EPUBViewportAndLocationCalculator` stamps the resource's
          // table-of-contents title onto EVERY location the surface reports, so
          // a SAVED READING POSITION carries one. With this branch ahead of the
          // geometry, `findHeadingByTitle` matched the chapter heading and every
          // restore resolved to the top of the chapter, discarding the
          // `progression` the locator does carry — measured 2026-08-28 as a
          // reopen landing a full page (or more) back, scaling with how deep the
          // position was. `findHeadingByTitle` also falls back to a SUBSTRING
          // match, so it rarely fails to find something.
          //
          // The gate names what the branch was FOR — a locator with a title and
          // no geometry — rather than what this app sends. Worth being exact,
          // because the app's own TOC targets carry NO title and
          // `progression: 0` (`ReaderSheetView.tocLocator`), so this branch was
          // already unreachable for a TOC tap before the gate and stays so
          // after it. The gate changes behaviour only for saved reading
          // positions, which is the whole of the fix; it is written this way so
          // an upstream consumer whose TOC targets DO carry a title keeps the
          // behaviour the branch was added for.
          if (locator && locator.title && locations.progression == null) {
            element = findHeadingByTitle(locator.title);
            if (element) {
              return rectFromNode(element);
            }
          }
        } catch (_) {}

        return null;
      }

      function documentTopOffset() {
        var root = document.body || document.documentElement;
        if (!root) {
          return 0;
        }
        return root.getBoundingClientRect().top;
      }

      function shouldIgnoreElement(element) {
        var style = getComputedStyle(element);
        if (!style) {
          return false;
        }

        if (style.getPropertyValue("display") !== "block") {
          return true;
        }
        return style.getPropertyValue("opacity") === "0";
      }

      function isElementVisibleInRect(element, rect) {
        if (element === document.body || element === document.documentElement) {
          return true;
        }

        var elementRect = element.getBoundingClientRect();
        return (
          elementRect.bottom > rect.top &&
          elementRect.top < rect.bottom &&
          elementRect.right > rect.left &&
          elementRect.left < rect.right
        );
      }

      function findElementInRect(rootElement, rect) {
        for (var i = 0; i < rootElement.children.length; i += 1) {
          var child = rootElement.children[i];
          if (!shouldIgnoreElement(child) && isElementVisibleInRect(child, rect)) {
            return findElementInRect(child, rect);
          }
        }
        return rootElement;
      }

      // aanel: the height of the content, measured as the root element's own
      // box. The web view is sized to this value, so a measure bounded below by
      // the viewport (`scrollHeight` of the root) can only grow: a smaller font
      // would leave the frame at its old height with blank space under the
      // text. The root's box does not reach past floats or the last block's
      // bottom margin, so a clearing table box is added after the body: a
      // table never lets a margin collapse through it.
      //
      // `vh` in this web view is the measure itself, so ReadiumCSS's media cap
      // (`--RS__maxMediaHeight: 95vh`) is restated in pixels of the scroll
      // viewport the reader sees; otherwise an image would grow or shrink with
      // every measure.
      var contentStyleId = "readium-continuous-content";

      function updateContentStyle(viewportHeight) {
        var style = document.getElementById(contentStyleId);
        if (!style) {
          style = document.createElement("style");
          style.id = contentStyleId;
          (document.head || document.documentElement).appendChild(style);
        }
        var css =
          ':root::after { content: "" !important; display: table !important; clear: both !important; }';
        if (viewportHeight > 0) {
          css += " :root { --RS__maxMediaHeight: " + Math.floor(viewportHeight * 0.95) + "px !important; }";
        }
        if (style.textContent !== css) {
          style.textContent = css;
        }
      }

      function contentHeight(viewportHeight) {
        var root = document.documentElement;
        if (!root || !document.body) {
          return 0;
        }
        updateContentStyle(viewportHeight || 0);
        var rootStyle = window.getComputedStyle(root);
        return Math.ceil(
          root.getBoundingClientRect().bottom +
            window.scrollY +
            (parseFloat(rootStyle.marginBottom) || 0)
        );
      }

      // aanel: the line the reader's place is kept on while the text re-wraps,
      // as a DOM range of its first character. A share of the chapter's height
      // names another line after a re-wrap, because the text does not lengthen
      // evenly.
      var topLine = null;
      // Identifies the last measure handed to the native side. The native
      // offsets describe that layout and no other, so a line is only looked up
      // while it still stands.
      var layout = { id: 0 };

      function topOf(range) {
        if (!range || !range.startContainer.isConnected) {
          return null;
        }
        var rect = range.getClientRects()[0];
        return rect ? rect.top + window.scrollY : null;
      }

      // The first rendered character, or the element such as an image, at or
      // after a caret position.
      function rangeAtCaret(caret) {
        if (!caret) {
          return null;
        }
        var node = caret.startContainer;
        var range = document.createRange();
        if (node.nodeType !== Node.TEXT_NODE) {
          var child = node.childNodes[caret.startOffset];
          if (!child) {
            return null;
          }
          range.selectNode(child);
          return range.getClientRects().length > 0 ? range : null;
        }
        // At the start of a line WebKit can answer with the end of the text
        // before it, so the search goes on into the texts that follow.
        var texts = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        texts.currentNode = node;
        for (var from = caret.startOffset; node; node = texts.nextNode(), from = 0) {
          var index = node.data.slice(from).search(/\\S/);
          if (index < 0) {
            continue;
          }
          range.setStart(node, from + index);
          range.setEnd(node, from + index + 1);
          if (range.getClientRects().length > 0) {
            return range;
          }
        }
        return null;
      }

      // The first line that is whole below `top`; when there is none, what
      // crosses `top`, such as an image taller than the screen.
      function firstLine(top, bottom) {
        var x = getComputedStyle(document.documentElement).direction === "rtl" ? window.innerWidth - 1 : 1;
        var crossing = null;
        var y = top + 1;
        while (y < bottom) {
          var range = rangeAtCaret(document.caretRangeFromPoint(x, y));
          var rect = range && range.getClientRects()[0];
          if (rect && rect.top >= top - 1 && rect.top < bottom) {
            return range;
          }
          if (rect && rect.bottom > y) {
            crossing = crossing || range;
            y = rect.bottom + 1;
          } else {
            y += 8;
          }
        }
        return crossing;
      }

      window.readiumContinuous = {
        contentHeight: contentHeight,
        measure: function (viewportHeight) {
          layout = {
            id: layout.id + 1,
            viewportHeight: viewportHeight,
            width: window.innerWidth,
            height: contentHeight(viewportHeight),
          };
          return { layout: layout.id, height: layout.height, topLine: topOf(topLine) };
        },
        captureTopLine: function (layoutId, top, bottom) {
          if (
            layoutId !== layout.id ||
            layout.width !== window.innerWidth ||
            layout.height !== contentHeight(layout.viewportHeight)
          ) {
            return null;
          }
          var line = firstLine(top, bottom);
          if (line) {
            topLine = line;
          }
          return { topLine: topOf(line) };
        },
        locatorRect: function (locator) {
          var rect = rectFromLocator(locator);
          return rect ? makeRectJSON(rect) : null;
        },
        locatorYOffset: function (locator, nearY) {
          var rect = rectFromLocator(locator, nearY);
          if (!rect) {
            return null;
          }
          return { top: rect.top - documentTopOffset(), height: rect.height || 0 };
        },
        findFirstVisibleLocatorInRect: function (rect) {
          var visibleRect = rect || {
            top: 0,
            left: 0,
            right: window.innerWidth,
            bottom: window.innerHeight,
          };
          var element = findElementInRect(document.body, visibleRect);
          return {
            href: "#",
            type: "application/xhtml+xml",
            locations: {
              cssSelector: cssSelectorForElement(element),
            },
            text: {
              highlight: (element.textContent || "").trim(),
            },
          };
        },
        notifyLayoutChange: function () {
          webkit.messageHandlers.continuousContentLayoutChanged.postMessage({});
        },
      };

      window.addEventListener("load", function () {
        var pendingNotification;
        function notify() {
          if (pendingNotification) {
            cancelAnimationFrame(pendingNotification);
          }
          pendingNotification = requestAnimationFrame(function () {
            window.readiumContinuous.notifyLayoutChange();
          });
        }

        notify();
        var observer = new ResizeObserver(notify);
        observer.observe(document.documentElement);
        observer.observe(document.body);
      });
    })();
    """

    private var isContinuousScrolling: Bool {
        scrollMode == .continuous
    }

    required init(
        viewModel: EPUBNavigatorViewModel,
        spread: EPUBSpread,
        scrollMode: ScrollMode,
        scripts: [WKUserScript],
        animatedLoad: Bool
    ) {
        super.init(
            viewModel: viewModel,
            spread: spread,
            scrollMode: scrollMode,
            scripts: [
                WKUserScript(source: Self.reflowableScript, injectionTime: .atDocumentStart, forMainFrameOnly: false),
                WKUserScript(source: Self.continuousScript, injectionTime: .atDocumentStart, forMainFrameOnly: false),
            ],
            animatedLoad: animatedLoad
        )
    }

    override func clear() {
        super.clear()

        documentHeightTask?.cancel()
        documentHeightTask = nil

        // aanel-settle-paginated: a spread view is recycled across resources,
        // so a pending emission would describe the document this view has just
        // stopped showing.
        aanelPageCentreWorkItem?.cancel()
        aanelPageCentreWorkItem = nil

        // Clean up go to continuations.
        for continuation in goToContinuations {
            continuation.resume()
        }
        goToContinuations.removeAll()

        scrollDidEnd()
    }

    override func setupWebView() {
        super.setupWebView()

        scrollView.bounces = false
        // Since iOS 16, the default value of alwaysBounceX seems to be true
        // for web views.
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false

        scrollView.isPagingEnabled = (scrollMode == .paginated)
        scrollView.isScrollEnabled = !isContinuousScrolling

        webView.translatesAutoresizingMaskIntoConstraints = false
        topConstraint = webView.topAnchor.constraint(equalTo: topAnchor)
        topConstraint.priority = .defaultHigh
        bottomConstraint = webView.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomConstraint.priority = .defaultHigh
        webViewHeightConstraint = webView.heightAnchor.constraint(equalToConstant: 1)
        webViewHeightConstraint.priority = .required
        NSLayoutConstraint.activate([
            topConstraint, bottomConstraint,
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateContentInset()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateContentInset()
    }

    override func loadSpread() {
        guard spread.readingOrderIndices.count == 1 else {
            log(.error, "Only one document at a time can be displayed in a reflowable spread")
            return
        }
        let url = viewModel.url(to: spread.first.link)
        webView.load(URLRequest(url: url.url))
    }

    override func applySettings() {
        super.applySettings()

        scrollView.isPagingEnabled = (scrollMode == .paginated)
        scrollView.isScrollEnabled = !isContinuousScrolling

        updateContentInset()
        if isContinuousScrolling {
            scheduleDocumentHeightUpdate()
        }
    }

    // aanel: at INTERIOR chapter boundaries in continuous mode the content
    // insets are pure dead gap — a document edge only needs chrome clearance
    // when it is also an edge of the whole book. First spread keeps its top
    // inset, last keeps its bottom; everything else is zero.
    private var aanelContinuousInsets: UIEdgeInsets {
        guard isContinuousScrolling else { return contentInsets }
        let isFirst = spread.readingOrderIndices.lowerBound == 0
        let isLast = spread.readingOrderIndices.upperBound >= viewModel.readingOrder.count - 1
        return UIEdgeInsets(
            top: isFirst ? contentInsets.top : 0,
            left: 0,
            bottom: isLast ? contentInsets.bottom : 0,
            right: 0
        )
    }

    private func updateContentInset() {
        contentInsets = delegate?.spreadViewContentInset(self) ?? .zero

        if isContinuousScrolling {
            topConstraint.constant = aanelContinuousInsets.top
            bottomConstraint.isActive = false
            webViewHeightConstraint.isActive = true
            webViewHeightConstraint.constant = measuredDocumentHeight ?? estimatedDocumentHeight
            scrollView.contentInset = .zero
        } else if viewModel.scroll {
            topConstraint.constant = 0
            bottomConstraint.isActive = true
            webViewHeightConstraint.isActive = false
            bottomConstraint.constant = 0
            scrollView.contentInset = contentInsets

        } else {
            topConstraint.constant = contentInsets.top
            bottomConstraint.isActive = true
            webViewHeightConstraint.isActive = false
            bottomConstraint.constant = -contentInsets.bottom
            scrollView.contentInset = .zero
        }

        if isContinuousScrolling {
            onPreferredHeightChange?()
        }
    }

    override func convertPointToNavigatorSpace(_ point: CGPoint) -> CGPoint {
        var point = point
        if viewModel.scroll {
            if scrollView.contentOffset.x < 0 {
                point.x += abs(scrollView.contentOffset.x)
            }
            if scrollView.contentOffset.y < 0 {
                point.y += abs(scrollView.contentOffset.y)
            }
        }
        point.x += webView.frame.minX
        point.y += webView.frame.minY
        return point
    }

    override func convertRectToNavigatorSpace(_ rect: CGRect) -> CGRect {
        var rect = rect
        rect.origin = convertPointToNavigatorSpace(rect.origin)
        return rect
    }

    // MARK: - Location and progression

    override func progression(in index: ReadingOrder.Index) -> ClosedRange<Double> {
        guard
            spread.first.index == index,
            let progression = progression
        else {
            return 0 ... 0
        }
        return progression
    }

    override func progression(in index: ReadingOrder.Index, visibleRect: CGRect) -> ClosedRange<Double> {
        guard
            isContinuousScrolling,
            spread.first.index == index
        else {
            return progression(in: index)
        }

        let documentHeight = measuredDocumentHeight ?? 0
        guard documentHeight > 0 else {
            return 0 ... 0
        }

        let contentRect = CGRect(
            x: webView.frame.minX,
            y: webView.frame.minY,
            width: webView.frame.width,
            height: documentHeight
        )
        let intersection = visibleRect.intersection(contentRect)
        guard !intersection.isNull, !intersection.isEmpty else {
            return 0 ... 0
        }

        let first = min(max((intersection.minY - contentRect.minY) / documentHeight, 0), 1)
        let last = min(max((intersection.maxY - contentRect.minY) / documentHeight, first), 1)
        return first ... last
    }

    /// aanel-settle-continuous-begin
    /// aanel: centre-locator emitter for continuous scroll mode. The OUTER
    /// ContinuousPaginationView owns the scrolling surface and calls this on
    /// the spread under the viewport centre; `point` is in this view's
    /// coordinate space. Hit-tests the webview for the sentence snippet at the
    /// centre and posts a serialized Locator on `noteName`
    /// (AanelRulla.scrollMove / .scrollSettle) — the same contract the
    /// per-spread emitter used before continuous scroll, so EPUBViewController
    /// and the JS selection-action bridge stay unchanged.
    /// Strict probe: emits ONLY if the point hits a real text node (caret
    /// hit-test) — no elementFromPoint fallback. In the inter-chapter gap
    /// (padding/divider/heading margins) elementFromPoint returns `body`,
    /// whose textContent head is the CHAPTER START — a misleading snippet that
    /// made early-chapter sentences unpickable at chapter edges. The
    /// completion reports whether an emission happened so the caller can fan
    /// out to the next probe point.
    func aanelEmitCentreLocator(
        atLocalPoint point: CGPoint,
        noteName: String,
        force: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        let insetTop = aanelContinuousInsets.top
        let docHeight = measuredDocumentHeight ?? estimatedDocumentHeight
        guard docHeight > 0 else {
            completion(false)
            return
        }
        let progression = max(0.0, min(1.0, (point.y - insetTop) / docHeight))
        let link = spread.first.link
        var locations = Locator.Locations()
        locations.progression = progression
        let capturedLocations = locations
        // The webview is pinned at contentInsets.top with its own scroll
        // offset fixed at zero in continuous mode, so webview-local CSS px ==
        // spread-local points minus the top inset.
        let cx = Int(point.x)
        let cy = Int(max(0, point.y - insetTop))
        // Strict form: caret-on-text-node only, empty string otherwise. The
        // forced (last-resort) form keeps the old elementFromPoint fallback.
        let strictJS = "(function(){var r=document.caretRangeFromPoint?document.caretRangeFromPoint(\(cx),\(cy)):null;var n=r&&r.startContainer;if(n&&n.nodeType===3&&(n.textContent||'').trim()){var t=n.textContent||'';var o=r.startOffset||0;return t.substring(Math.max(0,o-30),o+80);}return '';})()"
        // Forced form: still caret-only. The old elementFromPoint fallback
        // returned `body` in the inter-chapter gap, whose textContent head is
        // the CHAPTER-OPENING text — a misleading snippet that dragged the
        // marker to the wrong chapter. An EMPTY snippet with the geometric
        // progression lets the JS matcher fall back cleanly instead.
        let forcedJS = strictJS
        webView.evaluateJavaScript(force ? forcedJS : strictJS) { result, _ in
            let snippet = ((result as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard force || !snippet.isEmpty else {
                completion(false)
                return
            }
            let locator = Locator(
                href: link.url(),
                mediaType: link.mediaType ?? .xhtml,
                locations: capturedLocations,
                text: Locator.Text(highlight: snippet)
            )
            guard let locatorJSON = try? locator.jsonString() else {
                completion(false)
                return
            }
            NotificationCenter.default.post(
                name: Notification.Name(noteName),
                object: nil,
                userInfo: ["locatorJSON": locatorJSON]
            )
            completion(true)
        }
    }

    // aanel-settle-continuous-end

    /// aanel-settle-paginated-begin
    /// aanel: **page-centre** locator emitter for PAGINATED (Sivut) mode —
    /// Phase 2 step 2b of the reader native migration
    /// (`docs/architecture/reader-native-migration.md`, contract §3.2).
    ///
    /// The continuous (Rulla) emitter above answers "what is at the centre of
    /// the viewport" for a scrolling surface. A paginated surface had no such
    /// answer at all, and that absence is a shipped defect rather than a gap:
    /// the only position a paginated navigator exposes is `currentLocator`,
    /// whose progression is the page *start*. A reader flipping Sivut↔Rulla
    /// therefore had the two surfaces resolve the read-along resume marker from
    /// two different reference points — centre one way, page-top the other —
    /// and the legs do not cancel, so a round trip walked backwards by roughly
    /// two thirds of a viewport (`docs/requirements/reader-epub.md`, Known
    /// issues → mode-switch marker drift). It is unfixable above this layer
    /// because nothing above this layer can see the centre of a page.
    ///
    /// Deliberately mirrors the continuous emitter's contract rather than
    /// inventing a second one: a serialized `Locator` posted on a
    /// `NotificationCenter` name, carrying
    ///   * `locations.progression` — the **geometric centre** of the visible
    ///     page, always present, and
    ///   * `text.highlight` — the sentence snippet under the centre, when a
    ///     caret hit-test finds a real text node.
    /// The two are separate answers on purpose (contract §3.2): the centre may
    /// legitimately be an image, a heading or a paragraph gap, and a consumer
    /// that only had the snippet would go blind exactly there.
    ///
    /// **The whole probe is one `evaluateJavaScript` round trip, and both
    /// answers come from the same frame.** The Swift side already keeps a
    /// `progression` range for the page (`first ... last`, published by
    /// `readium-reflowable`'s scroll handler), and its midpoint is the same
    /// number — but it is refreshed asynchronously, so pairing a *stored*
    /// progression with a *live* hit-test can describe two different pages
    /// during a turn. Computing both in the page removes that skew by
    /// construction. It also mirrors upstream's own formula, including the RTL
    /// `abs(scrollX)` correction, so the centre cannot disagree with the
    /// navigator about which page it is on.
    ///
    /// The vertical fan-out repeats the continuous emitter's lesson: a bare
    /// centre probe lands in a paragraph gap or a margin often enough that the
    /// marker would blink out mid-chapter, so the probe walks outward from the
    /// centre (closest first) and takes the first real text node. The fan is
    /// vertical only — horizontally the centre of a single-column page is
    /// always inside the text block.
    static let pageCentreNotificationName = "AanelSivut.pageCentre"

    private var aanelPageCentreWorkItem: DispatchWorkItem?

    /// Coalesced request for a page-centre emission.
    ///
    /// Debounced rather than immediate because the two callers fire in bursts:
    /// a page turn produces a settle *and* a re-layout, and a mode-switch
    /// restore produces a load followed by its own `go(to:)`. Only the last
    /// one describes where the reader ended up.
    func aanelSchedulePageCentreEmit(delay: TimeInterval = 0.12) {
        guard scrollMode == .paginated else { return }
        aanelPageCentreWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.aanelEmitPageCentreLocator()
        }
        aanelPageCentreWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Caret-on-text-node only, exactly like the continuous probe's strict
    /// form: `elementFromPoint` returns `body` in a gap, whose `textContent`
    /// head is the *chapter opening* — a snippet that reads plausible and
    /// points at the wrong place. An empty snippet with a good progression is
    /// the honest answer, and the consumer falls back to it cleanly.
    private static let aanelPageCentreJS = """
    (function(){
      var root = document.scrollingElement;
      if (!root) { return ""; }
      var w = window.innerWidth, h = window.innerHeight;
      var total = root.scrollWidth;
      if (!(total > 0) || !(w > 0) || !(h > 0)) { return ""; }
      var x = window.scrollX;
      if (x < 0) { x = -x; }
      var p = (x + w / 2) / total;
      if (p < 0) { p = 0; }
      if (p > 1) { p = 1; }
      var s = "";
      if (document.caretRangeFromPoint) {
        var fr = [0, 0.06, -0.06, 0.12, -0.12, 0.19, -0.19, 0.27, -0.27, 0.35, -0.35];
        for (var i = 0; i < fr.length && !s; i++) {
          var y = h / 2 + fr[i] * h;
          if (y < 0 || y > h) { continue; }
          var r = document.caretRangeFromPoint(w / 2, y);
          var n = r && r.startContainer;
          if (n && n.nodeType === 3 && (n.textContent || "").trim()) {
            var t = n.textContent || "";
            var o = r.startOffset || 0;
            s = t.substring(Math.max(0, o - 30), o + 80);
          }
        }
      }
      return JSON.stringify({ s: s, p: p });
    })()
    """

    private func aanelEmitPageCentreLocator() {
        guard scrollMode == .paginated, isSpreadLoaded else { return }

        // **Only the spread the reader is actually looking at may answer.**
        //
        // The continuous surface has one scroll view and one emitter, so there
        // is no question of which view speaks. A paginated container holds
        // several spread views at once — the current resource plus the
        // preloaded neighbours — and every one of them loads, lays out, and
        // fires `spreadDidLoad` / `notifyPagesDidChange` of its own. Left
        // ungated, the neighbours emit centres for pages nobody is on, and the
        // last writer wins: measured on the sim 2026-08-18, a Rulla→Sivut flip
        // produced the correct centre for resource -16 and then two more, for
        // -17 at progression 0.01 and -15 at 0.98, in the same 800 ms. The
        // reader had not moved; the answer had.
        //
        // Tested in WINDOW space rather than against the container, because a
        // spread view has no reference to whatever is paginating it: is the
        // centre of the screen inside this view? Off-screen neighbours are laid
        // out to the sides, so it is not, and they fall silent. It also
        // survives a mid-animation frame honestly — during a page turn the
        // window centre crosses into the incoming spread exactly when that
        // spread becomes the answer.
        guard let window = window else { return }
        let windowCentre = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        guard bounds.contains(convert(windowCentre, from: window)) else { return }

        let link = spread.first.link
        webView.evaluateJavaScript(Self.aanelPageCentreJS) { result, _ in
            guard
                let json = result as? String,
                let data = json.data(using: .utf8),
                let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let progression = payload["p"] as? Double
            else {
                return
            }
            let snippet = ((payload["s"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var locations = Locator.Locations()
            locations.progression = min(max(progression, 0), 1)
            let locator = Locator(
                href: link.url(),
                mediaType: link.mediaType ?? .xhtml,
                locations: locations,
                // Absent, not empty: an empty highlight is a *value* the
                // consumer would have to special-case, and `Locator.Text`
                // already models "no text" as nil.
                text: snippet.isEmpty ? Locator.Text() : Locator.Text(highlight: snippet)
            )
            guard let locatorJSON = try? locator.jsonString() else { return }
            NotificationCenter.default.post(
                name: Notification.Name(EPUBReflowableSpreadView.pageCentreNotificationName),
                object: nil,
                userInfo: ["locatorJSON": locatorJSON]
            )
        }
    }

    // aanel-settle-paginated-end

    override func spreadDidLoad() async {
        let link = spread.first.link
        if let linkJSON = try? link.jsonString() {
            await evaluateScript("readium.link = \(linkJSON);")
        }
        // aanel-bodypad-begin: scroll-mode body padding so chapter
        // start/end clears the chrome edge-fade overlays.
        if viewModel.scroll {
            await evaluateScript("(function(){if(!document.body)return;document.body.style.setProperty(\"padding-top\",\"32px\",\"important\");document.body.style.setProperty(\"padding-bottom\",\"32px\",\"important\");})()")
        }
        // aanel-bodypad-end
        // aanel-divider-begin: scroll-mode full-bleed chapter hairline,
        // suppressed on the last resource (no trailing line at book end).
        if viewModel.scroll,
           spread.readingOrderIndices.upperBound < viewModel.readingOrder.count - 1
        {
            await evaluateScript("(function(){if(!document.body)return;if(document.getElementById(\"aanel-divider-style\"))return;var s=document.createElement(\"style\");s.id=\"aanel-divider-style\";s.textContent=\"body::after{content:\\\"\\\";display:block;position:relative;left:50%;transform:translateX(-50%);width:100vw;height:1px;background:#CAD5DF;margin:48px 0 8px 0;border:0;pointer-events:none;}\";document.head.appendChild(s);})()")
        }
        // aanel-divider-end

        try? await Task.sleep(seconds: 0.2)

        if isContinuousScrolling {
            await updateDocumentHeight()
            didCompleteGoTo()
            return
        }

        let location = pendingLocation
        await go(to: location.location, animated: location.animated)

        // aanel-settle-paginated: the first centre answer for this spread.
        // `notifyPagesDidChange` alone is not enough — it early-returns when
        // the progression range has not *changed*, which is exactly the case
        // for a spread that loads already showing page 1 (an opening, or a
        // mode-switch restore that lands at a resource start).
        aanelSchedulePageCentreEmit()

        // The rendering is sometimes very slow. So in case we don't show the first page of the resource, we add
        // a generous delay before showing the spread again.
        let delayed = !location.location.isStart
        try? await Task.sleep(seconds: delayed ? 0.3 : 0)
    }

    override func go(to direction: EPUBSpreadView.Direction, options: NavigatorGoOptions) async -> Bool {
        guard !viewModel.scroll, !isContinuousScrolling else {
            return await super.go(to: direction, options: options)
        }

        let factor: CGFloat = {
            switch direction {
            case .left:
                return -1
            case .right:
                return 1
            }
        }()

        guard scrollView.bounds.width > 0 else { return false }
        let offsetX = scrollView.bounds.width * factor
        let targetX = round((scrollView.contentOffset.x + offsetX) / offsetX) * offsetX
        guard 0 ..< scrollView.contentSize.width ~= targetX else {
            return false
        }

        // We use JavaScript instead of `UIScrollView.setContentOffset()` to
        // prevent glitches when turning pages without animation.
        // See https://github.com/readium/swift-toolkit/issues/737#issuecomment-4090386881
        //
        // `scrollBy` is used instead of `scrollTo` because RTL content uses
        // negative `window.scrollX` values in WKWebView, whereas UIKit's
        // `contentOffset.x` is always non-negative. A relative displacement
        // (`offsetX`) is coordinate-system agnostic and works for both LTR and
        // RTL.
        let behavior = options.animated ? "smooth" : "instant"
        await evaluateScript("window.scrollBy({ left: \(offsetX), behavior: '\(behavior)' }); readium.recapturePageStart();")

        if options.animated {
            // Waits for the scroll animation to finish.
            await withCheckedContinuation { continuation in
                let request = ScrollAnimationRequest(continuation)
                pendingScrollAnimation?.resume()
                pendingScrollAnimation = request

                // Safety net in case `scrollDidEnd` never fires. The identity
                // check on `request` ensures a stale timeout from a previous
                // request does not resume a newer one.
                Task { @MainActor in
                    try? await Task.sleep(seconds: 0.8)
                    scrollDidEnd(for: request)
                }
            }
        }

        return true
    }

    private struct PendingLocation {
        var location: PageLocation
        var animated: Bool
    }

    /// Location to scroll to in the resource once the page is loaded.
    private var pendingLocation: PendingLocation = .init(location: .start, animated: false)

    override func go(to location: PageLocation, animated: Bool) async {
        guard isSpreadLoaded else {
            // Delays moving to the location until the document is loaded.
            pendingLocation = PendingLocation(location: location, animated: animated)

            await waitGoToCompletion()
            return
        }

        if isContinuousScrolling {
            didCompleteGoTo()
            return
        }

        switch location {
        case let .locator(locator):
            await go(to: locator, animated: animated)
        case .start:
            await scroll(toProgression: 0, animated: animated)
        case .end:
            await scroll(toProgression: 1, animated: animated)
        }

        didCompleteGoTo()
    }

    private func waitGoToCompletion() async {
        await withCheckedContinuation { continuation in
            goToContinuations.append(continuation)
        }
    }

    private func didCompleteGoTo() {
        for cont in goToContinuations {
            cont.resume()
        }
        goToContinuations.removeAll()
    }

    /// aanel: the height a continuous spread's document is given for a
    /// measured content height: never less than the scroll viewport. Content
    /// sized in `vh` (ReadiumCSS caps media at `95vh`) follows the web view's
    /// own height, which is the measure; without a floor a chapter made mostly
    /// of such content would shrink by its share at every measure.
    static func aanelContinuousDocumentHeight(measured: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        max(measured, viewportHeight, 1)
    }

    /// The height of the scroll view a continuous spread sits in, less the
    /// spread's own insets; 0 before the spread is placed in one.
    private var continuousViewportHeight: CGFloat {
        guard let viewport = superview as? UIScrollView else {
            return 0
        }
        return max(viewport.bounds.height - aanelContinuousInsets.top - aanelContinuousInsets.bottom, 0)
    }

    private var estimatedDocumentHeight: CGFloat {
        max(bounds.height - contentInsets.top - contentInsets.bottom, 1)
    }

    override func preferredHeight(for width: CGFloat) -> CGFloat {
        guard isContinuousScrolling else {
            return super.preferredHeight(for: width)
        }
        let documentHeight = measuredDocumentHeight ?? estimatedDocumentHeight
        return max(aanelContinuousInsets.top + documentHeight + aanelContinuousInsets.bottom, 1)
    }

    override func targetYOffset(for location: PageLocation, viewportHeight: CGFloat, nearY: CGFloat?) async -> CGFloat? {
        guard isContinuousScrolling else {
            return await super.targetYOffset(for: location, viewportHeight: viewportHeight, nearY: nearY)
        }

        let pageHeight = preferredHeight(for: bounds.width)
        let maxOffset = max(pageHeight - viewportHeight, 0)

        // Exact by definition unless the locator branch falls back below.
        aanelLastTargetFromAnchor = true

        switch location {
        case .start:
            return 0
        case .end:
            return maxOffset
        case let .locator(locator):
            for attempt in 0 ..< 6 {
                if let rect = await locatorYOffset(for: locator, nearY: nearY.map { $0 - aanelContinuousInsets.top }) {
                    aanelLastTargetFromAnchor = true
                    // aanel: NOT clamped to this resource's own `maxOffset` —
                    // see `aanelCentredYOffset`.
                    return Self.aanelCentredYOffset(
                        rectTop: rect.top,
                        rectHeight: rect.height,
                        viewportHeight: viewportHeight,
                        insetTop: aanelContinuousInsets.top,
                        mayEnterPreviousResource: locator.text.highlight != nil
                    )
                }

                guard attempt < 5 else {
                    break
                }

                await updateDocumentHeight()
                try? await Task.sleep(seconds: 0.05)
            }

            // aanel: the progression fallback is a COARSE estimate (for
            // read-along locators it is the sidecar's chapter fraction, off
            // by 100-250pt) — mark it so goToIndex can land it provisionally
            // and report failure for text-anchored locators, letting the
            // caller's retry loop snap to the anchor-exact position once the
            // webview can resolve it (device trace 2026-08-07: mode-switch
            // recovery follows landed the fallback ~200pt low and reported
            // success — the exact landing then waited for the next sentence).
            aanelLastTargetFromAnchor = false

            return Self.aanelProgressionFallbackYOffset(
                progression: locator.locations.progression,
                documentHeight: measuredDocumentHeight ?? estimatedDocumentHeight,
                viewportHeight: viewportHeight,
                insetTop: aanelContinuousInsets.top,
                maxOffset: maxOffset,
                // A resolved-anchor miss is centred; a plain position locator
                // names the viewport top and must not be.
                centred: locator.text.highlight != nil
            )
        }
    }

    /// aanel: the fallback the continuous `.locator` branch takes once the
    /// text-anchor search has failed, extracted as a pure function so the
    /// no-destination case can be unit-tested without a webview (same reason
    /// as `aanelCentredYOffset` below).
    ///
    /// With a progression, the answer is a COARSE estimate — for read-along
    /// locators the sidecar's chapter fraction, off by 100-250pt — but it is a
    /// real destination, so it is centred like a resolved target and clamped
    /// to this resource. `aanelLastTargetFromAnchor` is already false by the
    /// time we get here, so `goToIndex` lands it PROVISIONALLY and still
    /// reports failure, letting the caller's retry loop snap to the exact
    /// anchor later.
    ///
    /// Without a progression there is no destination at all, and the answer
    /// must be NON-FINITE. This is not a detail: a read-along follow locator
    /// carries no `locations` at all by construction (`readAlong.ts`
    /// `textOnlyLocator` — Readium only runs the text-anchor search when they
    /// are absent), so `progression` is nil for EVERY follow, and this branch
    /// is the one an unresolvable narrated sentence takes. Returning a finite
    /// `0` here — as this did until r13 — did two things at once: it named
    /// the TOP OF THE CHAPTER as the destination, and, by being finite, it
    /// slipped past `ContinuousPaginationView.resolvedTargetYOffset` (which
    /// drops only non-finite answers) and so defeated `goToIndex`'s own
    /// `resolved == nil, … progression == nil` guard — the guard written to
    /// hold position and report failure for exactly this case. The reader was
    /// yanked to `baseOffset` mid-playback (device 2026-08-25, iPhone 17 Pro:
    /// `to == baseOffset`, delta -7337.7pt, then 15.7s stranded before the
    /// next sentence rescued it). `.nan` is the same shape
    /// `ContinuousPaginationView.defaultTargetYOffset` already returns for a
    /// progression-less text anchor, so the two fallbacks now agree.
    /// **`centred` names the reference point the progression is measured FROM,
    /// and it is not cosmetic (added r16).** A text-anchored locator whose
    /// anchor did not resolve wants the sentence centred, as everything above
    /// describes. A *position* locator does not: a saved reading position
    /// records the viewport TOP, so centring it puts the reader half a viewport
    /// EARLIER than where they were. That was measured on 2026-08-28 as the
    /// residual behind a reopen landing short, once the `locator.title` branch
    /// in `rectFromLocator` stopped resolving those restores to the chapter
    /// heading outright. Callers pass `locator.text.highlight != nil`, which
    /// reproduces r15 exactly for every caller that had one.
    static func aanelProgressionFallbackYOffset(
        progression: Double?,
        documentHeight: CGFloat,
        viewportHeight: CGFloat,
        insetTop: CGFloat,
        maxOffset: CGFloat,
        centred: Bool
    ) -> CGFloat {
        guard let progression else {
            return .nan
        }
        let y = documentHeight * progression - (centred ? viewportHeight * 0.5 : 0)
        return min(max(insetTop + y, 0), maxOffset)
    }

    /// aanel: the continuous-scroll read-along centring arithmetic, extracted
    /// as a pure function so it can be unit-tested without a webview.
    /// `rectTop`/`rectHeight` are the anchor's frame in document space, as
    /// resolved by `readiumContinuous.locatorYOffset`.
    ///
    /// Centres the sentence's visible MASS at 50% of the viewport (top-at-45%
    /// left long sentences hanging mostly below centre — "tracking feels
    /// lazy/off-centre").
    ///
    /// The result is deliberately **not** bounded above by this resource's own
    /// `pageHeight - viewportHeight`. Centring a sentence that sits in the last
    /// half-viewport of a chapter requires a target past that bound, so the
    /// continuous surface scrolls the seam up and reveals the next resource
    /// below — which is the whole point of one continuous scroll surface. With
    /// such a clamp, every sentence in that tail resolved to the SAME target,
    /// so `goToIndex`'s `abs(contentOffset.y - targetY) <= 2` convergence check
    /// reported success without moving and the narrated sentence rode to the
    /// bottom of the screen for the last half-viewport of EVERY chapter
    /// (device-reported).
    ///
    /// **The lower bound is conditional (r18).** For a locator that names a
    /// PLACE rather than narrated text — a TOC/fragment target, whose anchor
    /// resolves at the very top of the resource — it is load-bearing and stays:
    /// unclamped it computes `-viewportHeight / 2` and lands back in the
    /// previous resource, so tapping a chapter would show the end of the one
    /// before it. `mayEnterPreviousResource: false` keeps exactly that.
    ///
    /// For a TEXT-ANCHORED follow it was the mirror of the tail defect above.
    /// `aanelContinuousInsets` zeroes `insetTop` on every interior resource, so
    /// the floor bit whenever `rectTop + visibleMass / 2 < viewportHeight / 2`:
    /// the first ~half viewport of EVERY chapter resolved to the same target,
    /// `0`. A cross-chapter read-along follow targets exactly that band by
    /// construction — narration has just entered the resource — so
    /// `goToIndex`'s `abs(contentOffset.y - targetY) <= 2` convergence check
    /// reported success without moving and the highlight walked down a
    /// stationary page until the floor stopped binding. Device-observed
    /// 2026-08-31 on a physical iPad, as a prediction made in advance: "after
    /// chapter boundary the top sentences are highlighted and page stays put
    /// until active sentence reaches center screen, then playback & scroll
    /// continue normally".
    ///
    /// So a text-anchored follow returns a NEGATIVE local offset and the
    /// surface scrolls back over the seam, revealing the previous resource's
    /// tail — the same "one continuous surface" argument that removed the upper
    /// bound, applied at the other end of the chapter. The first resource in
    /// the book needs no special case: `ContinuousPaginationView.clampYOffset`
    /// floors the ABSOLUTE offset at 0, and there `baseOffset` is 0.
    ///
    /// The asymmetry with the upper bound is real and is NOT a bug:
    /// `ContinuousPaginationView.updateCurrentIndexFromViewport` resolves the
    /// index from `contentOffset.y + 1`, so where the proof below shows
    /// `currentIndex` cannot flip FORWARD past the tail, it does flip BACKWARD
    /// here for as long as the viewport top sits above the seam. Pinned by
    /// `ContinuousPaginationViewTests.negativeTargetCrossesTheSeamBackwards`
    /// with a positive-offset control beside it.
    ///
    /// The consuming app already expects that disagreement and is not newly
    /// exposed by it: `programmaticNav.classifyNav` claims an echo naming
    /// EITHER endpoint of the navigation, and its `departing` branch is
    /// documented against this exact geometry — "`onLocationChange`'s href
    /// names the resource at the viewport TOP … while the follow centres the
    /// narrated sentence", with each following sentence re-marking the claim so
    /// the band is covered for as long as it lasts. The host's `crossChapter`
    /// flag, computed from the same viewport-top href, is no longer forwarded
    /// to the app at all (`useNativeFollow`). Verified by reading those files,
    /// not assumed.
    ///
    /// Leaving the upper bound off cannot flip `currentIndex` forward, because
    /// the viewport TOP provably stays inside this resource and
    /// `ContinuousPaginationView.updateCurrentIndexFromViewport` resolves the
    /// index from `contentOffset.y + 1`:
    ///
    ///     visibleMass = min(rectHeight, viewportHeight / 2) <= viewportHeight / 2
    ///  => result      <= insetTop + rectTop - viewportHeight / 4
    ///                 <= insetTop + documentHeight - viewportHeight / 4
    ///
    /// while `preferredHeight == insetTop + documentHeight + insetBottom`, so
    /// the target stays below this resource's end by at least
    /// `viewportHeight / 4 + insetBottom`. Note `aanelContinuousInsets` zeroes
    /// BOTH insets on every interior resource, so for the chapters this matters
    /// for the margin is exactly `viewportHeight / 4` — small, but positive and
    /// independent of the document's height. (`rectTop <= documentHeight` because
    /// `locatorYOffset` and `updateDocumentHeight` read the same laid-out
    /// document through `readiumContinuous`.)
    ///
    /// `ContinuousPaginationView.clampYOffset` still bounds the absolute offset
    /// against total content size, so the true end of the BOOK still bottoms
    /// out and lets the highlight drift — the one place drifting is correct —
    /// with no special case here.
    static func aanelCentredYOffset(
        rectTop: CGFloat,
        rectHeight: CGFloat,
        viewportHeight: CGFloat,
        insetTop: CGFloat,
        mayEnterPreviousResource: Bool
    ) -> CGFloat {
        let visibleMass = min(rectHeight, viewportHeight * 0.5)
        let centred = insetTop + rectTop + visibleMass / 2 - viewportHeight * 0.5
        return mayEnterPreviousResource ? centred : max(centred, 0)
    }

    override func firstVisibleElementLocator(in visibleRect: CGRect) async -> Locator? {
        guard isContinuousScrolling else {
            return await super.firstVisibleElementLocator(in: visibleRect)
        }

        let webViewVisibleRect = convert(visibleRect, to: webView)
        guard let rectJSON = jsonString(for: webViewVisibleRect) else {
            return nil
        }

        let result = await evaluateScript("readiumContinuous.findFirstVisibleLocatorInRect(\(rectJSON));")
        do {
            let link = spread.first.link
            guard
                let json = try JSONValue(result.get()),
                let locator = try Locator(json: json)
            else {
                return nil
            }
            return locator.copy(href: link.url(), mediaType: link.mediaType ?? .xhtml)

        } catch {
            log(.error, error)
            return nil
        }
    }

    private func scheduleDocumentHeightUpdate(delay: TimeInterval = 0.05) {
        guard isContinuousScrolling else {
            return
        }

        documentHeightTask?.cancel()
        documentHeightTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            if delay > 0 {
                try? await Task.sleep(seconds: delay)
            }
            await self.updateDocumentHeight()
        }
    }

    private func updateDocumentHeight() async {
        guard isContinuousScrolling else {
            return
        }

        let viewportHeight = continuousViewportHeight
        let result = await evaluateScript("readiumContinuous.measure(\(Int(viewportHeight)));")
        guard
            case let .success(value) = result,
            let measure = value as? [String: Any],
            let number = measure["height"] as? NSNumber,
            let layout = measure["layout"] as? Int
        else {
            return
        }

        aanelLayout = layout
        let oldTopLine = aanelDocumentTopLine
        aanelDocumentTopLine = (measure["topLine"] as? NSNumber).map { CGFloat(truncating: $0) }

        let height = Self.aanelContinuousDocumentHeight(
            measured: CGFloat(truncating: number),
            viewportHeight: viewportHeight
        )
        guard abs((measuredDocumentHeight ?? 0) - height) > 0.5 else {
            // aanel: text can re-wrap without changing the chapter's height.
            if aanelDocumentTopLine != oldTopLine {
                onPreferredHeightChange?()
            }
            return
        }

        measuredDocumentHeight = height
        webViewHeightConstraint.constant = height
        setNeedsLayout()
        onPreferredHeightChange?()
    }

    /// aanel: the page's last measure, see `readiumContinuous.measure`.
    private var aanelLayout = 0
    private var aanelDocumentTopLine: CGFloat?

    override var aanelTopLineY: CGFloat? {
        aanelDocumentTopLine.map { $0 + aanelContinuousInsets.top }
    }

    override func aanelCaptureTopLine(from top: CGFloat, to bottom: CGFloat, completion: @escaping (AanelTopLineCapture) -> Void) {
        guard isContinuousScrolling, isSpreadLoaded else {
            completion(.refused)
            return
        }
        let inset = aanelContinuousInsets.top
        // `evaluateJavaScript` rather than `evaluateScript`: the caller must
        // store the line in the same turn as this view does, before a newer
        // measure can arrive.
        webView.evaluateJavaScript("readiumContinuous.captureTopLine(\(aanelLayout), \(max(top - inset, 0)), \(bottom - inset));") { [weak self] value, error in
            guard let self, error == nil, let capture = value as? [String: Any] else {
                completion(.refused)
                return
            }
            guard let line = capture["topLine"] as? NSNumber else {
                completion(.noLine)
                return
            }
            aanelDocumentTopLine = CGFloat(truncating: line)
            completion(.line(y: aanelTopLineY ?? 0))
        }
    }

    private func locatorYOffset(for locator: Locator, nearY: CGFloat?) async -> (top: CGFloat, height: CGFloat)? {
        guard let locatorJSON = try? locator.jsonString() else {
            return nil
        }

        let nearArg = nearY.map { String(format: "%.0f", $0) } ?? "null"
        let result = await evaluateScript("readiumContinuous.locatorYOffset(\(locatorJSON), \(nearArg));")
        guard
            case let .success(value) = result,
            let dict = value as? [String: Any],
            let top = (dict["top"] as? NSNumber).map({ CGFloat(truncating: $0) }),
            top.isFinite
        else {
            return nil
        }
        let height = (dict["height"] as? NSNumber).map { CGFloat(truncating: $0) } ?? 0
        return (top: top, height: height.isFinite ? max(0, height) : 0)
    }

    private func locatorRect(for locator: Locator) async -> CGRect? {
        guard let locatorJSON = try? locator.jsonString() else {
            return nil
        }

        let result = await evaluateScript("readiumContinuous.locatorRect(\(locatorJSON));")
        guard case let .success(value) = result else {
            return nil
        }

        return CGRect(json: value)
    }

    private func jsonString(for rect: CGRect) -> String? {
        let json: [String: CGFloat] = [
            "top": rect.minY,
            "left": rect.minX,
            "bottom": rect.maxY,
            "right": rect.maxX,
            "width": rect.width,
            "height": rect.height,
            "x": rect.minX,
            "y": rect.minY,
        ]

        guard
            let data = try? JSONSerialization.data(withJSONObject: json),
            let string = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return string
    }

    private var goToContinuations: [CheckedContinuation<Void, Never>] = []

    private var pendingScrollAnimation: ScrollAnimationRequest?

    /// Represents an in-flight animated page turn, waiting for the scroll
    /// animation to settle before completing.
    private class ScrollAnimationRequest {
        private var continuation: CheckedContinuation<Void, Never>?

        init(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        /// Resumes the continuation. Safe to call multiple times; only the
        /// first call has any effect.
        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    private func scrollDidEnd(for request: ScrollAnimationRequest? = nil) {
        guard request == nil || pendingScrollAnimation === request else {
            return
        }
        pendingScrollAnimation?.resume()
        pendingScrollAnimation = nil
    }

    @discardableResult
    private func go(to locator: Locator, animated: Bool) async -> Bool {
        if !["", "#"].contains(locator.href.string) {
            guard
                let index = viewModel.readingOrder.firstIndexWithHREF(locator.href),
                spread.contains(index: index)
            else {
                log(.warning, "The locator's href is not in the spread")
                return false
            }
        }

        if locator.text.highlight != nil {
            let ok = await scroll(toLocator: locator, animated: animated)
            // aanel (step 2c): a text anchor that does not resolve used to end
            // here, leaving the spread wherever the load put it — page 1 of the
            // resource. On a mode-switch restore that is a visible jump to the
            // chapter start, and it is precisely the failure the JS retry loop
            // in `ReadiumEngine` existed to paper over. The restore locator now
            // carries the centre progression alongside its anchor
            // (`EPUBNavigatorViewController.aanelRestoreTarget`), so there is a
            // real second answer to fall back to.
            if !ok, let progression = locator.locations.progression {
                return await scroll(toProgression: progression, animated: animated)
            }
            return ok
            // TODO: find the first fragment matching a tag ID (need a regex)
        } else if let id = locator.locations.fragments.first, !id.isEmpty {
            return await scroll(toTagID: id, animated: animated)
        } else {
            let progression = locator.locations.progression ?? 0
            return await scroll(toProgression: progression, animated: animated)
        }
    }

    /// Scrolls at given progression (from 0.0 to 1.0)
    @discardableResult
    private func scroll(toProgression progression: Double, animated: Bool) async -> Bool {
        guard progression >= 0, progression <= 1 else {
            log(.warning, "Scrolling to invalid progression \(progression)")
            return false
        }

        // Note: The JS layer does not take into account the scroll view's content inset. So it can't be used to reliably scroll to the top or the bottom of the page in scroll mode.
        if viewModel.scroll, !viewModel.verticalText, [0, 1].contains(progression) {
            var contentOffset = scrollView.contentOffset
            contentOffset.y = (progression == 0)
                ? -scrollView.contentInset.top
                : (scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
            scrollView.contentOffset = contentOffset
            return true
        } else {
            let dir = viewModel.readingProgression.rawValue
            await evaluateScript("readium.scrollToPosition(\'\(progression)\', \'\(dir)\', \(animated))")
            return true
        }
    }

    /// Scrolls at the tag with ID `tagID`.
    @discardableResult
    private func scroll(toTagID tagID: String, animated: Bool) async -> Bool {
        let result = await evaluateScript("readium.scrollToId(\'\(tagID)\', \(animated));")
        switch result {
        case let .success(value):
            return (value as? Bool) ?? false
        case let .failure(error):
            log(.error, error)
            return false
        }
    }

    /// Scrolls at the snippet matching the given text context.
    @discardableResult
    private func scroll(toLocator locator: Locator, animated: Bool) async -> Bool {
        guard let json = try? locator.jsonString() else {
            return false
        }
        let result = await evaluateScript("readium.scrollToLocator(\(json), \(animated));")
        switch result {
        case let .success(value):
            return (value as? Bool) ?? false
        case let .failure(error):
            log(.error, error)
            return false
        }
    }

    // MARK: - Progression

    /// Current progression range in the page.
    private var progression: ClosedRange<Double>?
    /// To check if a progression change was cancelled or not.
    private var previousProgression: ClosedRange<Double>?

    /// Called by the javascript code to notify that scrolling ended.
    private func progressionDidChange(_ body: Any) {
        guard
            isSpreadLoaded,
            let body = body as? [String: Any],
            var firstProgression = body["first"] as? Double,
            var lastProgression = body["last"] as? Double
        else {
            return
        }
        precondition(firstProgression <= lastProgression)
        firstProgression = min(max(firstProgression, 0.0), 1.0)
        lastProgression = min(max(lastProgression, 0.0), 1.0)

        if previousProgression == nil {
            previousProgression = progression
        }
        progression = firstProgression ... lastProgression

        setNeedsNotifyPagesDidChange()
    }

    private func setNeedsNotifyPagesDidChange() {
        // Makes sure we always receive the "ending scroll" event.
        // ie. https://stackoverflow.com/a/1857162/1474476
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(notifyPagesDidChange), object: nil)
        perform(#selector(notifyPagesDidChange), with: nil, afterDelay: 0.3)
    }

    @objc private func notifyPagesDidChange() {
        guard previousProgression != progression else {
            return
        }
        previousProgression = nil

        scrollDidEnd()
        delegate?.spreadViewPagesDidChange(self)
        // aanel-settle-paginated: the page under the reader changed and has
        // stopped moving — re-measure the centre. This is the paginated
        // analogue of the continuous surface's settle work item.
        aanelSchedulePageCentreEmit()
    }

    // MARK: - Scripts

    override func registerJSMessages() {
        super.registerJSMessages()
        registerJSMessage(named: "progressionChanged") { [weak self] in self?.progressionDidChange($0) }
        registerJSMessage(named: "continuousContentLayoutChanged") { [weak self] _ in
            self?.scheduleDocumentHeightUpdate(delay: 0)
        }
    }

    // MARK: - WKNavigationDelegate

    override func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        super.webView(webView, didFinish: navigation)

        // Fixes https://github.com/readium/r2-navigator-swift/issues/141 by disabling the native
        // double-tap gesture.
        // It's an acceptable fix because reflowable resources are not supposed to handle double-tap
        // since there's no zooming capabilities. This doesn't prevent JavaScript to handle
        // double-tap manually.
        webView.removeDoubleTapGestureRecognizer()
    }

    // MARK: - UIScrollViewDelegate

    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        super.scrollViewDidScroll(scrollView)
        setNeedsNotifyPagesDidChange()
    }
}
