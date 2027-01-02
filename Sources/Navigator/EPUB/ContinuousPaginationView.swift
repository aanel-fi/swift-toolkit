//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumShared
import UIKit

/// A vertical pagination container used in continuous scroll mode.
final class ContinuousPaginationView: UIView, Loggable, PaginationContainerView {
    weak var delegate: PaginationViewDelegate?

    private(set) var pageCount: Int = 0
    private(set) var currentIndex: Int = 0
    private(set) var loadedViews: [Int: UIView & PageView] = [:]

    var currentView: (UIView & PageView)? {
        loadedViews[currentIndex]
    }

    var viewportRect: CGRect {
        CGRect(origin: scrollView.contentOffset, size: scrollView.bounds.size)
    }

    private let preloadPreviousPositionCount: Int
    private let preloadNextPositionCount: Int
    private let scrollView = UIScrollView()

    private var estimatedPageHeight: CGFloat {
        max(scrollView.bounds.height, bounds.height, 1)
    }

    private var pageHeights: [CGFloat] = []

    // aanel: measured page heights survive a container swap. A Sivut->Rulla
    // flip rebuilds this container with every height back at the estimate;
    // as real heights arrive one by one the content reflows — each arrival a
    // visible jump (device-reported "3-5 jumps" on flip-back, 2026-08-07).
    // The navigator harvests the outgoing instance's heights and seeds the
    // next one, so the first positioning starts from the real geometry.
    var aanelMeasuredHeights: [CGFloat] { pageHeights }
    private var aanelSeededHeights: [CGFloat]?

    func aanelSeedHeights(_ heights: [CGFloat]) {
        aanelSeededHeights = heights
    }

    // aanel: reloadAtIndex can run BEFORE the first layout pass, seeding the
    // whole array with a degenerate estimate (bounds height 0 → 1pt) that
    // never self-corrects for spreads outside the preload window. Every far
    // cross-chapter target then computes near y=0 — "the follow lands on the
    // cover". Treat degenerate entries as unknown and re-estimate with the
    // CURRENT viewport height.
    private func pageHeight(at index: Int) -> CGFloat {
        let stored = pageHeights.getOrNil(index) ?? 0
        return stored > 1 ? stored : estimatedPageHeight
    }
    private var loadingIndexQueue: [Int] = []
    private var onViewLoadedCallbacks: [Int: CompletionList] = [:]
    private var readyViewIndices: Set<Int> = []
    private var loadPagesTask: Task<Void, Never>?
    private var pendingReloadNavigationTask: Task<Void, Never>?

    private var scrollAnimationContinuation: CheckedContinuation<Void, Never>?
    private var isAdjustingContentOffset = false

    // aanel-settle-continuous-begin: state for the gesture-gated centre
    // tracking (resume-preview marker + scroll-detach events). Mirrors the
    // per-spread emitter that non-continuous scroll mode uses.
    private var aanelSettleWorkItem: DispatchWorkItem?
    private var aanelLastMoveEmitAt: TimeInterval = 0
    // aanel-settle-continuous-end

    // aanel: throttle state for scroll-driven location updates. Every scroll
    // frame fires scrollViewDidScroll; forwarding each one to
    // paginationViewDidUpdateViews recomputes the current location and
    // notifies the delegate (→ a JS bridge event per changed location) at up
    // to 60Hz. Leading + trailing throttle: emit at most every 0.2s while
    // scrolling, plus one trailing emit after the last frame so the final
    // resting position is always captured.
    private var aanelLastLocationEmitAt: TimeInterval = 0
    private var aanelTrailingLocationWorkItem: DispatchWorkItem?

    // aanel: set when a user touch interrupts an in-flight programmatic
    // scroll animation — goToIndex's convergence loop checks it to stop
    // fighting the user.
    private var aanelUserInterrupted = false

    // aanel-drift-glide: slow eased recenter for drift the deadband would
    // otherwise let accumulate (see goToIndex). Lives entirely OUTSIDE the
    // scrollAnimationContinuation protocol: nothing awaits it, it never fires
    // scrollViewDidEndScrollingAnimation, and it is cancelled (frozen in
    // place) by any user touch, any new navigation, or any direct
    // contentOffset write — it must never fight the user or a real jump.
    private var aanelDriftGlideAnimator: UIViewPropertyAnimator?

    // aanel-top-line: the line the reader's place is kept on when the text
    // re-wraps (a new window size or font size, an image that arrives late).
    // `y` is its offset in the page, as laid out in `pageHeights`, and
    // `screenY` its distance from the top of the viewport, as a share of the
    // viewport's height: what covers the top grows with it. Captured where the
    // reader comes to rest and never re-captured by a re-wrap, so repeated size
    // changes do not add up to a drift.
    private struct AanelTopLine {
        let index: Int
        var y: CGFloat
        var screenY: CGFloat
    }

    /// See `EPUBNavigatorViewController.Configuration.aanelContinuousReadingTop`.
    private let aanelReadingTop: CGFloat
    private var aanelTopLine: AanelTopLine?
    private var aanelTopLineIsStale = true
    private var aanelLaidOutSize: CGSize = .zero

    var isScrollEnabled: Bool {
        didSet { scrollView.isScrollEnabled = isScrollEnabled }
    }

    init(
        frame: CGRect,
        preloadPreviousPositionCount: Int,
        preloadNextPositionCount: Int,
        isScrollEnabled: Bool,
        aanelReadingTop: CGFloat = 0
    ) {
        self.aanelReadingTop = min(max(aanelReadingTop, 0), 1)
        self.preloadPreviousPositionCount = preloadPreviousPositionCount
        self.preloadNextPositionCount = preloadNextPositionCount
        self.isScrollEnabled = isScrollEnabled

        super.init(frame: frame)

        scrollView.delegate = self
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.flexibleHeight, .flexibleWidth]
        scrollView.alwaysBounceHorizontal = false
        scrollView.alwaysBounceVertical = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.isScrollEnabled = isScrollEnabled
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        addSubview(scrollView)

        // Keep the same content-inset behavior as PaginationView across iOS versions.
        insertSubview(UIView(frame: .zero), at: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        guard pageCount > 0 else {
            scrollView.contentSize = bounds.size
            return
        }

        // aanel-top-line: UIKit moves the content offset by itself when a scroll
        // view is resized. That is not the reader moving.
        let wasAdjustingContentOffset = isAdjustingContentOffset
        isAdjustingContentOffset = true
        defer { isAdjustingContentOffset = wasAdjustingContentOffset }

        if scrollView.bounds.size != aanelLaidOutSize {
            aanelCancelDriftGlide()
        }

        let width = scrollView.bounds.width
        var y: CGFloat = 0

        for index in 0 ..< pageCount {
            let height = pageHeight(at: index)
            if let view = loadedViews[index] {
                view.frame = CGRect(x: 0, y: y, width: width, height: height)
            }
            y += height
        }

        scrollView.contentSize = CGSize(width: width, height: max(y, scrollView.bounds.height))
        aanelLaidOutSize = scrollView.bounds.size
        if !aanelHoldTopLine() {
            clampContentOffsetIfNeeded()
        }
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)

        guard newSuperview == nil else {
            return
        }

        loadPagesTask?.cancel()
        pendingReloadNavigationTask?.cancel()
        // aanel-drift-glide: a glide outliving the container would complete
        // ~0.7s later and run updateCurrentIndexFromViewport → setCurrentIndex
        // → loadPages(), resurrecting the page-loading task cancelled on the
        // line above and emitting a locator update from a detached container
        // (under the Two-ReadiumView swap that lands mid mode switch).
        aanelCancelDriftGlide()
        for (_, view) in loadedViews {
            (view as? ContinuousPageView)?.onPreferredHeightChange = nil
            view.removeFromSuperview()
        }
        loadedViews.removeAll()
        onViewLoadedCallbacks.removeAll()
        readyViewIndices.removeAll()
    }

    func reloadAtIndex(
        _ index: Int,
        location: PageLocation,
        pageCount: Int,
        readingProgression: ReadingProgression,
        navigateToLocationAfterReload: Bool
    ) {
        precondition(pageCount >= 1)
        precondition(0 ..< pageCount ~= index)

        self.pageCount = pageCount
        // aanel: prefer heights seeded from the previous container instance
        // (same publication, width, and font — see aanelSeedHeights). The
        // seed is one-shot: a later reload with a changed page count falls
        // back to estimates.
        if let seeded = aanelSeededHeights, seeded.count == pageCount {
            pageHeights = seeded
        } else {
            pageHeights = Array(repeating: estimatedPageHeight, count: pageCount)
        }
        aanelSeededHeights = nil

        loadPagesTask?.cancel()
        pendingReloadNavigationTask?.cancel()
        // aanel-drift-glide: the reload rewrites contentOffset below, into a
        // height space this glide's absolute target predates — an in-flight
        // animator would override that write on its next frame and then
        // resolve to a presentation value from the OLD layout. Freeze first.
        aanelCancelDriftGlide()
        loadingIndexQueue.removeAll()
        onViewLoadedCallbacks.removeAll()
        readyViewIndices.removeAll()
        aanelTopLine = nil
        aanelTopLineIsStale = true

        for (_, view) in loadedViews {
            (view as? ContinuousPageView)?.onPreferredHeightChange = nil
            view.removeFromSuperview()
        }
        loadedViews.removeAll()

        synchronizeLayout()

        currentIndex = index
        scrollView.contentOffset = CGPoint(x: 0, y: yOffset(before: index))

        setCurrentIndex(index)

        guard navigateToLocationAfterReload else {
            return
        }

        pendingReloadNavigationTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            defer {
                // Once cancelled, the property can hold a later reload's task.
                if !Task.isCancelled {
                    self.pendingReloadNavigationTask = nil
                }
            }

            // aanel: goToIndex reports FAILURE for provisional landings
            // (text-anchored locator whose anchor is not yet resolvable on
            // the fresh webview — it lands the coarse estimate first). Retry
            // until the anchor resolves so the reload restore itself
            // finishes exactly on the target sentence; any explicit user
            // navigation cancels this task and supersedes.
            for _ in 0 ..< 12 {
                // Cancelled before it first ran.
                if Task.isCancelled {
                    return
                }
                let landed = await self.goToIndex(
                    index,
                    location: location,
                    options: NavigatorGoOptions(animated: false),
                    // aanel: the mode-switch restore. The navigator captured
                    // this target before the container swap and lands it
                    // itself, so the host issues nothing and observes no
                    // landing — unlabelled, it reaches the host as a user
                    // scroll.
                    cancelPendingReloadNavigation: false,
                    aanelCause: .restore
                )
                if landed || Task.isCancelled {
                    return
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled {
                    return
                }
            }
        }
    }

    func goToIndex(_ index: Int, location: PageLocation, options: NavigatorGoOptions) async -> Bool {
        await goToIndex(index, location: location, options: options, cancelPendingReloadNavigation: true)
    }

    // aanel: `aanelCause` labels the delegate notifications this navigation
    // produces. It defaults to `.unspecified`, so every caller that does not
    // opt in keeps today's behaviour; only the post-swap reload navigation
    // below claims `.restore`.
    private func goToIndex(
        _ index: Int,
        location: PageLocation,
        options: NavigatorGoOptions,
        cancelPendingReloadNavigation: Bool,
        aanelCause: AanelLocationCause = .unspecified
    ) async -> Bool {
        guard 0 ..< pageCount ~= index else {
            return false
        }

        if cancelPendingReloadNavigation {
            pendingReloadNavigationTask?.cancel()
            pendingReloadNavigationTask = nil
        }

        // aanel-drift-glide: a new navigation owns the surface.
        aanelCancelDriftGlide()

        setCurrentIndex(index)
        // aanel: 2s was not enough on device — LCP decryption + a heavy
        // chapter can exceed it, and the old hard-fail made the jump a silent
        // no-op ("unreliable jump controls"). Wait longer, and on timeout fall
        // through to the estimated offset below instead of failing outright: a
        // slightly-off landing beats a dead control.
        let isReady = await waitUntilViewIsLoaded(at: index, timeout: 8.0)
        // A reload's navigation owns the surface only until a jump cancels it.
        if !cancelPendingReloadNavigation, Task.isCancelled {
            return false
        }
        synchronizeLayout()

        if !isReady {
            log(.warning, "Timed out waiting for continuous page \(index); landing on estimated offset for \(location)")
        }

        // aanel-converge: freshly loaded neighbours can re-measure DURING the
        // animated scroll; the compensation in updatePageHeight resumes the
        // waiter, but UIKit's animation keeps running to its old absolute
        // target. Re-resolve and re-target until the landing is stable
        // (heights settle after one or two passes), unless the user grabbed
        // the surface mid-flight — never fight the user.
        let animated = options.animated && !UIAccessibility.isReduceMotionEnabled
        aanelUserInterrupted = false
        var aanelLastTargetY: CGFloat?
        for pass in 0 ..< 3 {
            let nearY: CGFloat? = {
                guard case .locator = location else { return nil }
                let local = scrollView.contentOffset.y + scrollView.bounds.height * 0.45 - yOffset(before: index)
                let pageHeight = self.pageHeight(at: index)
                // Only meaningful when the viewport actually overlaps the
                // target spread — a cross-chapter jump has no proximity prior.
                guard local >= -scrollView.bounds.height, local <= pageHeight + scrollView.bounds.height else { return nil }
                return local
            }()
            let resolved = isReady
                ? await resolvedTargetYOffset(at: index, location: location, viewportHeight: scrollView.bounds.height, nearY: nearY)
                : nil
            if !cancelPendingReloadNavigation, Task.isCancelled {
                return false
            }
            // aanel: a READY page whose text anchor cannot be resolved
            // (markup-heavy sentences, transient layout races, a freshly
            // reloaded webview still settling) and which carries no
            // progression has no meaningful destination — NEVER synthesize a
            // chapter-start landing from `progression nil → 0`. First pass:
            // hold position but report FAILURE so the caller's retry loop
            // re-attempts once the anchor resolves. (Same-spread used to
            // report success here, which silently ended the mode-switch
            // recovery follow as a no-op whenever the anchor missed on the
            // just-reloaded webview — the view then recentred only on the
            // NEXT sentence; device-reported 2026-08-07. A retrying caller
            // is superseded by newer follows via its generation counter, so
            // reporting failure never causes stale movement.) Later passes:
            // an earlier pass already landed a resolved offset — hold.
            if resolved == nil, isReady,
               case let .locator(locator) = location,
               locator.locations.progression == nil {
                if pass > 0 {
                    return true
                }
                return false
            }
            // aanel: a target computed WITHOUT resolving the text anchor
            // (view not ready, or the spread fell back to the coarse
            // progression estimate) is PROVISIONAL for text-anchored
            // locators: land it so the reader is roughly right, but report
            // failure so the caller's retry loop re-attempts and snaps to
            // the anchor-exact position once the webview can resolve it.
            // Without this, mode-switch recovery follows landed the sidecar's
            // chapter-fraction estimate ~200pt low and reported success —
            // the exact landing then waited for the NEXT sentence
            // (device trace 2026-08-07, [AanelCentre] absent on recovery
            // landings).
            let fromAnchor = resolved != nil
                && ((loadedViews[index] as? EPUBSpreadView)?.aanelLastTargetFromAnchor ?? true)
            let textAnchored: Bool = {
                if case let .locator(l) = location, l.text.highlight != nil { return true }
                return false
            }()
            let provisional = textAnchored && !fromAnchor

            // aanel: the page's start and height are read AFTER the resolve's
            // await. A page above that reports its real height during the
            // await moves this page down, and updatePageHeight moves the
            // surface with it; a start read before the await is short by that
            // growth and lands the surface inside the page above.
            let baseOffset = yOffset(before: index)
            let pageHeight = self.pageHeight(at: index)
            let localOffset = resolved
                ?? defaultTargetYOffset(for: location, pageHeight: pageHeight, viewportHeight: scrollView.bounds.height)
            guard localOffset.isFinite else {
                return pass > 0
            }
            // aanel: locator centring lives in the spread's targetYOffset
            // (sentence mass at 50% viewport); resolved offsets arrive final.
            let targetY = clampYOffset(baseOffset + localOffset)
            aanelLastTargetY = targetY

            if abs(scrollView.contentOffset.y - targetY) <= 2 {
                if provisional {
                    updateCurrentIndexFromViewport()
                    delegate?.paginationViewDidUpdateViews(self, aanelCause: aanelCause)
                    return false
                }
                break
            }

            // aanel-deadband: moves smaller than 8% of the viewport never use
            // the discrete jump path — suppresses micro-nudges and the
            // listen-here tap hop, since targets centre the sentence MASS at
            // 50%. A PROVISIONAL target never earns the deadband's success —
            // report failure so the retry refines against the real anchor.
            //
            // aanel-drift-glide: a pure skip let per-sentence advances
            // accumulate up to the full 8% before a visible >8% correction
            // recentred the view — the highlight drifted to ~70% of the
            // viewport and the eventual catch-up read as a jump (device
            // report 2026-08-07, right after a Sivut→Rulla switch). Instead
            // of skipping, correct residual drift of one line or more
            // (≥2.5% viewport) with a SLOW eased glide to the same centred
            // target: judder is abruptness, not motion — a ~0.7s creep reads
            // as teleprompter tracking. Sub-line jitter (same-sentence
            // re-resolutions) stays fully suppressed, and the glide only
            // follows anchor-exact targets on animated navigations.
            if pass == 0, case .locator = location,
               abs(scrollView.contentOffset.y - targetY) < scrollView.bounds.height * 0.08 {
                if !provisional, animated,
                   abs(scrollView.contentOffset.y - targetY) >= scrollView.bounds.height * 0.025 {
                    aanelStartDriftGlide(to: targetY)
                }
                return !provisional
            }

            await setContentOffset(
                CGPoint(x: 0, y: targetY),
                animated: Self.aanelJumpAnimates(
                    distance: targetY - scrollView.contentOffset.y,
                    viewportHeight: scrollView.bounds.height,
                    animated: animated
                )
            )

            if aanelUserInterrupted {
                break
            }

            if provisional {
                updateCurrentIndexFromViewport()
                delegate?.paginationViewDidUpdateViews(self, aanelCause: aanelCause)
                return false
            }
        }
        // aanel: the passes can run out with the surface still away from the
        // target; that is not a landing.
        if !aanelUserInterrupted, let aanelLastTargetY,
           abs(scrollView.contentOffset.y - aanelLastTargetY) > 2 {
            updateCurrentIndexFromViewport()
            delegate?.paginationViewDidUpdateViews(self, aanelCause: aanelCause)
            return false
        }
        updateCurrentIndexFromViewport()
        delegate?.paginationViewDidUpdateViews(self, aanelCause: aanelCause)
        // aanel-settle-programmatic: the gesture-gated centre tracking in
        // scrollViewDidScroll CANNOT fire for a programmatic landing —
        // setContentOffset never sets isDragging/isDecelerating, so it is
        // silent by construction (see the comment there). A TOC/bookmark/
        // search jump therefore never measured the centre at all, and the
        // consumer fell back to a progression read taken at the viewport TOP
        // (updateCurrentIndexFromViewport uses contentOffset.y + 1), which at
        // a chapter start is ~0 — pinning the resume marker to the chapter's
        // FIRST sentence while the centre sat ~700pt lower (measured ce-01).
        //
        // Emitted on the SETTLE channel deliberately: this is an authoritative
        // AT-REST centre (the loop above has finished converging and any
        // animated setContentOffset has been awaited), and consumers gate
        // follow-detach on scrollMove only, never on scrollSettle — so an
        // emission here cannot spuriously detach a listening reader.
        //
        // Placed only on the FINAL landing, never on the `provisional`
        // early-returns above: those are mid-convergence positions the retry
        // loop is about to refine, and emitting them would publish a centre
        // the reader is still moving away from.
        aanelEmitCentreLocator(noteName: "AanelRulla.scrollSettle")
        return true
    }

    func go(to direction: EPUBSpreadView.Direction, options: NavigatorGoOptions, readingProgression: ReadingProgression) async -> Bool {
        let isForward = switch readingProgression {
        case .ltr:
            direction == .right
        case .rtl:
            direction == .left
        }
        let delta = scrollView.bounds.height * (isForward ? 1 : -1)
        let targetY = clampYOffset(scrollView.contentOffset.y + delta)

        guard abs(scrollView.contentOffset.y - targetY) > 0.5 else {
            return false
        }

        await setContentOffset(CGPoint(x: 0, y: targetY), animated: options.animated && !UIAccessibility.isReduceMotionEnabled)
        updateCurrentIndexFromViewport()
        delegate?.paginationViewDidUpdateViews(self, aanelCause: .unspecified)
        return true
    }

    private func setCurrentIndex(_ index: Int) {
        currentIndex = index

        scheduleLoadPage(at: index)
        let lastIndex = scheduleLoadPages(from: index, upToPositionCount: preloadNextPositionCount, direction: .forward)
        let firstIndex = scheduleLoadPages(from: index, upToPositionCount: preloadPreviousPositionCount, direction: .backward)

        for (loadedIndex, view) in loadedViews {
            guard firstIndex ... lastIndex ~= loadedIndex else {
                (view as? ContinuousPageView)?.onPreferredHeightChange = nil
                view.removeFromSuperview()
                loadedViews.removeValue(forKey: loadedIndex)
                readyViewIndices.remove(loadedIndex)
                continue
            }
        }

        loadPages()
    }

    private func loadPages() {
        loadPagesTask?.cancel()
        loadPagesTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.loadNextPage()
            // aanel: a preload window finished building. Fork-driven and
            // routinely at idle, minutes after open — see AanelLocationCause.
            self.delegate?.paginationViewDidUpdateViews(self, aanelCause: .settle)
        }
    }

    private func loadNextPage() async {
        guard let index = loadingIndexQueue.popFirst() else {
            return
        }

        if loadedViews[index] == nil, let view = delegate?.paginationView(self, pageViewAtIndex: index) {
            loadedViews[index] = view
            scrollView.addSubview(view)
            bindContinuousPageViewCallbacks(view, index: index)
            synchronizeLayout()
        }

        guard let view = loadedViews[index] else {
            return
        }

        await view.go(to: .start, animated: false)
        updatePageHeight(at: index)
        synchronizeLayout()
        readyViewIndices.insert(index)
        aanelCaptureTopLineIfNeeded()
        onViewLoadedCallbacks[index]?.complete()
        onViewLoadedCallbacks[index] = nil

        await loadNextPage()
    }

    private func bindContinuousPageViewCallbacks(_ view: UIView & PageView, index: Int) {
        guard let view = view as? (UIView & ContinuousPageView) else {
            return
        }

        view.onPreferredHeightChange = { [weak self] in
            DispatchQueue.main.async {
                self?.updatePageHeight(at: index)
            }
        }
    }

    /// aanel r17: how far to shift `contentOffset` when a page's height
    /// changes, so the text the reader is looking at does not move.
    ///
    /// **Only the part of the page ABOVE the viewport displaces the reader.**
    /// Until r17 this shifted by the WHOLE page's delta whenever the page began
    /// above the viewport top — which is true the moment the reader is anywhere
    /// inside it, not only past it. So a reflow of the page being read pushed
    /// the reader FORWARD by the delta belonging to the text below them, and
    /// the over-shift is largest near the START of a page, where almost all of
    /// the growth is below:
    ///
    ///     depth into page   shipped   correct   over-shift
    ///               10%      1000pt     100pt       900pt
    ///               50%      1000pt     500pt       500pt
    ///               95%      1000pt     950pt        50pt
    ///
    /// (a +25% font step on a 4000pt page). A page entirely above the viewport
    /// still takes the full delta, and one entirely below still takes none —
    /// the two cases r16 and earlier got right are unchanged, by construction.
    static func aanelHeightCompensationShift(
        pageMinY: CGFloat,
        viewportMinY: CGFloat,
        oldHeight: CGFloat,
        newHeight: CGFloat
    ) -> CGFloat {
        guard oldHeight > 0 else { return 0 }
        let above = viewportMinY - pageMinY
        guard above > 0 else { return 0 }
        let fraction = min(above / oldHeight, 1)
        return (newHeight - oldHeight) * fraction
    }

    /// aanel: whether a jump of `distance` scrolls with animation. A target
    /// more than two screens away lands without it. A long animated scroll
    /// moves the window through the pages on its way, which can unload the
    /// target, and its frames write over the offset moves `updatePageHeight`
    /// makes for pages above that re-measure in flight, so it ends past the
    /// target.
    static func aanelJumpAnimates(distance: CGFloat, viewportHeight: CGFloat, animated: Bool) -> Bool {
        animated && abs(distance) <= viewportHeight * 2
    }

    private func updatePageHeight(at index: Int) {
        guard let view = loadedViews[index] else {
            return
        }

        let oldHeight = pageHeight(at: index)
        let newHeight: CGFloat = {
            guard let view = view as? (UIView & ContinuousPageView) else {
                return oldHeight
            }
            return max(view.preferredHeight(for: scrollView.bounds.width), 1)
        }()

        // aanel-top-line: the page can move the line without changing height.
        let newTopLineY: CGFloat? = {
            guard
                let line = aanelTopLine, line.index == index,
                let y = (view as? ContinuousPageView)?.aanelTopLineY,
                abs(y - line.y) > 0.5
            else {
                return nil
            }
            return y
        }()

        guard newTopLineY != nil || abs(newHeight - oldHeight) > 0.5 else {
            aanelCaptureTopLineIfNeeded()
            return
        }

        // A glide is frozen while the held line still describes the old layout.
        if let line = aanelHeldTopLine, index <= line.index {
            aanelCancelDriftGlide()
        }

        let pageMinY = yOffset(before: index)
        let viewportMinY = viewportRect.minY
        let isLineHeld = aanelHeldTopLine != nil
        pageHeights[index] = newHeight
        if let newTopLineY {
            aanelTopLine?.y = newTopLineY
        }

        // aanel r17: shift by the part of the page that is ABOVE the viewport,
        // not by the whole page's delta. See
        // `aanelHeightCompensationShift` for why the difference is the bug.
        // Only while no line is held: `layoutSubviews` puts a held line back.
        let aanelShift = isLineHeld ? 0 : Self.aanelHeightCompensationShift(
            pageMinY: pageMinY,
            viewportMinY: viewportMinY,
            oldHeight: oldHeight,
            newHeight: newHeight
        )
        if aanelShift != 0 {
            isAdjustingContentOffset = true
            // aanel: a direct contentOffset write does NOT cancel an in-flight
            // animated setContentOffset: its later frames write over this
            // shift. Resume the waiter here so goToIndex re-targets now
            // instead of waiting for the stale animation to end; if that
            // animation never reports its end, the waiter would never resume
            // and the navigator would stay in .jumping.
            scrollAnimationContinuation?.resume()
            scrollAnimationContinuation = nil
            // aanel-drift-glide: while the animator owns contentOffset a
            // direct write would be swallowed by the next animation frame,
            // and the glide's absolute target is stale once content above
            // the viewport changed height — freeze it; the next follow
            // recentres.
            aanelCancelDriftGlide()
            scrollView.contentOffset.y += aanelShift
            isAdjustingContentOffset = false
        }
        if !isLineHeld {
            aanelTrackTopLine()
        }

        synchronizeLayout()
        aanelCaptureTopLineIfNeeded()
        // aanel: the height re-resolution. Fires whenever a WebView finishes
        // loading and reports a real height, which happens at idle while
        // chapters preload as well as during navigation. Compensating for it
        // moves the surface under a stationary reader — a settle, never a
        // user scroll.
        delegate?.paginationViewDidUpdateViews(self, aanelCause: .settle)
    }

    /// aanel-top-line: the line, while the page that follows it is loaded. After
    /// a scroll or a jump that took it off the screen it says nothing about the
    /// text the reader sees, so it is not held until a new one is captured.
    private var aanelHeldTopLine: AanelTopLine? {
        guard
            let line = aanelTopLine,
            (loadedViews[line.index] as? ContinuousPageView)?.aanelTopLineY != nil,
            !aanelTopLineIsStale || (-0.001 ... 1).contains(line.screenY)
        else {
            return nil
        }
        return line
    }

    /// aanel-top-line: records where on the screen the line is now.
    private func aanelTrackTopLine() {
        if let line = aanelTopLine {
            let y = yOffset(before: line.index) + line.y - scrollView.contentOffset.y
            // Not the current bounds: a new size stops a glide before its layout.
            aanelTopLine?.screenY = y / max(aanelLaidOutSize.height, 1)
        }
    }

    /// aanel-top-line: puts the held line back at its place on the screen.
    /// Returns false when no line is held.
    private func aanelHoldTopLine() -> Bool {
        guard let line = aanelHeldTopLine else {
            return false
        }
        let y = clampYOffset(yOffset(before: line.index) + line.y - line.screenY * scrollView.bounds.height)
        guard abs(y - scrollView.contentOffset.y) > 0.5 else {
            return true
        }

        // Same conflicts with a running animation as in `updatePageHeight`.
        scrollAnimationContinuation?.resume()
        scrollAnimationContinuation = nil
        aanelCancelDriftGlide()
        // Freezing a glide records a new place for the line; `y` is for this one.
        aanelTopLine = line
        let wasAdjustingContentOffset = isAdjustingContentOffset
        isAdjustingContentOffset = true
        scrollView.contentOffset.y = y
        isAdjustingContentOffset = wasAdjustingContentOffset
        return true
    }

    /// aanel-top-line: takes the first line below the reading top as the one to hold,
    /// from the first visible page that has one, if the surface has scrolled
    /// since the last capture.
    private func aanelCaptureTopLineIfNeeded(from firstIndex: Int = 0) {
        // Before the layout for a new size, UIKit may have moved the offset.
        guard aanelTopLineIsStale, scrollView.bounds.size == aanelLaidOutSize else {
            return
        }
        let offset = scrollView.contentOffset.y
        let readingTop = offset + aanelReadingTop * scrollView.bounds.height
        let visible = loadedViews.keys.sorted().first { index in
            let minY = yOffset(before: index)
            return index >= firstIndex
                && minY < offset + scrollView.bounds.height
                && minY + pageHeight(at: index) > readingTop
        }
        guard
            let index = visible,
            readyViewIndices.contains(index),
            let view = loadedViews[index] as? (UIView & ContinuousPageView),
            // A page that has measured itself again but is not laid out yet
            // would be searched at the wrong offset.
            abs(max(view.preferredHeight(for: scrollView.bounds.width), 1) - pageHeight(at: index)) <= 0.5
        else {
            return
        }

        let pageMinY = yOffset(before: index)
        view.aanelCaptureTopLine(
            from: max(readingTop - pageMinY, 0),
            to: offset - pageMinY + scrollView.bounds.height
        ) { [weak self, weak view] capture in
            guard let self, let view, loadedViews[index] === view else {
                return
            }
            switch capture {
            case .refused:
                break
            case .noLine:
                aanelCaptureTopLineIfNeeded(from: index + 1)
            case let .line(y):
                aanelTopLine = AanelTopLine(index: index, y: y, screenY: 0)
                aanelTrackTopLine()
                // A scroll since the request needs a capture of its own.
                aanelTopLineIsStale = abs(scrollView.contentOffset.y - offset) > 0.5
            }
        }
    }

    // aanel: lets the navigator skip the pre-jump window rebuild when the
    // target spread's view is already built (see the go(to:) anchored-jump
    // path — rebuilding on every sentence follow caused visible churn).
    func isViewReady(at index: Int) -> Bool {
        readyViewIndices.contains(index)
    }

    private func waitUntilViewIsLoaded(at index: Int, timeout: TimeInterval = 2.0) async -> Bool {
        guard !readyViewIndices.contains(index) else {
            return true
        }

        let sleepNanoseconds: UInt64 = 50_000_000
        let timeoutNanoseconds = UInt64(max(timeout, 0) * 1_000_000_000)
        let maxAttempts = max(Int(timeoutNanoseconds / sleepNanoseconds), 1)

        for _ in 0 ..< maxAttempts {
            if readyViewIndices.contains(index) {
                return true
            }
            try? await Task.sleep(nanoseconds: sleepNanoseconds)
        }

        let isReady = readyViewIndices.contains(index)
        if !isReady {
            log(.warning, "Continuous page \(index) did not finish loading within \(timeout)s")
        }
        return isReady
    }

    private func synchronizeLayout() {
        setNeedsLayout()
        layoutIfNeeded()
    }

    private func targetYOffset(at index: Int, location: PageLocation, viewportHeight: CGFloat, nearY: CGFloat?) async -> CGFloat? {
        guard let view = loadedViews[index] as? (UIView & ContinuousPageView) else {
            return nil
        }
        return await view.targetYOffset(for: location, viewportHeight: viewportHeight, nearY: nearY)
    }

    private func resolvedTargetYOffset(at index: Int, location: PageLocation, viewportHeight: CGFloat, nearY: CGFloat?) async -> CGFloat? {
        let attemptCount: Int = {
            guard case let .locator(locator) = location else {
                return 1
            }
            return (locator.locations.progression == nil) ? 6 : 1
        }()

        for attempt in 0 ..< attemptCount {
            if let offset = await targetYOffset(at: index, location: location, viewportHeight: viewportHeight, nearY: nearY), offset.isFinite {
                return offset
            }

            guard attempt < attemptCount - 1 else {
                break
            }

            synchronizeLayout()
            try? await Task.sleep(seconds: 0.05)
        }

        return nil
    }

    private func defaultTargetYOffset(for location: PageLocation, pageHeight: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        switch location {
        case .start:
            return 0
        case .end:
            return max(pageHeight - viewportHeight, 0)
        case let .locator(locator):
            // aanel: a text-anchored locator without progression has NO
            // estimable destination — returning 0 here synthesized
            // chapter-start jumps whenever the load-wait timed out (e.g. the
            // follow-back chip racing a just-reloaded window). Return NaN so
            // goToIndex fails the navigation and the caller's retry loop
            // re-attempts once the spread is ready. Progression estimates are
            // centred like resolved targets.
            guard let progression = locator.locations.progression else {
                return .nan
            }
            // aanel r16: centred only for a text anchor that did not resolve.
            // A position locator's progression names the viewport TOP, and
            // centring it lands the reader half a viewport early — see
            // `EPUBReflowableSpreadView.aanelProgressionFallbackYOffset`.
            let centred = locator.text.highlight != nil
            return max(0, pageHeight * progression - (centred ? viewportHeight * 0.5 : 0))
        }
    }

    // aanel-drift-glide: gentle catch-up for deadband-suppressed drift.
    // UIViewPropertyAnimator drives contentOffset directly, so every frame
    // goes through scrollViewDidScroll with isDragging false — the throttled
    // location updates follow the glide and the gesture-gated settle/move
    // emitters stay silent, exactly like an animated setContentOffset.
    private func aanelStartDriftGlide(to targetY: CGFloat) {
        aanelCancelDriftGlide()
        let animator = UIViewPropertyAnimator(duration: 0.7, curve: .easeInOut) { [weak self] in
            self?.scrollView.contentOffset = CGPoint(x: 0, y: targetY)
        }
        animator.addCompletion { [weak self] position in
            guard let self, position == .end else { return }
            self.aanelDriftGlideAnimator = nil
            // One authoritative update at rest, matching the goTo
            // completion paths.
            self.updateCurrentIndexFromViewport()
            self.delegate?.paginationViewDidUpdateViews(self, aanelCause: .unspecified)
        }
        aanelDriftGlideAnimator = animator
        animator.startAnimation()
    }

    // aanel-drift-glide: freeze in place. stopAnimation(true) leaves the
    // presentation value as the model value and never calls the completion.
    //
    // Writing that value back into the model contentOffset fires
    // scrollViewDidScroll SYNCHRONOUSLY, so a cancel is a direct contentOffset
    // write like any other in this file and needs the same isAdjusting
    // suppression: cancelling against a half-rebuilt container (reloadAtIndex
    // has reset pageHeights while loadedViews/currentIndex/contentOffset are
    // still the old layout's; willMove has just torn the views down) let the
    // re-entrant updateCurrentIndexFromViewport resolve a stale offset against
    // a fresh height table and setCurrentIndex/loadPages build a window that
    // was discarded moments later — main-thread churn that showed up as a
    // transient blank across a mode switch. Guarding here rather than at the
    // call sites keeps every present and future cancel safe by construction.
    // Save/restore instead of forcing false, so a cancel nested inside an
    // existing adjustment (updatePageHeight, clampContentOffsetIfNeeded) does
    // not re-enable the delegate for the remainder of the enclosing block.
    private func aanelCancelDriftGlide() {
        guard let animator = aanelDriftGlideAnimator else {
            return
        }
        aanelDriftGlideAnimator = nil
        let wasAdjustingContentOffset = isAdjustingContentOffset
        isAdjustingContentOffset = true
        // The glide animates the bounds' origin, and stopping it puts the whole
        // bounds back to what is on the screen, the size from before a resize too.
        let size = scrollView.bounds.size
        animator.stopAnimation(true)
        if scrollView.bounds.size != size {
            scrollView.bounds.size = size
        }
        isAdjustingContentOffset = wasAdjustingContentOffset
        // The line was captured or tracked for the glide's target.
        aanelTopLineIsStale = true
        aanelTrackTopLine()
    }

    private func setContentOffset(_ contentOffset: CGPoint, animated: Bool) async {
        // aanel-drift-glide: a real programmatic scroll supersedes the glide.
        aanelCancelDriftGlide()
        if animated {
            await withCheckedContinuation { continuation in
                scrollAnimationContinuation?.resume()
                scrollAnimationContinuation = continuation
                scrollView.setContentOffset(contentOffset, animated: true)
            }
        } else {
            scrollView.contentOffset = contentOffset
        }
    }

    private func clampContentOffsetIfNeeded() {
        let clamped = clampYOffset(scrollView.contentOffset.y)
        guard abs(clamped - scrollView.contentOffset.y) > 0.5 else {
            return
        }

        isAdjustingContentOffset = true
        // aanel-drift-glide: same direct-write conflict as the height
        // compensation above — freeze the glide before clamping.
        aanelCancelDriftGlide()
        scrollView.contentOffset.y = clamped
        isAdjustingContentOffset = false
    }

    private func clampYOffset(_ y: CGFloat) -> CGFloat {
        let maxOffset = max(scrollView.contentSize.height - scrollView.bounds.height, 0)
        return min(max(y, 0), maxOffset)
    }

    private func yOffset(before index: Int) -> CGFloat {
        (0 ..< index).reduce(0) { $0 + pageHeight(at: $1) }
    }

    private func updateCurrentIndexFromViewport() {
        guard pageCount > 0 else {
            return
        }

        let offset = clampYOffset(scrollView.contentOffset.y + 1)
        var accumulatedHeight: CGFloat = 0

        for index in 0 ..< pageCount {
            accumulatedHeight += pageHeight(at: index)
            if offset < accumulatedHeight || index == pageCount - 1 {
                guard currentIndex != index else {
                    return
                }
                setCurrentIndex(index)
                return
            }
        }
    }

    @discardableResult
    private func scheduleLoadPage(at index: Int) -> Bool {
        guard 0 ..< pageCount ~= index else {
            return false
        }

        loadingIndexQueue.removeAll { $0 == index }
        loadingIndexQueue.append(index)
        return true
    }

    private func scheduleLoadPages(from sourceIndex: Int, upToPositionCount positionCount: Int, direction: PageIndexDirection) -> Int {
        let index = sourceIndex + direction.rawValue
        guard
            positionCount > 0,
            scheduleLoadPage(at: index),
            let indexPositionCount = delegate?.paginationView(self, positionCountAtIndex: index)
        else {
            return sourceIndex
        }

        return scheduleLoadPages(
            from: index,
            upToPositionCount: positionCount - indexPositionCount,
            direction: direction
        )
    }

    private enum PageIndexDirection: Int {
        case forward = 1
        case backward = -1
    }
}

extension ContinuousPaginationView: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isAdjustingContentOffset else {
            return
        }

        // aanel-top-line: a scroll carries the held line along until a new one is
        // captured below. A scroll view that has a new size but no new layout is
        // not being scrolled.
        if scrollView.bounds.size == aanelLaidOutSize {
            aanelTopLineIsStale = true
            aanelTrackTopLine()
        }

        updateCurrentIndexFromViewport()

        // aanel: throttled location update. Every scroll frame lands here;
        // forwarding each one to paginationViewDidUpdateViews recomputes the
        // current location and notifies the delegate (→ a JS bridge event per
        // changed location) at up to 60Hz. Leading + trailing throttle: emit
        // at most every 0.2s while scrolling, plus one trailing emit after
        // the last frame so the final resting position is always captured.
        // The goTo completion paths above emit directly — a completed jump's
        // update is one-shot and authoritative.
        let nowForEmit = Date().timeIntervalSinceReferenceDate
        aanelTrailingLocationWorkItem?.cancel()
        if nowForEmit - aanelLastLocationEmitAt >= 0.2 {
            aanelLastLocationEmitAt = nowForEmit
            aanelCaptureTopLineIfNeeded()
            delegate?.paginationViewDidUpdateViews(self, aanelCause: .unspecified)
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.aanelLastLocationEmitAt = Date().timeIntervalSinceReferenceDate
                self.aanelCaptureTopLineIfNeeded()
                self.delegate?.paginationViewDidUpdateViews(self, aanelCause: .unspecified)
            }
            aanelTrailingLocationWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }

        // aanel-settle-continuous: gesture-gated centre tracking. While a USER
        // gesture is in flight: every 0.12s emit the centre locator on
        // AanelRulla.scrollMove (live resume-preview marker + scroll detach);
        // 0.1s after the last frame, re-confirmed stopped, emit the
        // authoritative AanelRulla.scrollSettle. Programmatic navigation
        // animates via setContentOffset, which never sets isDragging/
        // isDecelerating, so it stays silent by construction.
        if scrollView.isDragging || scrollView.isDecelerating {
            let now = Date().timeIntervalSinceReferenceDate
            if now - aanelLastMoveEmitAt >= 0.12 {
                aanelLastMoveEmitAt = now
                aanelEmitCentreLocator(noteName: "AanelRulla.scrollMove")
            }
            aanelSettleWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self,
                      !self.scrollView.isDragging,
                      !self.scrollView.isDecelerating else { return }
                self.aanelEmitCentreLocator(noteName: "AanelRulla.scrollSettle")
            }
            aanelSettleWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
        }
    }

    // aanel-settle-continuous: probe fan-out. The viewport centre can sit in
    // the inter-chapter gap (trailing/leading padding, divider, heading
    // margins) where a hit-test finds no text — so for the authoritative
    // SETTLE, probe the centre first and fan outward (±8/16/24/32% of the
    // viewport), accepting the first strict text hit; probes map to whichever
    // spread lies under them, so the fan crosses chapter boundaries naturally.
    // The last probe (centre again) is forced so a settle is never silently
    // dropped. Throttled MOVE events keep the cheap single forced probe — the
    // live marker is approximate by design.
    private func aanelEmitCentreLocator(noteName: String) {
        let isSettle = noteName.hasSuffix("scrollSettle")
        // Fine rings near the centre; DOWNWARD (reading-direction) first on
        // each ring so a chapter-START seam resolves to the new chapter's
        // first sentences rather than the previous chapter's tail. Mid-chapter
        // the centre probe hits immediately and the order is moot.
        let fractions: [CGFloat] = isSettle
            ? [0, 0.04, -0.04, 0.08, -0.08, 0.12, -0.12, 0.18, -0.18, 0.26, -0.26, 0.34, -0.34]
            : [0]
        aanelProbe(noteName: noteName, fractions: fractions, index: 0)
    }

    private func aanelProbe(noteName: String, fractions: [CGFloat], index: Int) {
        let viewportHeight = scrollView.bounds.height
        let centreY = scrollView.contentOffset.y + viewportHeight / 2
        let isLast = index >= fractions.count
        let y = isLast ? centreY : centreY + fractions[index] * viewportHeight
        let point = CGPoint(x: scrollView.bounds.width / 2, y: y)

        guard let view = loadedViews.values.first(where: {
            $0.frame.minY <= point.y && point.y < $0.frame.maxY
        }), let spreadView = view as? EPUBReflowableSpreadView else {
            if isLast { return }
            aanelProbe(noteName: noteName, fractions: fractions, index: index + 1)
            return
        }

        spreadView.aanelEmitCentreLocator(
            atLocalPoint: CGPoint(x: point.x, y: point.y - view.frame.minY),
            noteName: noteName,
            force: isLast
        ) { [weak self] emitted in
            guard !emitted, !isLast else { return }
            self?.aanelProbe(noteName: noteName, fractions: fractions, index: index + 1)
        }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scrollAnimationContinuation?.resume()
        scrollAnimationContinuation = nil
    }

    // aanel: a user touch also cancels an in-flight animated setContentOffset
    // without firing didEndScrollingAnimation — resume the waiter (so the
    // pending goTo completes instead of leaking its continuation and jamming
    // the navigator state machine) and flag the interruption so the
    // convergence loop yields to the user.
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // aanel-drift-glide: never fight the user — freeze the glide where
        // it is the moment a touch starts a drag.
        aanelCancelDriftGlide()
        if scrollAnimationContinuation != nil {
            aanelUserInterrupted = true
            scrollAnimationContinuation?.resume()
            scrollAnimationContinuation = nil
        }
    }
}
