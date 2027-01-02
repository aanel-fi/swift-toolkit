//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumInternal
import ReadiumShared
import SafariServices
import SwiftSoup
import UIKit
import WebKit

@MainActor public protocol EPUBNavigatorDelegate: VisualNavigatorDelegate, SelectableNavigatorDelegate,
    ViewportObservingNavigatorDelegate
{
    // MARK: - WebView Customization

    func navigator(_ navigator: EPUBNavigatorViewController, setupUserScripts userContentController: WKUserContentController)
}

public extension EPUBNavigatorDelegate {
    func navigator(_ navigator: EPUBNavigatorViewController, setupUserScripts userContentController: WKUserContentController) {}
}

public typealias EPUBContentInsets = (top: CGFloat, bottom: CGFloat)

open class EPUBNavigatorViewController: InputObservableViewController,
    VisualNavigator, ViewportObservingNavigator, SelectableNavigator,
    DecorableNavigator, Configurable, Loggable
{
    public enum EPUBError: Error {
        /// The provided publication is restricted. Check that any DRM was
        /// properly unlocked using a Content Protection.
        case publicationRestricted

        /// Returned when calling evaluateJavaScript() before a resource is
        /// loaded.
        case spreadNotLoaded

        /// Failed to serve the publication or assets with the provided HTTP
        /// server.
        @available(*, deprecated, message: "The HTTP server is no longer needed for the EPUB navigator.")
        case serverFailure(Error)
    }

    public struct Configuration {
        /// Initial set of setting preferences.
        public var preferences: EPUBPreferences

        /// Provides default fallback values and ranges for the user settings.
        public var defaults: EPUBDefaults

        /// Editing actions which will be displayed in the default text selection menu.
        ///
        /// The default set of editing actions is `EditingAction.defaultActions`.
        ///
        /// You can provide custom actions with `EditingAction(title: "Highlight", action: #selector(highlight:))`.
        /// Then, implement the selector in one of your classes in the responder chain. Typically, in the
        /// `UIViewController` wrapping the `EPUBNavigatorViewController`.
        public var editingActions: [EditingAction]

        /// Disables horizontal page turning when scroll is enabled.
        public var disablePageTurnsWhileScrolling: Bool

        /// Content insets used to add some vertical margins around reflowable
        /// EPUB publications. Note that the margins include the safe area
        /// insets. To avoid any "jump" when toggling the status bar, provide
        /// values large enough.
        ///
        /// The insets can be configured for each size class to allow smaller
        /// margins on compact screens.
        ///
        /// For more control, implement the `navigatorContentInset()` delegate
        /// method, which takes precedence over this configuration property
        /// when implemented.
        public var contentInset: [UIUserInterfaceSizeClass: EPUBContentInsets]

        /// Number of positions (as in `Publication.positionList`) to preload before the current page.
        public var preloadPreviousPositionCount: Int

        /// Number of positions (as in `Publication.positionList`) to preload after the current page.
        public var preloadNextPositionCount: Int

        /// aanel: where the text can first be read on a continuous scroll
        /// surface, as a share of its height from the top. An app that fades or
        /// covers the top sets it, so that the line kept on the screen when the
        /// text re-wraps is one the reader sees.
        public var aanelContinuousReadingTop: CGFloat

        /// Supported HTML decoration templates.
        public var decorationTemplates: [Decoration.Style.Id: HTMLDecorationTemplate]

        /// Additional font families which will be available in the preferences.
        public var fontFamilyDeclarations: [AnyHTMLFontFamilyDeclaration]

        /// Readium CSS reading system settings.
        ///
        /// See https://readium.org/readium-css/docs/CSS19-api.html#reading-system-styles
        public var readiumCSSRSProperties: CSSRSProperties

        /// Logs the state changes when true.
        public var debugState: Bool

        public init(
            preferences: EPUBPreferences = .empty,
            defaults: EPUBDefaults = EPUBDefaults(),
            editingActions: [EditingAction] = EditingAction.defaultActions,
            disablePageTurnsWhileScrolling: Bool = false,
            contentInset: [UIUserInterfaceSizeClass: EPUBContentInsets] = [
                .compact: (top: 34, bottom: 34),
                .regular: (top: 62, bottom: 62),
            ],
            preloadPreviousPositionCount: Int = 2,
            preloadNextPositionCount: Int = 6,
            aanelContinuousReadingTop: CGFloat = 0,
            decorationTemplates: [Decoration.Style.Id: HTMLDecorationTemplate] = HTMLDecorationTemplate.defaultTemplates(),
            fontFamilyDeclarations: [AnyHTMLFontFamilyDeclaration] = [],
            readiumCSSRSProperties: CSSRSProperties = CSSRSProperties(),
            debugState: Bool = false
        ) {
            self.preferences = preferences
            self.defaults = defaults
            self.editingActions = editingActions
            self.disablePageTurnsWhileScrolling = disablePageTurnsWhileScrolling
            self.contentInset = contentInset
            self.preloadPreviousPositionCount = preloadPreviousPositionCount
            self.preloadNextPositionCount = preloadNextPositionCount
            self.aanelContinuousReadingTop = aanelContinuousReadingTop
            self.decorationTemplates = decorationTemplates
            self.fontFamilyDeclarations = fontFamilyDeclarations
            self.readiumCSSRSProperties = readiumCSSRSProperties
            self.debugState = debugState
        }

        func contentInset(for sizeClass: UIUserInterfaceSizeClass) -> EPUBContentInsets {
            contentInset[sizeClass]
                ?? contentInset[.regular]
                ?? contentInset[.unspecified]
                ?? (top: 0, bottom: 0)
        }
    }

    public weak var delegate: EPUBNavigatorDelegate?

    /// Information about the visible portion of the publication, when rendered.
    public private(set) var viewport: NavigatorViewport? {
        didSet {
            if oldValue != viewport {
                delegate?.navigator(self, viewportDidChange: viewport)
            }
        }
    }

    @available(*, deprecated, renamed: "NavigatorViewport")
    public typealias Viewport = NavigatorViewport

    /// Navigation state.
    private enum State: Equatable {
        /// Initializing the navigator.
        case initializing
        /// Loading the spreads at the `pendingLocator`, for example after
        /// changing the user settings, rotating the screen or loading the
        /// publication.
        case loading(pendingLocator: Locator?)
        /// Waiting for further navigation instructions.
        case idle
        /// Jumping to `pendingLocator`.
        case jumping(pendingLocator: Locator)
        /// Turning the page in the given `direction`.
        case moving(direction: EPUBSpreadView.Direction)

        var pendingLocator: Locator? {
            switch self {
            case let .loading(pendingLocator: locator):
                return locator
            case let .jumping(pendingLocator: locator):
                return locator
            default:
                return nil
            }
        }

        mutating func transition(_ event: Event) -> Bool {
            switch (self, event) {
            // Loading the spreads is always possible, because it can be triggered by rotating the
            // screen. In which case it cancels any on-going state.
            case let (_, .load(locator)):
                self = .loading(pendingLocator: locator)

            // All events are ignored when loading spreads, except for `loaded` and `load`.
            case (.loading, .loaded):
                self = .idle

            case (.loading, _):
                return false

            case let (.idle, .jump(locator)):
                self = .jumping(pendingLocator: locator)

            case let (.idle, .move(direction)):
                self = .moving(direction: direction)

            case (.jumping, .jumped):
                self = .idle

            // Moving or jumping to another locator is not allowed during a pending jump.
            case (.jumping, .jump),
                 (.jumping, .move):
                return false

            case (.moving, .moved):
                self = .idle

            // Moving or jumping to another locator is not allowed during a pending move.
            case (.moving, .jump),
                 (.moving, .move):
                return false

            default:
                log(.error, "Invalid event \(event) for state \(self)")
                return false
            }

            return true
        }
    }

    /// Navigation event.
    private enum Event: Equatable {
        /// Load the spreads at the given locator, for example after changing
        /// the user settings, rotating the screen or loading the publication.
        case load(Locator?)
        /// The spreads were loaded.
        case loaded
        /// Jump to the given locator.
        case jump(Locator)
        /// Finished jumping to a locator.
        case jumped
        /// Turn the page in the given direction.
        case move(EPUBSpreadView.Direction)
        /// Finished turning the page.
        case moved
    }

    /// Current navigation state.
    private var state: State = .initializing {
        didSet {
            if config.debugState {
                log(.debug, "* \(state)")
            }

            // Disable user interaction while transitioning, to avoid UX issues.
            switch state {
            case .initializing, .loading, .jumping, .moving:
                paginationView?.isUserInteractionEnabled = false
            case .idle:
                paginationView?.isUserInteractionEnabled = true
            }
        }
    }

    private let readingOrder: [Link]
    public private(set) var currentLocation: Locator?
    private let loadPositionsByReadingOrder: () async -> ReadResult<[[Locator]]>
    private var positionsByReadingOrder: [[Locator]] = []

    private let viewModel: EPUBNavigatorViewModel
    public var publication: Publication {
        viewModel.publication
    }

    var config: Configuration {
        viewModel.config
    }

    /// Creates a new instance of `EPUBNavigatorViewController`.
    ///
    /// - Parameters:
    ///   - publication: EPUB publication to render.
    ///   - initialLocation: Starting location in the publication, defaults to
    ///   the beginning.
    ///   - readingOrder: Custom order of resources to display. Used for example
    ///   to display a non-linear resource on its own.
    ///   - config: Additional navigator configuration.
    public convenience init(
        publication: Publication,
        initialLocation: Locator?,
        readingOrder: [Link]? = nil,
        config: Configuration = .init()
    ) throws {
        precondition(readingOrder.map { !$0.isEmpty } ?? true)

        guard !publication.isRestricted else {
            throw EPUBError.publicationRestricted
        }

        let viewModel = EPUBNavigatorViewModel(
            publication: publication,
            readingOrder: readingOrder ?? publication.readingOrder,
            config: config
        )

        self.init(
            viewModel: viewModel,
            initialLocation: initialLocation,
            readingOrder: viewModel.readingOrder,
            positionsByReadingOrder:
            // Positions and total progression only make sense in the context
            // of the publication's actual reading order. Therefore when
            // provided with a different reading order, we should assume the
            // positions list is empty, and also not compute the
            // totalProgression when calculating the current locator.
            (readingOrder != nil) ? { .success([]) } : publication.positionsByReadingOrder
        )
    }

    /// Creates a new instance of `EPUBNavigatorViewController`.
    @available(*, deprecated, message: "The HTTP server is no longer needed for the EPUB navigator.")
    public convenience init(
        publication: Publication,
        initialLocation: Locator?,
        readingOrder: [Link]? = nil,
        config: Configuration = .init(),
        httpServer: HTTPServer
    ) throws {
        try self.init(
            publication: publication,
            initialLocation: initialLocation,
            readingOrder: readingOrder,
            config: config
        )
    }

    private init(
        viewModel: EPUBNavigatorViewModel,
        initialLocation: Locator?,
        readingOrder: [Link],
        positionsByReadingOrder: @escaping () async -> ReadResult<[[Locator]]>
    ) {
        self.viewModel = viewModel
        currentLocation = initialLocation
        self.readingOrder = readingOrder
        loadPositionsByReadingOrder = positionsByReadingOrder

        super.init(nibName: nil, bundle: nil)

        viewModel.delegate = self
        viewModel.editingActions.delegate = self

        setupLegacyInputCallbacks(
            onTap: { [weak self] point in
                guard let self else { return }
                self.delegate?.navigator(self, didTapAt: point)
            },
            onPressKey: { [weak self] event in
                guard let self else { return }
                self.delegate?.navigator(self, didPressKey: event)
            },
            onReleaseKey: { [weak self] event in
                guard let self else { return }
                self.delegate?.navigator(self, didReleaseKey: event)
            }
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(willResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    public required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        // aanel: block-based observers are keyed by their token, not by
        // `self`, so `removeObserver(self)` above does not reach them.
        for token in aanelCentreObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    override open func viewDidLoad() {
        super.viewDidLoad()

        // aanel (step 2c): start retaining the centre answer, so a container
        // swap has a centre-referenced restore target — see
        // `aanelLastCentreLocation`.
        aanelObserveCentreLocators()

        // Will call `accessibilityScroll()` when VoiceOver reaches the end of
        // the current resource. We can use this to go to the next resource.
        view.accessibilityTraits.insert(.causesPageTurn)

        Task {
            await initialize()
        }
    }

    private var isActive = true

    @objc private func willResignActive() {
        isActive = false
    }

    @objc private func didBecomeActive() {
        isActive = true

        // The device may have rotated since the last time the app was active.
        // We may need to refresh the spreads in this situation. Unfortunately,
        // the `viewWillTransition(to:with:)` API is called before we receive
        // the `didBecomeActive` notification, so we cannot rely on it here.
        viewModel.viewSizeWillChange(view.bounds.size)

        if needsReloadSpreadsOnActive {
            needsReloadSpreadsOnActive = false
            reloadSpreads()
        }
    }

    private func initialize() async {
        do {
            positionsByReadingOrder = try await loadPositionsByReadingOrder().get()
        } catch {
            log(.error, DebugError("Failed to load positions.", cause: error))
        }

        paginationView = makePaginationView(
            hasPositions: !positionsByReadingOrder.isEmpty
        )

        paginationView!.frame = view.bounds
        paginationView!.autoresizingMask = [.flexibleHeight, .flexibleWidth]
        view.addSubview(paginationView!)

        applySettings()

        _reloadSpreads()

        onInitializedCallbacks.complete()
    }

    private let onInitializedCallbacks = CompletionList()

    private func initialized() async {
        await withCheckedContinuation { continuation in
            whenInitialized {
                continuation.resume()
            }
        }
    }

    private func whenInitialized(_ callback: @escaping () -> Void) {
        let callback = onInitializedCallbacks.add(callback)
        if state != .initializing {
            callback()
        }
    }

    @available(iOS 13.0, *)
    override open func buildMenu(with builder: UIMenuBuilder) {
        viewModel.editingActions.buildMenu(with: builder)
        super.buildMenu(with: builder)
    }

    override open func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        viewModel.viewSizeWillChange(view.bounds.size)
    }

    override open func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)

        if isActive {
            viewModel.viewSizeWillChange(size)
        }
    }

    @discardableResult
    private func on(_ event: Event) -> Bool {
        assert(Thread.isMainThread, "Raising navigation events must be done from the main thread")

        if config.debugState {
            log(.debug, "-> on \(event)")
        }

        return state.transition(event)
    }

    /// Mapping between reading order hrefs and the table of contents title.
    private var tableOfContentsTitleByHref: [AnyURL: String] {
        get async { await tableOfContentsTitleByHrefTask.value }
    }

    private lazy var tableOfContentsTitleByHrefTask: Task<[AnyURL: String], Never> = Task {
        func fulfill(linkList: [Link]) -> [AnyURL: String] {
            var result = [AnyURL: String]()

            for link in linkList {
                if let title = link.title {
                    result[link.url()] = title
                }
                let subResult = fulfill(linkList: link.children)
                result.merge(subResult) { current, _ -> String in
                    current
                }
            }
            return result
        }

        guard let toc = try? await publication.tableOfContents().get() else {
            return [:]
        }

        return fulfill(linkList: toc)
    }

    /// Goes to the next or previous page in the given scroll direction.
    private func go(to direction: EPUBSpreadView.Direction, options: NavigatorGoOptions) async -> Bool {
        guard
            let paginationView = paginationView,
            on(.move(direction))
        else {
            return false
        }

        if
            let spreadView = paginationView.currentView as? EPUBSpreadView,
            await spreadView.go(to: direction, options: options)
        {
            on(.moved)
            return true
        }

        if await paginationView.go(to: direction, options: options, readingProgression: viewModel.readingProgression) {
            on(.moved)
            return true
        }

        let isRTL = (viewModel.readingProgression == .rtl)
        let delta = isRTL ? -1 : 1
        let moved: Bool = await {
            switch direction {
            case .left:
                let location: PageLocation = isRTL ? .start : .end
                return await paginationView.goToIndex(currentSpreadIndex - delta, location: location, options: options)
            case .right:
                let location: PageLocation = isRTL ? .end : .start
                return await paginationView.goToIndex(currentSpreadIndex + delta, location: location, options: options)
            }
        }()

        on(.moved)
        return moved
    }

    // MARK: - Pagination and spreads

    private var paginationView: (UIView & PaginationContainerView)?

    private var usesContinuousVerticalScrolling: Bool {
        publication.metadata.epubLayout == .reflowable
            && settings.scroll
            && !settings.verticalText
    }

    private var spreadScrollMode: EPUBSpreadView.ScrollMode {
        if usesContinuousVerticalScrolling {
            return .continuous
        } else if settings.scroll {
            return .perSpread
        } else {
            return .paginated
        }
    }

    private func makePaginationView(hasPositions: Bool) -> UIView & PaginationContainerView {
        let preloadPrevious = hasPositions ? config.preloadPreviousPositionCount : 0
        let preloadNext = hasPositions ? config.preloadNextPositionCount : 0
        let view: UIView & PaginationContainerView = if usesContinuousVerticalScrolling {
            ContinuousPaginationView(
                frame: .zero,
                preloadPreviousPositionCount: preloadPrevious,
                preloadNextPositionCount: preloadNext,
                isScrollEnabled: isPaginationViewScrollingEnabled,
                aanelReadingTop: config.aanelContinuousReadingTop
            )
        } else {
            PaginationView(
                frame: .zero,
                preloadPreviousPositionCount: preloadPrevious,
                preloadNextPositionCount: preloadNext,
                isScrollEnabled: isPaginationViewScrollingEnabled
            )
        }
        view.delegate = self
        view.backgroundColor = .clear
        return view
    }

    // aanel: group-name prefixes the app applies its read-along decorations
    // under. `aanelResumeGroupPrefix` is a narrowing of `aanelReadAlongPrefix`,
    // so order matters when testing a key: check resume first.
    static let aanelReadAlongPrefix = "read-along-"
    static let aanelResumeGroupPrefix = "read-along-resume-"

    /// aanel: the read-along decoration a mode-switch reload should restore to.
    ///
    /// The app applies up to EIGHT `read-along-*` groups at once: one per
    /// enabled highlight variant for the ACTIVE narrated sentence, plus — only
    /// while the reader has scrolled away from the narration (follow detached)
    /// — one per variant for the RESUME-preview marker. Every variant within a
    /// family carries the same locator, so the only decision that changes the
    /// answer is which FAMILY.
    ///
    /// `decorations` is a Dictionary, so reading `.first` picked a family by
    /// hash order: a Sivut<->Rulla flip while detached and playing restored to
    /// the narrated sentence on some runs and to the on-screen marker on
    /// others (shipped in the mode-switch restore, found by code reading
    /// 2026-08-10).
    ///
    /// The resume marker exists ONLY while detached and is derived from the
    /// viewport centre, so it IS the sentence the reader is looking at, and it
    /// outranks the narrated sentence they deliberately scrolled away from.
    /// Attached, no resume group exists and the active sentence — the one the
    /// view is following — is the on-screen one and wins. Sorting by key keeps
    /// the within-family pick deterministic too.
    ///
    /// Deliberately NOT a distance-to-viewport-centre measure, which is what
    /// "the on-screen one wins" really means: decoration locators reach the
    /// navigator text-anchor-only (`href` + `text`, no `locations` — the app
    /// must not put a progression on them or view-following breaks), and
    /// `normalizeLocator` adds no geometry, so a decoration has no position to
    /// measure. Resolving its text anchor to a y offset needs an async
    /// web-view round trip, which this synchronous pre-swap capture cannot
    /// make. The family rule reaches the answer the measurement would.
    ///
    /// Returns nil when the chosen family's locator carries no text anchor:
    /// the reload's anchor retry has nothing to centre, so the caller's
    /// geometric fallback is the better restore. It deliberately does not fall
    /// through to the other family — for a detached reader that other family
    /// is the narration, i.e. the yank this rule exists to prevent.
    static func aanelReadAlongRestoreLocator(
        in decorations: [DecorationGroup: [DiffableDecoration]]
    ) -> Locator? {
        let readAlong = decorations
            .filter { $0.key.hasPrefix(aanelReadAlongPrefix) && !$0.value.isEmpty }
            .sorted { $0.key < $1.key }
        let chosen = readAlong.first { $0.key.hasPrefix(aanelResumeGroupPrefix) }
            ?? readAlong.first
        guard
            let locator = chosen?.value.first?.decoration.locator,
            locator.text.highlight != nil
        else {
            return nil
        }
        return locator
    }

    /// aanel: the locator a container swap restores to — step 2c.
    ///
    /// Two answers about the same place, and neither is sufficient alone:
    ///
    /// - the **sentence** anchor is exact but is a `textOnlyLocator` by
    ///   construction (a progression on a decoration breaks view-following), so
    ///   when the text-anchor search misses on a just-reloaded webview there is
    ///   nothing to fall back to — the paginated surface then stays where the
    ///   reload put it, at the resource start.
    /// - the **centre** is always available and never misses, but it is a
    ///   geometric estimate.
    ///
    /// So the restore carries both: the anchor to land on, and the centre as
    /// the fallback the anchor path lacked. Attaching `locations.progression`
    /// does not disable the anchor search — `rangeFromLocator` and
    /// `rectFromLocator` both test `text.highlight` *first*, and it is
    /// `cssSelector` / `fragments` / `position` that would divert them
    /// (contract Appendix gap 25).
    ///
    /// The centre only joins a sentence from the **same resource**; across a
    /// chapter seam the two legitimately name adjacent ones (`read-along.md`
    /// FR-RA-11.7b), and a progression from the neighbour would be a fallback
    /// pointing at the wrong document.
    static func aanelRestoreTarget(sentence: Locator?, centre: Locator?) -> Locator? {
        guard let sentence else { return centre }
        guard
            let centre,
            let progression = centre.locations.progression,
            aanelHREFMatches(sentence.href.string, centre.href.string)
        else {
            return sentence
        }
        var merged = sentence
        merged.locations.progression = progression
        return merged
    }

    /// aanel: href comparison as every read-along path does it — exact, or
    /// either side a suffix of the other. A decoration's href comes from the
    /// app's sidecar and a centre's from the reading order's own link, and the
    /// two carry different amounts of the container path.
    static func aanelHREFMatches(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a == b || a.hasSuffix(b) || b.hasSuffix(a)
    }

    private func invalidatePaginationView() {
        guard isViewLoaded else {
            return
        }

        let currentContainer = paginationView
        let containerNeedsReplacement = currentContainer.map {
            ($0 is ContinuousPaginationView) != usesContinuousVerticalScrolling
        } ?? true

        // aanel: capture the location BEFORE the container swap. currentLocation
        // is computed from the pagination view; once the old container is
        // removed, the new (empty) one reports index 0 / progression 0, so the
        // reload restored to the current chapter's FIRST PAGE on every
        // Sivut<->Rulla mode switch (device-reported 2026-08-06: "switching to
        // Sivut lands at a completely wrong location").
        //
        // Prefer aanelLastSettledLocation over currentLocation: during
        // playback a view-follow jump is in flight most of the time, and
        // computeCurrentLocationAndViewport() short-circuits to the pending
        // jump locator — a text-anchor-only locator with progression 0. The
        // idle-only poll guard races (a jump can start during the await), so
        // the STORED currentLocation is routinely poisoned with progression 0
        // mid-playback. The settled location only ever comes from a genuine
        // visible-spread computation.
        if containerNeedsReplacement {
            // aanel: the restore target decision lives HERE, on the native
            // side, in one place. If a read-along sentence is currently
            // decorated (the app applies the active narrated sentence as a
            // "read-along-*" decoration), the reload restores DIRECTLY to
            // that sentence — the reload's own navigation waits for the new
            // surface and centres the anchor, so no cross-bridge recovery
            // shot is needed and there is no JS-vs-native timing to lose.
            // (Every previous recovery design had JS re-following after the
            // swap and racing native state it cannot observe — consumed by
            // the old container, fired over a settling surface, etc.)
            // Otherwise: the CENTRE of what the reader could see — see
            // `aanelLastCentreLocation` for why the settled location is the
            // wrong reference and is now only the last resort.
            //
            // WHICH read-along decoration — the reader is looking at one of
            // them, not all eight — is aanelReadAlongRestoreLocator's job.
            let sentenceTarget = Self.aanelReadAlongRestoreLocator(in: decorations)
            aanelPendingReloadLocation = Self.aanelRestoreTarget(
                sentence: sentenceTarget,
                centre: aanelLastCentreLocation
            ) ?? aanelLastSettledLocation ?? currentLocation
        }

        if containerNeedsReplacement {
            // aanel: harvest measured page heights when swapping AWAY from the
            // continuous container; seed them into the next continuous
            // instance (a Sivut->Rulla roundtrip). Rebuilding from estimates
            // made every late height measurement a visible reflow — the
            // device-reported "3-5 jumps" on flipping back to Rulla. Guarded
            // by width + fontSize: a changed layout basis invalidates them.
            if let outgoing = currentContainer as? ContinuousPaginationView {
                aanelStashedHeights = outgoing.aanelMeasuredHeights
                aanelStashedHeightsBasis = AanelHeightBasis(
                    width: view.bounds.width, fontSize: settings.fontSize
                )
            }

            let newContainer = makePaginationView(hasPositions: !positionsByReadingOrder.isEmpty)
            newContainer.frame = view.bounds
            newContainer.autoresizingMask = [.flexibleHeight, .flexibleWidth]
            newContainer.isUserInteractionEnabled = (state == .idle)

            if let incoming = newContainer as? ContinuousPaginationView,
               let heights = aanelStashedHeights,
               aanelStashedHeightsBasis == AanelHeightBasis(
                   width: view.bounds.width, fontSize: settings.fontSize
               ) {
                incoming.aanelSeedHeights(heights)
            }

            currentContainer?.removeFromSuperview()
            paginationView = newContainer
            view.addSubview(newContainer)
        }

        guard let paginationView = paginationView else {
            return
        }
        paginationView.isScrollEnabled = isPaginationViewScrollingEnabled
        reloadSpreads()
    }

    private var spreads: [EPUBSpread] = []

    /// Index of the currently visible spread.
    private var currentSpreadIndex: Int {
        paginationView?.currentIndex ?? 0
    }

    private var needsReloadSpreadsOnActive = false

    private func reloadSpreads() {
        guard
            state != .initializing,
            isViewLoaded
        else {
            return
        }

        guard isActive else {
            // If we reload the spreads while the app is in the background, the
            // web view will reset to progression 0 instead of the current one.
            // We need to wait for the application to return to the foreground
            // to maintain the current location.
            needsReloadSpreadsOnActive = true
            return
        }

        _reloadSpreads()
    }

    // aanel: see invalidatePaginationView — the pre-swap location, consumed by
    // the next reload so a container replacement restores where the reader
    // actually was.
    private var aanelPendingReloadLocation: Locator?

    // aanel: measured continuous-mode page heights stashed across a container
    // swap, with the layout basis they were measured under.
    private struct AanelHeightBasis: Equatable {
        let width: CGFloat
        let fontSize: Double
    }

    private var aanelStashedHeights: [CGFloat]?
    private var aanelStashedHeightsBasis: AanelHeightBasis?

    /// aanel: measured continuous-mode page heights of the current container,
    /// for an app-side reopen cache. Nil when not in continuous mode.
    public func aanelHarvestContinuousHeights() -> [CGFloat]? {
        (paginationView as? ContinuousPaginationView)?.aanelMeasuredHeights
    }

    /// aanel: seed page heights measured by a PREVIOUS navigator instance
    /// (same publication). Consumed by the next continuous container build;
    /// ignored unless the current width and font size match the basis the
    /// heights were measured under. Lets a reopened book lay out from real
    /// geometry instead of re-measuring visibly ("3-5 jumps on open").
    public func aanelSeedContinuousHeights(
        _ heights: [CGFloat], measuredAtWidth width: CGFloat, fontSize: Double
    ) {
        aanelStashedHeights = heights
        aanelStashedHeightsBasis = AanelHeightBasis(width: width, fontSize: fontSize)
    }

    // aanel: the last location computed from spreads actually visible on
    // screen (viewport != nil), never the pending-jump shortcut. This is the
    // trustworthy "where the reader really is" during playback, when
    // currentLocation is routinely a progression-0 text-anchor jump target.
    private var aanelLastSettledLocation: Locator?

    /// aanel: the last CENTRE-of-viewport answer either surface reported, kept
    /// as a restore target — reader native migration Phase 2 step 2c.
    ///
    /// **Why a second "where is the reader" locator.** `aanelLastSettledLocation`
    /// and `currentLocation` both describe the viewport **top** (continuous) or
    /// the page's leading edge (paginated) — that is what a Readium location
    /// *is*. The resume marker, since step 2b, is resolved from the **centre**.
    /// Restoring a reload from a top-referenced locator therefore moves the
    /// centre backwards by exactly half a viewport on every container swap, and
    /// a Sivut↔Rulla round trip does it twice without cancelling: the measured
    /// mode-switch marker drift (`reader-epub.md` → Known issues). Both
    /// destinations read a progression target as a *centre*
    /// (`EPUBReflowableSpreadView.targetYOffset` centres it; `scrollToPosition`
    /// snaps to the page containing it), so the two references cannot be mixed.
    ///
    /// **Text deliberately stripped.** The emitters' `text.highlight` is a
    /// ~110-character window around the caret, cut mid-word at both ends — it is
    /// a *snippet*, built to be matched against a sidecar sentence, not a text
    /// anchor to navigate to. Handed to `go(to:)` it would take the anchor-search
    /// path (`locator.text.highlight != nil`) and a fuzzy mid-word match landing
    /// somewhere else is worse than the geometric answer this locator already
    /// carries. Keep `href` + `progression`, which is exactly the centre answer.
    private var aanelLastCentreLocation: Locator?

    /// aanel: observers for the two centre channels (step 2c). Both post the
    /// same shape; which surface spoke does not matter here, only that it was
    /// the last measurement of where the reader's eye was.
    private func aanelObserveCentreLocators() {
        for name in [
            "AanelRulla.scrollSettle",
            EPUBReflowableSpreadView.pageCentreNotificationName,
        ] {
            let token = NotificationCenter.default.addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] note in
                guard
                    let self,
                    let json = note.userInfo?["locatorJSON"] as? String,
                    let locator = try? Locator(jsonString: json),
                    let progression = locator.locations.progression
                else {
                    return
                }
                var locations = Locator.Locations()
                locations.progression = progression
                self.aanelLastCentreLocation = Locator(
                    href: locator.href,
                    mediaType: locator.mediaType,
                    locations: locations
                )
            }
            aanelCentreObserverTokens.append(token)
        }
    }

    private var aanelCentreObserverTokens: [any NSObjectProtocol] = []

    private func _reloadSpreads() {
        let locator = aanelPendingReloadLocation ?? aanelLastSettledLocation ?? currentLocation

        guard
            let paginationView = paginationView,
            on(.load(locator))
        else {
            // aanel: keep the pending pre-swap location so a later retry
            // (e.g. paginationView still nil) can still restore from it
            // instead of the already-swapped (empty) container.
            return
        }
        aanelPendingReloadLocation = nil

        spreads = EPUBSpread.makeSpreads(
            for: publication,
            readingOrder: readingOrder,
            readingProgression: viewModel.readingProgression,
            spread: viewModel.spreadEnabled,
            offsetFirstPage: viewModel.offsetFirstPage
        )

        let initialIndex: ReadingOrder.Index = {
            if
                let href = locator?.href,
                let index = readingOrder.firstIndexWithHREF(href),
                let foundIndex = self.spreads.firstIndexWithReadingOrderIndex(index)
            {
                return foundIndex
            } else {
                return 0
            }
        }()

        paginationView.reloadAtIndex(
            initialIndex,
            location: PageLocation(locator),
            pageCount: spreads.count,
            readingProgression: viewModel.readingProgression,
            navigateToLocationAfterReload: true
        )

        on(.loaded)
    }

    private func loadedSpreadViewForHREF<T: URLConvertible>(_ href: T) -> EPUBSpreadView? {
        guard
            let loadedViews = paginationView?.loadedViews,
            let index = readingOrder.firstIndexWithHREF(href)
        else {
            return nil
        }

        return loadedViews
            .compactMap { _, view in view as? EPUBSpreadView }
            .first { $0.spread.contains(index: index) }
    }

    private func visibleSpreadViews() -> [(index: Int, spreadView: EPUBSpreadView, visibleRect: CGRect)] {
        guard let paginationView = paginationView else {
            return []
        }

        let viewportRect = paginationView.viewportRect

        return paginationView.loadedViews
            .sorted { $0.key < $1.key }
            .compactMap { index, view in
                guard let spreadView = view as? EPUBSpreadView else {
                    return nil
                }

                let visibleRect = spreadView.frame.intersection(viewportRect)
                guard !visibleRect.isNull, !visibleRect.isEmpty else {
                    return nil
                }

                // aanel: `visibleRect` is in the scroll view's CONTENT
                // coordinate space (both `frame` and `viewportRect` are), so
                // convert from the spread view's superview — the scroll view,
                // whose own coordinate space is the content space. Converting
                // `from: paginationView` treated the rect as container-bounds
                // coordinates and added the content offset a second time:
                // near the top of the book the error is small, but deep into
                // a long chapter the doubled offset lands past the document
                // height, the content intersection comes back empty, and the
                // computed progression collapses to 0 — which poisoned every
                // location computed in continuous scroll mode (device trace
                // 2026-08-06 15:45: computes read 0.9599 during the layout
                // transient, then 0.0000 at idle for the rest of the session).
                return (
                    index: index,
                    spreadView: spreadView,
                    visibleRect: spreadView.convert(visibleRect, from: spreadView.superview)
                )
            }
    }

    // MARK: - Navigator

    private var isPaginationViewScrollingEnabled: Bool {
        if usesContinuousVerticalScrolling {
            return true
        }
        return !(config.disablePageTurnsWhileScrolling && settings.scroll)
    }

    public var presentation: VisualNavigatorPresentation {
        VisualNavigatorPresentation(
            readingProgression: settings.readingProgression,
            scroll: settings.scroll,
            axis: (settings.scroll && !settings.verticalText)
                ? .vertical
                : .horizontal
        )
    }

    private func computeCurrentLocationAndViewport() async -> (Locator?, NavigatorViewport?) {
        if case .initializing = state {
            assertionFailure("Cannot update current location when initializing the navigator")
            return (nil, nil)
        }

        // Returns any pending locator to prevent returning invalid locations
        // while loading it.
        if let pendingLocator = state.pendingLocator {
            return (pendingLocator, nil)
        }

        let visibleSpreads = visibleSpreadViews()
        guard
            let firstVisibleSpread = visibleSpreads.first,
            let lastVisibleSpread = visibleSpreads.last
        else {
            return (nil, nil)
        }

        let progressions = visibleSpreads.reduce(into: [ReadingOrder.Index: ClosedRange<Double>]()) { progressions, item in
            for index in item.spreadView.spread.readingOrderIndices {
                progressions[index] = item.spreadView.progression(in: index, visibleRect: item.visibleRect)
            }
        }

        let (locator, viewport) = await EPUBViewportAndLocationCalculator.compute(
            readingOrderIndices: firstVisibleSpread.spreadView.spread.readingOrderIndices.lowerBound ... lastVisibleSpread.spreadView.spread.readingOrderIndices.upperBound,
            progression: { progressions[$0] ?? 0 ... 0 },
            readingOrder: readingOrder,
            positionsByReadingOrder: positionsByReadingOrder,
            tableOfContentsTitleByHref: tableOfContentsTitleByHref,
            fallbackLocator: { [publication] in await publication.locate($0) }
        )
        return (locator, viewport)
    }

    public func firstVisibleElementLocator() async -> Locator? {
        guard let firstVisibleSpread = visibleSpreadViews().first else {
            return nil
        }
        return await firstVisibleSpread.spreadView.firstVisibleElementLocator(in: firstVisibleSpread.visibleRect)
    }

    /// Last current location notified to the delegate.
    /// Used to avoid sending twice the same location.
    private var notifiedCurrentLocation: Locator?

    /// aanel: the cause to attach to the next location notification, or nil
    /// when nothing has been reported since the last one.
    ///
    /// `updateCurrentLocation` is debounced (`execute(when:pollingInterval:)`
    /// drops calls while it polls, and the notification itself is suppressed
    /// when the locator is unchanged), so several container reports can
    /// collapse into one delegate call. The aggregation is deliberately
    /// **conservative**: causes that disagree collapse to `.unspecified`, so a
    /// labelled cause is only ever asserted when every report behind that one
    /// notification agreed on it.
    ///
    /// That is a claim about ONE notification, and it is the whole of the
    /// guarantee. It does not make `.settle` evidence that the reader was
    /// still: a scroll into a new spread starts the very layout work that
    /// emits one, and that emission can land in its own notification window
    /// (see `AanelLocationCause.settle`). What the aggregation buys is that a
    /// notification is never labelled from only part of what produced it.
    private var aanelPendingLocationCause: AanelLocationCause?

    private func aanelNoteLocationCause(_ cause: AanelLocationCause) {
        if let pending = aanelPendingLocationCause, pending != cause {
            aanelPendingLocationCause = .unspecified
        } else {
            aanelPendingLocationCause = cause
        }
    }

    private func aanelTakePendingLocationCause() -> AanelLocationCause {
        defer { aanelPendingLocationCause = nil }
        return aanelPendingLocationCause ?? .unspecified
    }

    /// aanel: the cause attached to the location change currently being
    /// delivered — the second half of the labelling channel, and the half a
    /// consumer that does not implement `NavigatorDelegate` itself can read.
    ///
    /// **Only meaningful while that delivery is on the stack.** The wrapper's
    /// `NavigatorDelegate` conformance re-publishes each change on a Combine
    /// subject *synchronously* inside `navigator(_:locationDidChange:)`, so a
    /// subscriber reading this property from its `sink` sees the cause for the
    /// locator it was just handed. Read at any other time it is whatever the
    /// last notification carried — stale, never wrong-by-invention, and
    /// `.unspecified` until the first notification.
    ///
    /// Prefer `navigator(_:locationDidChange:aanelCause:)` where the consumer
    /// owns its own delegate conformance: a pass-through that must be written
    /// out cannot silently decay to `.unspecified` the way this property does
    /// if a hop is ever inserted between the delegate call and the read.
    public private(set) var aanelLastNotifiedLocationCause: AanelLocationCause = .unspecified

    private lazy var updateCurrentLocation = execute(
        // If we're not in an `idle` state, we postpone the notification.
        when: { [weak self] in self?.state == .idle },
        pollingInterval: 0.1
    ) { [weak self] in
        guard let self = self else {
            return
        }

        (currentLocation, viewport) = await computeCurrentLocationAndViewport()

        // aanel: a non-nil viewport marks a genuine visible-spread
        // computation (the pending-jump shortcut and the no-spread guard both
        // return a nil viewport). Only those update the settled location used
        // to restore across container swaps.
        if viewport != nil, let settled = currentLocation {
            aanelLastSettledLocation = settled
        }

        // aanel: taken AFTER the await, not before it. A report that arrives
        // while the location is being computed belongs to the notification
        // about to be sent, and folding it in is what lets a user scroll
        // landing mid-compute downgrade a `.settle` to `.unspecified` instead
        // of being announced as one. Consumed unconditionally, so a cause
        // never outlives the notification it was gathered for.
        let aanelCause = aanelTakePendingLocationCause()

        if
            let delegate = delegate,
            let location = currentLocation,
            location != notifiedCurrentLocation
        {
            notifiedCurrentLocation = location
            // Published BEFORE the delegate call, so a consumer reached
            // synchronously through that call reads the cause for this very
            // locator. Only assigned when a notification is actually sent —
            // a suppressed duplicate leaves the previous value, which is what
            // "the change currently being delivered" means.
            aanelLastNotifiedLocationCause = aanelCause
            delegate.navigator(self, locationDidChange: location, aanelCause: aanelCause)
        }
    }

    public func go(to locator: Locator, options: NavigatorGoOptions) async -> Bool {
        let locator = publication.normalizeLocator(locator)

        guard
            let paginationView = paginationView,
            let index = readingOrder.firstIndexWithHREF(locator.href),
            let spreadIndex = spreads.firstIndexWithReadingOrderIndex(index),
            on(.jump(locator))
        else {
            return false
        }

        let requiresPreciseContinuousAnchor =
            locator.locations.progression == nil
            || !locator.locations.fragments.isEmpty
            || locator.locations["cssSelector"] != nil
            || locator.text.highlight != nil

        // Explicit TOC and deep-link jumps in continuous mode should rebuild
        // the vertical window around the destination before resolving the
        // in-resource offset. Reusing the current window can leave us with a
        // stale web view / height cache, which makes fragment-only jumps look
        // like no-ops after the first navigation.
        //
        // aanel: upstream's condition also caught SAME-spread text-anchored
        // jumps — which is the read-along sentence-follow hot path — so every
        // sentence triggered a full window rebuild (all webviews torn down,
        // contentOffset reset to the chapter start, blank flash) before the
        // goToIndex re-scrolled to the target. Rebuild ONLY when landing on a
        // spread whose view isn't built yet (the stale-cache no-op case);
        // goToIndex's load-wait + convergence loop handles ready views.
        if usesContinuousVerticalScrolling,
           spreadIndex != currentSpreadIndex || requiresPreciseContinuousAnchor,
           (paginationView as? ContinuousPaginationView)?.isViewReady(at: spreadIndex) != true {
            paginationView.reloadAtIndex(
                spreadIndex,
                location: .locator(locator),
                pageCount: spreads.count,
                readingProgression: viewModel.readingProgression,
                navigateToLocationAfterReload: false
            )
        }

        let success = await paginationView.goToIndex(spreadIndex, location: .locator(locator), options: options)
        on(.jumped)
        if success {
            delegate?.navigator(self, didJumpTo: locator)
        }
        return success
    }

    public func go(to link: Link, options: NavigatorGoOptions) async -> Bool {
        guard let locator = await publication.locate(link) else {
            return false
        }
        return await go(to: locator, options: options)
    }

    @discardableResult
    public func goForward(options: NavigatorGoOptions) async -> Bool {
        let direction: EPUBSpreadView.Direction = {
            switch viewModel.readingProgression {
            case .ltr:
                return .right
            case .rtl:
                return .left
            }
        }()
        return await go(to: direction, options: options)
    }

    @discardableResult
    public func goBackward(options: NavigatorGoOptions) async -> Bool {
        let direction: EPUBSpreadView.Direction = {
            switch viewModel.readingProgression {
            case .ltr:
                return .left
            case .rtl:
                return .right
            }
        }()
        return await go(to: direction, options: options)
    }

    // MARK: - SelectableNavigator

    public var currentSelection: Selection? {
        viewModel.editingActions.selection
    }

    public func clearSelection() {
        guard let paginationView = paginationView else {
            return
        }

        for (_, pageView) in paginationView.loadedViews {
            (pageView as? EPUBSpreadView)?.webView.clearSelection()
        }
    }

    // MARK: - DecorableNavigator

    private var decorations: [DecorationGroup: [DiffableDecoration]] = [:]

    /// Decoration group callbacks, indexed by the group name.
    private var decorationCallbacks: [DecorationGroup: [DecorableNavigator.OnActivatedCallback]] = [:]

    /// Pending decoration tasks, indexed by group name. Stored to allow
    /// cancellation when a new `apply(decorations:in:)` call supersedes a
    /// previous one.
    private var decorationTasks: [DecorationGroup: Task<Void, Never>] = [:]

    public func supports(decorationStyle style: Decoration.Style.Id) -> Bool {
        config.decorationTemplates.keys.contains(style)
    }

    public func apply(decorations: [Decoration], in group: DecorationGroup) {
        decorationTasks[group]?.cancel()
        var task: Task<Void, Never>?
        task = Task { [weak self] in
            defer {
                if let self, self.decorationTasks[group] == task {
                    self.decorationTasks[group] = nil
                }
            }
            guard let self else { return }
            await self.initialized()

            guard
                !Task.isCancelled,
                let paginationView = self.paginationView
            else {
                return
            }

            await withTaskGroup(of: Void.self) { tasks in
                guard !Task.isCancelled else { return }

                let source = self.decorations[group] ?? []
                let target = decorations.map {
                    var d = $0
                    d.locator = self.publication.normalizeLocator(d.locator)
                    return DiffableDecoration(decoration: d)
                }
                self.decorations[group] = target

                if decorations.isEmpty {
                    for (_, pageView) in paginationView.loadedViews {
                        tasks.addTask {
                            guard !Task.isCancelled else { return }
                            await (pageView as? EPUBSpreadView)?.evaluateScript(
                                // The updates command are using `requestAnimationFrame()`, so we need it for
                                // `clear()` as well otherwise we might recreate a highlight after it has been
                                // cleared.
                                "requestAnimationFrame(function () { readium.getDecorations('\(group)').clear(); });"
                            )
                        }
                    }
                } else {
                    for (href, changes) in target.changesByHREF(from: source) {
                        guard let script = changes.javascript(forGroup: group, styles: self.config.decorationTemplates) else {
                            continue
                        }
                        tasks.addTask { @MainActor [weak self] in
                            guard
                                !Task.isCancelled,
                                let spreadView = self?.loadedSpreadViewForHREF(href),
                                spreadView.isSpreadLoaded
                            else {
                                return
                            }
                            await spreadView.evaluateScript(script, inHREF: href)
                        }
                    }
                }
            }
        }
        decorationTasks[group] = task
    }

    public func observeDecorationInteractions(inGroup group: DecorationGroup, onActivated: @escaping OnActivatedCallback) {
        var callbacks = decorationCallbacks[group] ?? []
        callbacks.append(onActivated)
        decorationCallbacks[group] = callbacks

        Task {
            await initialized()

            guard let paginationView = paginationView else {
                return
            }

            await withTaskGroup(of: Void.self) { tasks in
                for (_, view) in paginationView.loadedViews {
                    tasks.addTask {
                        await (view as? EPUBSpreadView)?.evaluateScript("readium.getDecorations('\(group)').setActivable();")
                    }
                }
            }
        }
    }

    // MARK: - Configurable

    public var settings: EPUBSettings {
        viewModel.settings
    }

    public func submitPreferences(_ preferences: EPUBPreferences) {
        viewModel.submitPreferences(preferences)
        applySettings()

        delegate?.navigator(self, presentationDidChange: presentation)
    }

    public func editor(of preferences: EPUBPreferences) -> EPUBPreferencesEditor {
        viewModel.editor(of: preferences)
    }

    /// Applies user settings that require native configuration instead of
    /// CSS properties.
    private func applySettings() {
        guard isViewLoaded else {
            return
        }

        view.backgroundColor = settings.effectiveBackgroundColor.uiColor
        paginationView?.isScrollEnabled = isPaginationViewScrollingEnabled
    }

    // MARK: - EPUB-specific extensions

    /// Evaluates the given JavaScript on the currently visible HTML resource.
    @discardableResult
    public func evaluateJavaScript(_ script: String) async -> Result<Any, Error> {
        guard let spreadView = paginationView?.currentView as? EPUBSpreadView else {
            return .failure(EPUBError.spreadNotLoaded)
        }
        return await spreadView.evaluateScript(script)
    }

    // MARK: - UIAccessibilityAction

    override open func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard !super.accessibilityScroll(direction) else {
            return true
        }

        let options = NavigatorGoOptions(animated: false)

        Task {
            switch direction {
            case .right:
                await goLeft(options: options)
            case .left:
                await goRight(options: options)
            case .next, .down:
                await goForward(options: options)
            case .previous, .up:
                await goBackward(options: options)
            @unknown default:
                break
            }
        }
        return true
    }
}

extension EPUBNavigatorViewController: EPUBNavigatorViewModelDelegate {
    func epubNavigatorViewModelInvalidatePaginationView(_ viewModel: EPUBNavigatorViewModel) {
        invalidatePaginationView()
    }

    func epubNavigatorViewModel(_ viewModel: EPUBNavigatorViewModel, runScript script: String, in scope: EPUBScriptScope) {
        Task {
            await initialized()

            guard let paginationView = paginationView else {
                return
            }

            switch scope {
            case .currentResource:
                await (paginationView.currentView as? EPUBSpreadView)?.evaluateScript(script)

            case .loadedResources:
                await withTaskGroup(of: Void.self) { tasks in
                    for (_, view) in paginationView.loadedViews {
                        tasks.addTask {
                            await (view as? EPUBSpreadView)?.evaluateScript(script)
                        }
                    }
                }

            case let .resource(href):
                for (_, view) in paginationView.loadedViews {
                    guard
                        let view = view as? EPUBSpreadView,
                        let index = readingOrder.firstIndexWithHREF(href),
                        view.spread.contains(index: index)
                    else {
                        continue
                    }
                    await view.evaluateScript(script, inHREF: href)
                    return
                }
            }
        }
    }

    func epubNavigatorViewModel(
        _ viewModel: EPUBNavigatorViewModel,
        didFailToLoadResourceAt href: RelativeURL,
        withError error: ReadError
    ) {
        DispatchQueue.main.async {
            self.delegate?.navigator(self, didFailToLoadResourceAt: href, withError: error)
        }
    }
}

extension EPUBNavigatorViewController: EPUBSpreadViewDelegate {
    func spreadViewContentInset(_ spreadView: EPUBSpreadView) -> UIEdgeInsets {
        if let inset = delegate?.navigatorContentInset(self) {
            return inset
        }

        // We use the window's safeAreaInsets instead of the view's because we
        // only want to take into account the device notch and status bar, not
        // the application's bars.
        var insets = view.window?.safeAreaInsets ?? .zero

        switch publication.metadata.epubLayout {
        case .fixed:
            // With iPadOS and macOS, we aim to display content edge-to-edge
            // since there are no physical notches or Dynamic Island like on the
            // iPhone.
            if UIDevice.current.userInterfaceIdiom != .phone {
                insets = .zero
            }

        case .reflowable:
            let configInset = config.contentInset(for: view.traitCollection.verticalSizeClass)
            insets.top = max(insets.top, configInset.top)
            insets.bottom = max(insets.bottom, configInset.bottom)
        }

        return insets
    }

    func spreadViewDidLoad(_ spreadView: EPUBSpreadView) async {
        let templates = config.decorationTemplates.reduce(into: [String: JSONValue]()) { styles, item in
            styles[item.key.rawValue] = .object(item.value.jsonObject)
        }

        guard let stylesJSON = try? templates.jsonString() else {
            log(.error, "Can't serialize decoration styles to JSON")
            return
        }
        var script = "readium.registerDecorationTemplates(\(stylesJSON.replacingOccurrences(of: "\\n", with: " ")));\n"

        script += decorationCallbacks
            .compactMap { group, callbacks in
                guard !callbacks.isEmpty else {
                    return nil
                }
                return "readium.getDecorations('\(group)').setActivable();"
            }
            .joined(separator: "\n")

        let links = spreadView.spread.readingOrderIndices
            .compactMap { readingOrder.getOrNil($0) }

        for link in links {
            let href = link.url()
            for (group, decorations) in decorations {
                let decorations = decorations
                    .filter { $0.decoration.locator.href.isEquivalentTo(href) }
                    .map { DecorationChange.add($0.decoration) }

                guard let decorationsScript = decorations.javascript(forGroup: group, styles: config.decorationTemplates) else {
                    continue
                }
                script += decorationsScript
            }
        }

        await spreadView.evaluateScript("(function() {\n\(script)\n})();")
    }

    func spreadView(_ spreadView: EPUBSpreadView, didReceive event: PointerEvent) {
        Task {
            var event = event
            event.location = view.convert(event.location, from: spreadView)
            if let targetElement = event.targetElement {
                event.targetElement?.frame = view.convert(targetElement.frame, from: spreadView)
            }
            _ = await inputObservers.didReceive(event)
        }
    }

    func spreadView(_ spreadView: EPUBSpreadView, didReceive event: KeyEvent) {
        Task {
            _ = await inputObservers.didReceive(event)
        }
    }

    func spreadView(_ spreadView: EPUBSpreadView, didTapOnExternalURL url: URL) {
        guard state == .idle else { return }

        delegate?.navigator(self, presentExternalURL: url)
    }

    func spreadView(_ spreadView: EPUBSpreadView, didTapOnInternalLink href: String, clickEvent: ClickEvent?) {
        guard
            let url = AnyURL(string: href),
            var link = publication.linkWithHREF(url)
        else {
            log(.warning, "Cannot find link with HREF: \(href)")
            return
        }
        link.href = href

        Task {
            // Check to see if this was a noteref link and give delegate the
            // opportunity to display it.
            if
                let clickEvent = clickEvent,
                let interactive = clickEvent.interactiveElement,
                let (note, referrer) = await getNoteData(anchor: interactive, href: href),
                let delegate = delegate
            {
                if !delegate.navigator(
                    self,
                    shouldNavigateToNoteAt: link,
                    content: note,
                    referrer: referrer
                ) {
                    return
                }
            }

            // Ask if we should navigate to the link
            if let delegate = delegate, !delegate.navigator(self, shouldNavigateToLink: link) {
                return
            }

            await go(to: link)
        }
    }

    /// Checks if the internal link is a noteref, and retrieves both the referring text of the link and the body of the note.
    ///
    /// Uses the navigation href from didTapOnInternalLink because it is normalized to a path within the book,
    /// whereas the anchor tag may have just a hash fragment like `#abc123` which is hard to work with.
    /// We do at least validate to ensure that the two hrefs match.
    ///
    /// Uses `#id` when retrieving the body of the note, not `aside#id` because it may be a `<section>`.
    /// See https://idpf.github.io/epub-vocabs/structure/#footnotes
    /// and http://kb.daisy.org/publishing/docs/html/epub-type.html#ex
    func getNoteData(anchor: String, href: String) async -> (String, String)? {
        do {
            let doc = try parse(anchor)
            guard let link = try doc.select("a[epub:type=noteref]").first() else { return nil }

            let anchorHref = try link.attr("href")
            guard href.hasSuffix(anchorHref) else { return nil }

            guard
                let url = AnyURL(string: href),
                let id = url.fragment
            else {
                log(.warning, "Could not find hash in link \(href)")
                return nil
            }

            // Read the note's resource through the publication's resource API.
            guard let resource = publication.get(url.removingFragment()) else {
                log(.warning, "Could not open note resource: \(href)")
                return nil
            }
            let contents = try await resource.read().asString().get()
            let document = try parse(contents)

            guard let aside = try document.select("#\(id)").first() else {
                log(.warning, "Could not find the element '#\(id)' in document \(href)")
                return nil
            }

            return try (aside.html(), link.html())

        } catch {
            log(.warning, "Caught error while getting note content: \(error)")
            return nil
        }
    }

    func spreadView(_ spreadView: EPUBSpreadView, didActivateDecoration id: Decoration.Id, inGroup group: DecorationGroup, frame: CGRect?, point: CGPoint?) {
        guard
            let callbacks = decorationCallbacks[group].takeIf({ !$0.isEmpty }),
            let decoration: Decoration = decorations[group]?
            .first(where: { $0.decoration.id == id })
            .map(\.decoration)
        else {
            return
        }

        for callback in callbacks {
            callback(OnDecorationActivatedEvent(decoration: decoration, group: group, rect: frame, point: point))
        }
    }

    func spreadView(_ spreadView: EPUBSpreadView, selectionDidChange text: Locator.Text?, frame: CGRect) {
        guard
            let locator = currentLocation,
            let text = text
        else {
            viewModel.editingActions.selection = nil
            return
        }
        viewModel.editingActions.selection = Selection(
            locator: locator.copy(text: { $0 = text }),
            frame: frame
        )
    }

    func spreadViewPagesDidChange(_ spreadView: EPUBSpreadView) {
        if paginationView?.currentView == spreadView {
            updateCurrentLocation()
        }
    }

    func spreadView(_ spreadView: EPUBSpreadView, present viewController: UIViewController) {
        present(viewController, animated: true)
    }

    func spreadViewDidTerminate() {
        reloadSpreads()
    }
}

extension EPUBNavigatorViewController: EditingActionsControllerDelegate {
    func editingActionsDidPreventCopy(_ editingActions: EditingActionsController) {
        delegate?.navigator(self, presentError: .copyForbidden)
    }

    func editingActions(_ editingActions: EditingActionsController, shouldShowMenuForSelection selection: Selection) -> Bool {
        delegate?.navigator(self, shouldShowMenuForSelection: selection) ?? true
    }

    func editingActions(_ editingActions: EditingActionsController, canPerformAction action: EditingAction, for selection: Selection) -> Bool {
        delegate?.navigator(self, canPerformAction: action, for: selection) ?? true
    }
}

extension EPUBNavigatorViewController: PaginationViewDelegate {
    func paginationView(_ paginationView: any PaginationContainerView, pageViewAtIndex index: Int) -> (UIView & PageView)? {
        let spread = spreads[index]
        let spreadViewType = (publication.metadata.layout == .fixed) ? EPUBFixedSpreadView.self : EPUBReflowableSpreadView.self
        let spreadView = spreadViewType.init(
            viewModel: viewModel,
            spread: spread,
            scrollMode: spreadScrollMode,
            scripts: [],
            animatedLoad: false
        )
        spreadView.delegate = self

        let userContentController = spreadView.webView.configuration.userContentController
        delegate?.navigator(self, setupUserScripts: userContentController)

        return spreadView
    }

    func paginationViewDidUpdateViews(_ paginationView: any PaginationContainerView) {
        paginationViewDidUpdateViews(paginationView, aanelCause: .unspecified)
    }

    func paginationViewDidUpdateViews(
        _ paginationView: any PaginationContainerView,
        aanelCause: AanelLocationCause
    ) {
        aanelNoteLocationCause(aanelCause)
        // Note that you should set the delegate before you load views
        // otherwise, when open the publication, you may miss the first
        // invocation.
        updateCurrentLocation()
    }

    func paginationView(_ paginationView: any PaginationContainerView, positionCountAtIndex index: Int) -> Int {
        spreads[index].positionCount(in: readingOrder, positionsByReadingOrder: positionsByReadingOrder)
    }
}
