//
//  Copyright 2025 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

// Catch JS errors to log them in the app.

import { TextQuoteAnchor } from "./vendor/hypothesis/anchoring/types";
import { getCurrentSelection } from "./selection";

window.addEventListener(
  "error",
  function (event) {
    webkit.messageHandlers.logError.postMessage({
      message: event.message,
      filename: event.filename,
      line: event.lineno,
    });
  },
  false
);

// Notify native code that the page has loaded.
window.addEventListener(
  "load",
  function () {
    // aanel: not deferred to an animation frame. The observer runs before the
    // new layout is painted, so the page is put back before it is seen and
    // before a scroll event can report another one.
    const observer = new ResizeObserver(() => {
      onViewportWidthChanged();
      onScroll();
    });
    observer.observe(document.body);
    // aanel: in a resized web view the text is laid out for the new width before
    // `innerWidth` has it, so the page is snapped again when it does.
    window.addEventListener("resize", () => {
      onViewportWidthChanged();
      onScroll();
    });
  },
  false
);

function onViewportWidthChanged() {
  layoutChangedAt = performance.now();
  appendVirtualColumnIfNeeded();
  const move = pendingMove;
  if (move) {
    move.repeat();
    // Kept, because a resized window reports its layout more than once.
    pendingMove = move;
  } else if (!restorePageStart()) {
    snapCurrentPosition();
    recapturePageStart();
  }
}

// aanel: the first character of the page the reader turned to, as a DOM range.
// A new window or font size moves the text to other columns, so the page's pixel
// offset then shows other text. Kept through any number of size changes and
// replaced when the reader moves, so the size changes do not add up to a drift.
// `scrollX` is where the page was last put, and `layout` the layout it was in.
var pageStart = null;

function layoutKey() {
  return [
    window.innerWidth,
    window.innerHeight,
    document.scrollingElement.scrollWidth,
  ].join("x");
}

// For a moment after a new layout, WebKit can report an outdated offset, often 0,
// although the page was put back, and then the right one again. An offset
// reported in that time is looked at only after it, unless a finger moves the page.
const LAYOUT_SETTLE_MS = 500;
var layoutChangedAt = -Infinity;
var settleTimer = null;

function capturePageStart() {
  if (
    readium.isFixedLayout ||
    isScrollModeEnabled() ||
    isVerticalWritingMode()
  ) {
    pageStart = null;
    return;
  }
  const scrollX = window.scrollX;
  if (pageStart) {
    // WebKit moves the offset by itself when the text gets shorter, and
    // reports that scroll before the new layout is observed. That is not the
    // reader turning the page.
    if (pageStart.layout !== layoutKey()) {
      return;
    }
    if (Math.abs(pageStart.scrollX - scrollX) < 1) {
      return;
    }
    const wait = layoutChangedAt + LAYOUT_SETTLE_MS - performance.now();
    if (wait > 0) {
      clearTimeout(settleTimer);
      settleTimer = setTimeout(capturePageStart, wait);
      return;
    }
  }
  // Past the last page. When the text gets shorter, WebKit can report the old
  // offset once more after the page was put back.
  const { scrollWidth } = document.scrollingElement;
  if (Math.abs(scrollX) > scrollWidth - window.innerWidth + 1) {
    return;
  }
  // In the middle of a page turn.
  const pageOffset = Math.abs(scrollX) % window.innerWidth;
  if (pageOffset > 1 && pageOffset < window.innerWidth - 1) {
    return;
  }
  pendingMove = null;
  const range = firstRangeOnPage();
  pageStart = range ? { range, scrollX, layout: layoutKey() } : null;
}

function recapturePageStart() {
  pageStart = null;
  capturePageStart();
}

// An animated move of the reader's that has not landed. The page on the screen
// is then not the reader's place, so a new layout makes the move again, at
// once, instead of putting that page back.
var pendingMove = null;

// `repeat` makes the same move without animation, any number of times.
function didMove(animated, repeat) {
  if (!animated || !repeat) {
    pendingMove = null;
    recapturePageStart();
    return;
  }
  const move = { repeat };
  pendingMove = move;
  // Longer than WebKit's scroll animation, whose end is not reported. The frame
  // lets a layout that took longer than that be observed first.
  setTimeout(() => {
    requestAnimationFrame(() => {
      setTimeout(() => {
        if (pendingMove === move) {
          pendingMove = null;
        }
      });
    });
  }, 1000);
}

// The reader's finger takes over from an animated move once it drags. The page's
// own scrolling cancels the touch.
for (const type of ["touchmove", "touchcancel"]) {
  window.addEventListener(
    type,
    () => {
      pendingMove = null;
      // An offset reported from here on is the reader's.
      layoutChangedAt = -Infinity;
    },
    { passive: true, capture: true }
  );
}

// Scrolls by one page, `offset` being its signed width.
export function turnPage(offset, animated) {
  const previous = pendingMove;
  // The turn is from the reader's page, which a layout not yet observed may
  // have moved to another offset.
  if (!previous && pageStart && pageStart.layout !== layoutKey()) {
    restorePageStart();
  }
  const from = pageStart;
  // Where the turn starts if there is no text to find it by.
  const fromShare = window.scrollX / document.scrollingElement.scrollWidth;
  window.scrollBy({ left: offset, behavior: animated ? "smooth" : "instant" });
  didMove(animated, () => {
    if (previous) {
      previous.repeat();
    } else {
      pageStart = from;
      if (!restorePageStart()) {
        const { scrollWidth } = document.scrollingElement;
        const page = Math.round((fromShare * scrollWidth) / window.innerWidth);
        document.scrollingElement.scrollLeft = page * window.innerWidth;
      }
    }
    document.scrollingElement.scrollLeft +=
      Math.sign(offset) * window.innerWidth;
    recapturePageStart();
  });
}

function restorePageStart() {
  if (
    !pageStart ||
    !pageStart.range.startContainer.isConnected ||
    isScrollModeEnabled()
  ) {
    return false;
  }
  const rect = pageStart.range.getClientRects()[0];
  if (!rect) {
    return false;
  }
  document.scrollingElement.scrollLeft = pageOffsetOfRect(rect);
  pageStart.scrollX = window.scrollX;
  pageStart.layout = layoutKey();
  return true;
}

// The offset of the page a rect starts on. Rounded down also for right-to-left
// text, whose offsets are negative: page n spans from -n * width to
// -(n - 1) * width. A glyph can start a fraction of a pixel before its page.
function pageOffsetOfRect(rect) {
  const pageWidth = window.innerWidth;
  return Math.floor((rect.left + window.scrollX + 1) / pageWidth) * pageWidth;
}

function firstRangeOnPage() {
  const x = isRTL() ? window.innerWidth - 1 : 1;
  for (let y = 1; y < window.innerHeight; y += 8) {
    const range = rangeAtCaret(document.caretRangeFromPoint(x, y));
    const rect = range?.getClientRects()[0];
    if (rect && rect.left >= -1 && rect.left < window.innerWidth) {
      return range;
    }
  }
  return null;
}

// The first rendered character, or the element such as an image, at or after a
// caret position.
function rangeAtCaret(caret) {
  if (!caret) {
    return null;
  }
  const range = document.createRange();
  let node = caret.startContainer;
  let offset = caret.startOffset;
  if (node.nodeType !== Node.TEXT_NODE) {
    if (!node.childNodes[offset]) {
      return null;
    }
    range.selectNode(node.childNodes[offset]);
    return range;
  }
  // At the start of a line WebKit can answer with the end of the text before
  // it, so the search goes on into the texts that follow.
  const texts = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  texts.currentNode = node;
  for (; node; node = texts.nextNode(), offset = 0) {
    const index = node.data.slice(offset).search(/\S/);
    if (index < 0) {
      continue;
    }
    range.setStart(node, offset + index);
    range.setEnd(node, offset + index + 1);
    if (range.getClientRects().length > 0) {
      return range;
    }
  }
  return null;
}

/**
 * Having an odd number of columns when displaying two columns per screen causes snapping and page
 * turning issues. To fix this, we insert a blank virtual column at the end of the resource.
 */
function appendVirtualColumnIfNeeded() {
  const id = "readium-virtual-page";
  var virtualCol = document.getElementById(id);
  if (isScrollModeEnabled() || getColumnCountPerScreen() != 2) {
    virtualCol?.remove();
  } else {
    var documentWidth = document.scrollingElement.scrollWidth;
    var pageWidth = window.innerWidth;
    var colCount = documentWidth / pageWidth;
    var hasOddColCount = (Math.round(colCount * 2) / 2) % 1 > 0.1;
    if (hasOddColCount) {
      if (virtualCol) {
        virtualCol.remove();
      } else {
        virtualCol = document.createElement("div");
        virtualCol.setAttribute("id", id);
        virtualCol.style.breakBefore = "column";
        virtualCol.innerHTML = "&#8203;"; // zero-width space
        document.body.appendChild(virtualCol);
      }
    }
  }
}

var lastKnownProgressions;
var ticking = false;

/**
 * First and last progressions in range [0 - 1].
 * Expects an object {first, last}
 */
function notifyProgressions(progressions) {
  capturePageStart();
  webkit.messageHandlers.progressionChanged.postMessage(progressions);
}

window.addEventListener("scroll", onScroll);

function onScroll() {
  if (readium.isFixedLayout) {
    return;
  }

  let root = document.scrollingElement;
  if (isScrollModeEnabled() && !isVerticalWritingMode()) {
    const scrollY = window.scrollY;
    const viewportHeight = window.innerHeight;
    const totalContentHeight = root.scrollHeight;
    lastKnownProgressions = {
      first: scrollY / totalContentHeight,
      last: (scrollY + viewportHeight) / totalContentHeight,
    };
  } else {
    let scrollX = window.scrollX;
    const viewportWidth = window.innerWidth;
    const totalContentWidth = root.scrollWidth;

    if (isRTL()) {
      scrollX = Math.abs(scrollX);
    }
    lastKnownProgressions = {
      first: scrollX / totalContentWidth,
      last: (scrollX + viewportWidth) / totalContentWidth,
    };
  }

  // Window is hidden
  if (root.scrollWidth === 0 || root.scrollHeight === 0) {
    return;
  }

  if (!ticking) {
    window.requestAnimationFrame(function () {
      notifyProgressions(lastKnownProgressions);
      ticking = false;
    });
  }
  ticking = true;
}

document.addEventListener(
  "selectionchange",
  debounce(50, function () {
    webkit.messageHandlers.selectionChanged.postMessage(getCurrentSelection());
  })
);

export function getColumnCountPerScreen() {
  return parseInt(
    window
      .getComputedStyle(document.documentElement)
      .getPropertyValue("column-count")
  );
}

export function isScrollModeEnabled() {
  const style = document.documentElement.style;
  return style.getPropertyValue("--USER__view").trim() == "readium-scroll-on";
}

export function isVerticalWritingMode() {
  const writingMode = window
    .getComputedStyle(document.documentElement)
    .getPropertyValue("writing-mode");
  return writingMode.startsWith("vertical");
}

export function isRTL() {
  const style = window.getComputedStyle(document.documentElement);
  return (
    style.getPropertyValue("direction") == "rtl" ||
    style.getPropertyValue("writing-mode") == "vertical-rl"
  );
}

// Scroll to the given TagId in document and snap.
export function scrollToId(id, animated) {
  let element = document.getElementById(id);
  if (!element) {
    return false;
  }

  scrollToRect(firstRect(element), animated, () => scrollToId(id, false));
  return true;
}

// Position must be in the range [0 - 1], 0-100%.
export function scrollToPosition(position, dir, animated) {
  if (position < 0 || position > 1) {
    console.error(
      `Expected a valid progression in scrollToPosition, got ${position}`
    );
    return;
  }

  if (isScrollModeEnabled()) {
    if (!isVerticalWritingMode()) {
      let offset = document.scrollingElement.scrollHeight * position;
      scrollTo({ top: offset, animated });
    } else {
      let offset = document.scrollingElement.scrollWidth * position;
      scrollTo({ left: -offset, animated });
    }
  } else {
    var documentWidth = document.scrollingElement.scrollWidth;
    var factor = dir == "rtl" ? -1 : 1;
    let offset = documentWidth * position * factor;
    scrollTo({
      left: snapOffset(offset),
      animated,
      repeat: () => scrollToPosition(position, dir, false),
    });
  }
}

// Scrolls to the first occurrence of the given text snippet.
//
// The expected text argument is a Locator object, as defined here:
// https://readium.org/architecture/models/locators/
export function scrollToLocator(locator, animated) {
  let range = rangeFromLocator(locator);
  if (!range) {
    return false;
  }
  return scrollToRange(range, animated);
}

function scrollToRange(range, animated) {
  return scrollToRect(firstRect(range), animated, () =>
    scrollToRange(range, false)
  );
}

// Where an element or a range starts. Its bounding box starts on its last page
// when right-to-left text runs over several.
function firstRect(target) {
  return target.getClientRects()[0] ?? target.getBoundingClientRect();
}

function scrollToRect(rect, animated, repeat) {
  if (isScrollModeEnabled()) {
    scrollTo({ top: rect.top + window.scrollY, animated });
  } else {
    const left = pageOffsetOfRect(rect);
    const isOnPage = Math.abs(left - window.scrollX) < 1;
    // A page that has just come on the screen is not held yet.
    const isHeld =
      pageStart?.layout === layoutKey() &&
      Math.abs(pageStart.scrollX - window.scrollX) < 1;
    if (isOnPage && isHeld) {
      // Nothing moves, so the held text stays the reader's place. Asking for a
      // scroll ends an animated one that has only started.
      document.scrollingElement.scrollTo({ left, behavior: "instant" });
      pendingMove = null;
    } else {
      scrollTo({ left, animated, repeat });
    }
  }

  return true;
}

// Returns false if the page is already at the left-most scroll offset.
export function scrollLeft(dir, animated) {
  var isRTL = dir == "rtl";
  var documentWidth = document.scrollingElement.scrollWidth;
  var pageWidth = window.innerWidth;
  var offset = window.scrollX - pageWidth;
  var minOffset = isRTL ? -(documentWidth - pageWidth) : 0;
  return scrollToOffset(Math.max(offset, minOffset), animated);
}

// Returns false if the page is already scrolled at the right-most scroll
// offset.
export function scrollRight(dir, animated) {
  var isRTL = dir == "rtl";
  var documentWidth = document.scrollingElement.scrollWidth;
  var pageWidth = window.innerWidth;
  var offset = window.scrollX + pageWidth;
  var maxOffset = isRTL ? 0 : documentWidth - pageWidth;
  return scrollToOffset(Math.min(offset, maxOffset), animated);
}

// Scrolls to the given left offset.
// Returns false if the page scroll position is already close enough to the given offset.
function scrollToOffset(offset, animated) {
  var currentOffset = window.scrollX;
  var pageWidth = window.innerWidth;

  // In some case the scrollX cannot reach the position respecting to innerWidth
  var diff = Math.abs(currentOffset - offset) / pageWidth;
  var moved = diff > 0.01;

  if (moved) {
    scrollTo({ left: offset, animated });
  }

  return moved;
}

// Scrolls to the given position.
function scrollTo({ left, top, animated, repeat } = {}) {
  document.scrollingElement.scrollTo({
    left,
    top,
    behavior: animated ? "smooth" : "instant",
  });
  didMove(animated, repeat);
}

// Snap the offset to the screen width (page width).
function snapOffset(offset) {
  const delta = isRTL() ? -1 : 1;
  const value = offset + delta;
  return value - (value % window.innerWidth);
}

function snapCurrentPosition() {
  if (isScrollModeEnabled()) {
    return;
  }
  var currentOffset = window.scrollX;
  var currentOffsetSnapped = snapOffset(currentOffset + 1);

  document.scrollingElement.scrollLeft = currentOffsetSnapped;
}

export function rangeFromLocator(locator) {
  try {
    let locations = locator.locations;
    let text = locator.text;
    if (text && text.highlight) {
      var root;
      if (locations && locations.cssSelector) {
        root = document.querySelector(locations.cssSelector);
      }
      if (!root) {
        root = document.body;
      }

      let anchor = new TextQuoteAnchor(root, text.highlight, {
        prefix: text.before,
        suffix: text.after,
      });

      return anchor.toRange();
    }

    if (locations) {
      var element = null;

      if (!element && locations.cssSelector) {
        element = document.querySelector(locations.cssSelector);
      }

      if (!element && locations.fragments) {
        for (const htmlId of locations.fragments) {
          element = document.getElementById(htmlId);
          if (element) {
            break;
          }
        }
      }

      if (element) {
        let range = document.createRange();
        range.setStartBefore(element);
        range.setEndAfter(element);
        return range;
      }
    }
  } catch (e) {
    logError(e);
  }

  return null;
}

/// User Settings.

export function setCSSProperties(properties) {
  for (const name in properties) {
    setProperty(name, properties[name]);
  }
}

// For setting user setting.
export function setProperty(key, value) {
  if (value === null) {
    removeProperty(key);
  } else {
    var root = document.documentElement;
    // The `!important` annotation is added with `setProperty()` because if
    // it's part of the `value`, it will be ignored by the Web View.
    root.style.setProperty(key, value, "important");
  }
}

// For removing user setting.
export function removeProperty(key) {
  var root = document.documentElement;

  root.style.removeProperty(key);
}

/// Toolkit

function debounce(delay, func) {
  var timeout;
  return function () {
    var self = this;
    var args = arguments;
    function callback() {
      func.apply(self, args);
      timeout = null;
    }
    clearTimeout(timeout);
    timeout = setTimeout(callback, delay);
  };
}

export function log() {
  var message = Array.prototype.slice.call(arguments).join(" ");
  webkit.messageHandlers.log.postMessage(message);
}

export function logErrorMessage(msg) {
  logError(new Error(msg));
}

export function logError(e) {
  webkit.messageHandlers.logError.postMessage({
    message: e.message,
  });
}
