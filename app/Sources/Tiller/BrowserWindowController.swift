import AppKit

/// One profile's browser, holding its tabs, in a `BrowserWindowHost`'s
/// window, which holds one or, with Profile Tabs, every profile. With tabs
/// along the top, the toolbar has back, forward, reload, the tabs, a new-tab
/// button, extension buttons, the profile's name when there are several, and
/// the agent panel toggle, and the address bar sits in a row under it. With
/// tabs in a sidebar, the address bar takes the tabs' place in the toolbar,
/// and the page is a card between the sidebar on the left and the agent
/// panel on the right. Its toolbar and address bar are in the window only
/// while it is the one shown.
@MainActor
final class BrowserWindowController: NSResponder, NSToolbarDelegate,
    NSMenuItemValidation, NSSplitViewDelegate, TabDelegate, TabStripDelegate, AgentPanelDelegate
{
    var onClose: (() -> Void)?
    let profile: ProfileContext
    /// The window holding this browser.
    weak var host: BrowserWindowHost?
    /// The window while this browser is the one it shows, else nil, so a
    /// hidden profile never takes the keyboard or brings the window forward.
    var window: NSWindow? { isShown ? host?.window : nil }
    var isShown: Bool { host?.shown === self }
    /// The browser's views, which its host puts in the window.
    var rootView: NSView { splitView }
    /// The toolbar the window has while this browser is shown.
    private var toolbar: NSToolbar?

    private let splitView = ChromeSplitView()
    private var tabLayout: TabLayout
    /// Holds the tabs while they are vertical. Hidden otherwise.
    private let sidebar = TabSidebarView()
    /// The sidebar's width while it isn't collapsed.
    private var sidebarWidth = TabSidebarView.defaultWidth
    /// True while `fitSidebar` moves the divider.
    private var fittingSidebar = false
    private lazy var sidebarMinWidth = sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
    private lazy var sidebarMaxWidth = sidebar.widthAnchor.constraint(lessThanOrEqualToConstant: 0)
    /// Holds every tab's view. The selected one is on top, and the others are
    /// hidden unless an agent woke them.
    private let contentView = PageCardView()
    private let agentPanel: AgentPanelView
    /// Where the panel is going. It stays unhidden while it slides out.
    private var agentPanelShown: Bool
    /// Counts toggles, so a slide's completion knows a later toggle took over.
    private var agentToggleCount = 0
    private let agentButton = NSButton()
    /// A dot on the agent button while a chat works behind a hidden panel.
    private let agentBadge = AgentBadgeView()
    private let tabStrip = TabStripView()
    private let addressBar = AddressBarView(frame: NSRect(x: 0, y: 0, width: 800, height: 40))
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let reloadButton = NSButton()
    private var reloadItem: NSToolbarItem?
    /// Whether the reload button shows Stop, or nil before the first tab.
    private var showsStop: Bool?
    private let newTabButton = NSButton()
    /// Names the profile and opens the Profiles menu. Hidden with one profile.
    private let profileButton = NSButton()
    /// Extension buttons. Hidden when no extension is loaded.
    private let extensionBar = ExtensionBarView()
    /// Hidden until the first download of the run.
    private let downloadsButton = DownloadsButton()
    private var downloadsPopover: NSPopover?
    private var siteInfoPopover: NSPopover?
    /// The extension popup while one is open.
    private var extensionPopover: ExtensionPopover?
    /// Nil while there is only one profile.
    private var profileName: String?
    private lazy var suggestions = AddressSuggestions(addressBar: addressBar, profile: profile)
    private lazy var findBar: FindBar = {
        let bar = FindBar()
        bar.onChange = { [weak self] text in self?.find(text) }
        bar.onStep = { [weak self] forward in self?.findAgain(forward: forward) }
        bar.onClose = { [weak self] in self?.hideFindBar(focusPage: true) }
        return bar
    }()
    /// Whether the find bar is up. It stays in the view while it fades out.
    private var findBarShown = false
    /// Asks about the selected tab's first camera or microphone request, or
    /// its request to open another app.
    private lazy var permissionBar: PermissionBar = {
        let bar = PermissionBar()
        bar.onAnswer = { [weak self] answer in self?.answerPermissionBar(answer) }
        bar.onOpenSettings = { [weak self] in self?.openMediaSettings() }
        return bar
    }()
    /// Whether the media bar is up. It stays in the view while it fades out.
    private var permissionBarShown = false
    /// Shown over the selected tab while it is blank.
    private lazy var startPage: StartPageView = {
        let view = StartPageView(profile: profile)
        view.onOpen = { [weak self] url, disposition in self?.open(url, disposition) }
        return view
    }()
    /// Whether the start page is fading out, to be taken away when it ends.
    private var startPageFading = false
    /// The import sheet while it is up.
    private var chromeImport: ChromeImportController?
    /// The link under the mouse, at the bottom left of the page.
    private let statusBubble = StatusBubbleView()
    /// run_task at work on the selected tab: its step, a Stop button and a
    /// ring on what it acts on.
    private lazy var jevOverlay = JevOverlay(
        container: contentView,
        selectedTab: { [weak self] in self?.selectedTab?.id },
        hostView: { [weak self] id in self?.tabs.first { $0.id == id }?.hostView }
    )
    /// The tab whose page has the whole screen, while one does.
    private var fullscreenTab: Tab?
    /// Whether the window was in full screen already when the page took the
    /// screen, in which case leaving is the user's to do.
    private var windowWasFullScreen = false
    /// Set while AppKit animates into or out of full screen, when another
    /// toggle would be ignored.
    private var inFullScreenTransition = false
    /// A page gave the screen back while the window was still on its way
    /// into full screen, so the window leaves once it has arrived.
    private var leaveFullScreenWhenSettled = false
    /// Whether the window's full screen is one a page asked for, as opposed
    /// to one the user chose, which a page's exit must leave alone.
    private var windowFullScreenForPage = false

    /// The tab strip's width, kept to what the toolbar has room for. A larger
    /// preference makes the toolbar move the whole strip into its overflow menu.
    private lazy var tabStripWidth = tabStrip.widthAnchor.constraint(equalToConstant: 600)
    private lazy var tabStripHeight = tabStrip.heightAnchor.constraint(equalToConstant: 28)
    /// The address bar's size in the toolbar, fitted like the tab strip's.
    private lazy var addressWidth = addressBar.widthAnchor.constraint(equalToConstant: 600)
    private lazy var addressHeight = addressBar.heightAnchor.constraint(equalToConstant: Theme.Capsule.height)
    /// Holds the address bar while the tabs are along the top.
    private var addressAccessory: NSTitlebarAccessoryViewController?

    private var tabs: [Tab] = []
    private var selectedTab: Tab?
    /// What extensions' tabs and windows APIs know this window by.
    private(set) lazy var extensionWindowKey = ExtensionWindows.makeKey()
    /// The browser ids of the tabs with a page, in order, and the selected
    /// tab's, for extensions' tabs and windows APIs.
    var extensionTabs: (ids: [Int32], active: Int32) {
        (tabs.map(\.browserID).filter { $0 >= 0 }, selectedTab?.browserID ?? -1)
    }
    /// Set while every tab closes for a quit or the window closing, so the
    /// session saved just before keeps them all. A page that cancels its
    /// beforeunload leaves tabs open, and the next thing done with the tabs
    /// clears it.
    private var closingAll = false
    /// Tabs an agent woke, each with the timer that hides it again.
    private var wakeTimers: [ObjectIdentifier: DispatchWorkItem] = [:]
    /// How long a tab stays awake after an agent's last click, type or screenshot.
    private static let wakeDuration: TimeInterval = 30
    /// Unloads tabs left unused past the profile's delay.
    private var unloadTimer: Timer?
    /// Unloads tabs when the Mac runs short of memory.
    private var memoryPressure: DispatchSourceMemoryPressure?
    /// How often the timer looks for tabs to unload.
    private static let unloadCheckInterval: TimeInterval = 60

    /// Opens the `restored` tabs, then `url` in a selected tab after them. With
    /// no `url`, selects the restored tab at `selected`. One of the two must
    /// give at least one tab.
    /// The browser goes into `host`, shown there when `show` is set, before
    /// its tabs open, since a tab's page starts only inside a window.
    init(
        profile: ProfileContext, host: BrowserWindowHost, show: Bool, restoring restored: [SessionStore.SavedTab],
        selected: Int, opening url: String?
    ) {
        self.profile = profile
        tabLayout = Settings.tabLayout
        agentPanel = AgentPanelView(profile: profile, frame: NSRect(x: 0, y: 0, width: 360, height: 600))
        agentPanelShown = profile.settings.defaults.bool(forKey: Self.agentVisibleKey)
        super.init()

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.addArrangedSubview(sidebar)
        splitView.addArrangedSubview(contentView)
        splitView.addArrangedSubview(agentPanel)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 1)
        // Above the page, so the sidebar and the panel keep their widths when
        // the window resizes, and under the priority of a divider drag (490),
        // which must win.
        splitView.setHoldingPriority(.init(270), forSubviewAt: 0)
        splitView.setHoldingPriority(.init(260), forSubviewAt: 2)
        splitView.delegate = self
        sidebarMinWidth.isActive = true
        sidebarMaxWidth.isActive = true
        sidebar.isHidden = tabLayout != .vertical
        sidebar.isCollapsed = Settings.sidebarCollapsed
        if Settings.sidebarWidth > 0 { sidebarWidth = Settings.sidebarWidth }
        agentPanel.widthAnchor.constraint(greaterThanOrEqualToConstant: 280).isActive = true
        contentView.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
        agentPanel.delegate = self
        agentPanel.isHidden = !agentPanelShown
        agentPanel.wantsLayer = true
        // Not the name used while there were two panes, whose saved widths
        // don't fit three.
        // Read before the name is set, since setting it saves the frames.
        let splitName = Self.autosaveName("TillerSplit", profile: profile)
        let hasSavedSplit = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames " + splitName) != nil
        splitView.autosaveName = splitName

        // With no widths saved yet, the split view would give the panel every
        // point the page can spare, since the panel holds its width harder.
        // The panel starts at its own width instead.
        if agentPanelShown, !hasSavedSplit {
            // Once the window has laid out, so the split view has its width.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let position = max(
                        self.splitView.bounds.width - Self.defaultAgentPanelWidth,
                        self.splitView.minPossiblePositionOfDivider(at: 1)
                    )
                    self.splitView.setPosition(position, ofDividerAt: 1)
                }
            }
        }

        configureControls()
        statusBubble.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(statusBubble, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            statusBubble.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            statusBubble.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            statusBubble.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.6),
        ])
        tabStrip.delegate = self
        applyTabLayout()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(passwordsChanged(_:)), name: .passwordsDidChange, object: profile.passwords)
        center.addObserver(self, selector: #selector(tabLayoutChanged(_:)), name: .tabLayoutDidChange, object: nil)
        center.addObserver(self, selector: #selector(sidebarChanged(_:)), name: .sidebarDidChange, object: nil)
        center.addObserver(self, selector: #selector(themeChanged(_:)), name: .themeDidChange, object: nil)
        center.addObserver(self, selector: #selector(addressDisplayChanged(_:)), name: .addressDisplayDidChange, object: nil)
        center.addObserver(self, selector: #selector(downloadsChanged(_:)), name: .downloadsDidChange, object: nil)
        center.addObserver(self, selector: #selector(downloadStarted(_:)), name: .downloadDidStart, object: nil)
        watchForUnloading()
        host.add(self, show: show)
        // Restored tabs load when first selected.
        for saved in restored {
            openTab(url: saved.isBlank ? "about:blank" : saved.url, select: false, restoring: saved, lazily: true)
        }
        if let url {
            openTab(url: url, select: true)
        } else {
            select(tabs[min(max(selected, 0), tabs.count - 1)])
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The default profile keeps the names from before profiles shared a
    /// process; the others get their own, so their windows keep their places.
    private static func autosaveName(_ name: String, profile: ProfileContext) -> String {
        profile.id == Profiles.defaultID ? name : name + "." + profile.id
    }

    /// Whether `other` belongs to this window: a sheet, popover or child.
    func ownsChild(_ other: NSWindow) -> Bool {
        var parent = other.parent ?? other.sheetParent
        while let current = parent {
            if current === host?.window { return true }
            parent = current.parent ?? current.sheetParent
        }
        return false
    }

    // MARK: In the window

    /// Puts the toolbar and the address bar in `window`, as the host shows
    /// this browser.
    func install(in window: NSWindow) {
        window.toolbar = toolbar
        // Its items exist only once it is in a window.
        showToolbarItem(Item.extensions, !extensionBar.isEmpty)
        showToolbarItem(Item.downloads, !DownloadStore.shared.downloads.isEmpty)
        showToolbarItem(Item.profile, showsProfileButton)
        if let addressAccessory { window.addTitlebarAccessoryViewController(addressAccessory) }
        window.titlebarSeparatorStyle = tabLayout == .vertical ? .none : .automatic
        applyTheme()
        updateProfileButton()
        updateWindowTitle()
        fitTabStrip()
        if fullscreenTab != nil { hideChromeForFullscreen() }
    }

    /// Takes the address bar out of `window`, as the host shows another
    /// browser or lets this one go.
    func uninstall(from window: NSWindow) {
        suggestions.hide(animated: false)
        siteInfoPopover?.close()
        downloadsPopover?.close()
        extensionPopover?.close()
        if let addressAccessory, let index = window.titlebarAccessoryViewControllers.firstIndex(of: addressAccessory) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
    }

    /// Shown in the window: the keyboard goes to the page, or to the
    /// address bar on a blank tab.
    func didShow() {
        guard let selectedTab else { return }
        if selectedTab.isBlank { openLocation(nil) } else { selectedTab.focus() }
    }

    /// Whether an agent keeps any of the tabs drawing.
    var isAwake: Bool { !wakeTimers.isEmpty }
    var hasFullscreenPage: Bool { fullscreenTab != nil }
    var isAgentBusy: Bool { agentPanel.isBusy }

    /// Its tabs and the page in front, for the profile's tip on the rail.
    var summary: String? {
        guard let selectedTab else { return nil }
        let count = tabs.count == 1 ? "1 tab" : "\(tabs.count) tabs"
        let title = selectedTab.displayTitle
        return title.isEmpty ? count : "\(count) · \(title)"
    }

    // MARK: Tabs

    /// Opens `url` in a new tab at `index`, or at the end. A `restoring` tab
    /// shows its saved title and isn't saved to history again. A tab opened
    /// `lazily` loads when it is first selected, and the caller updates the
    /// tab strip. A tab in a `group`, or a `restoring` one that was in one,
    /// joins that group.
    @discardableResult
    private func openTab(
        url: String, select: Bool, at index: Int? = nil, restoring saved: SessionStore.SavedTab? = nil,
        lazily: Bool = false, adopting: Bool = false, group: TabGroup? = nil
    ) -> Tab {
        closingAll = false
        let tab = Tab(profile: profile)
        tab.delegate = self
        tab.group = group ?? saved.flatMap(restoredGroup)
        if let saved { tab.recordedVisit = (saved.url, saved.title) }
        // Creating the tab's page takes the window's keyboard; a tab opened
        // behind gives it back to whatever had it, the page or the panel.
        let responder = window?.firstResponder
        tabs.insert(tab, at: min(index ?? tabs.endIndex, tabs.endIndex))

        host?.window?.layoutIfNeeded()
        tab.hostView.frame = contentView.bounds
        tab.hostView.autoresizingMask = [.width, .height]
        tab.hostView.isHidden = true
        // Under the find bar, which shares this view.
        contentView.addSubview(tab.hostView, positioned: .below, relativeTo: nil)
        if lazily {
            tab.prepare(url: url, title: saved?.title ?? "")
            return tab
        }
        if adopting { tab.adoptPopup(url: url) } else { tab.start(url: url, title: saved?.title ?? "") }

        if select {
            self.select(tab)
        } else {
            tabStrip.update(tabs: tabs, selected: selectedTab)
            saveSession()
        }
        if !select, let responder, window?.firstResponder !== responder { window?.makeFirstResponder(responder) }
        return tab
    }

    /// `resumeSaving` is false only when a closing tab hands the selection on.
    private func select(_ tab: Tab, resumeSaving: Bool = true) {
        if resumeSaving { closingAll = false }
        if tab !== selectedTab {
            hideFindBar(focusPage: false)
            statusBubble.show("")
            if let fullscreenTab, fullscreenTab !== tab { fullscreenTab.exitFullscreen() }
        }
        if let old = selectedTab {
            old.lastActive = Date()
            if !isAwake(old) { old.hostView.isHidden = true }
        }
        // Over the tabs an agent keeps awake, and under the status bubble.
        // The find bar closed above.
        if tab !== selectedTab {
            contentView.addSubview(tab.hostView, positioned: .above, relativeTo: nil)
            contentView.addSubview(statusBubble, positioned: .above, relativeTo: nil)
            jevOverlay.bringToFront()
        }
        let changed = tab !== selectedTab
        selectedTab = tab
        if changed {
            jevOverlay.selectionChanged()
            updatePermissionBar()
        }
        tab.lastActive = Date()
        tab.hostView.isHidden = false
        start(tab)
        tabStrip.update(tabs: tabs, selected: tab)
        showState(of: tab)
        addressBar.setProgress(tab.progress, loading: tab.isLoading, animated: false)
        saveSession()
        // A hidden profile's tab, as one an agent selects, leaves the
        // keyboard where it is.
        guard isShown else { return }
        if tab.isBlank {
            openLocation(nil)
        } else {
            tab.focus()
        }
    }

    /// Starts a restored tab's browser, if it is still waiting.
    private func start(_ tab: Tab) {
        guard !tab.isStarted else { return }
        tab.hostView.frame = contentView.bounds
        tab.startIfNeeded()
    }

    /// Keeps a tab drawing behind the selected one for `wakeDuration`, so an
    /// agent can click, type and take screenshots in it. Chromium treats a
    /// hidden view's page as hidden: it stops drawing, and input to it stalls
    /// for seconds or is dropped. A covered view counts as visible.
    private func wake(_ tab: Tab) -> Bool {
        start(tab)
        let woke = tab.hostView.isHidden
        if woke {
            // Under the selected tab. Views are moved only while hidden: sorting
            // them all made Chromium count every hidden page as visible again.
            contentView.addSubview(tab.hostView, positioned: .below, relativeTo: nil)
            tab.hostView.isHidden = false
        }
        let key = ObjectIdentifier(tab)
        wakeTimers[key]?.cancel()
        let sleep = DispatchWorkItem { [weak self, weak tab] in
            MainActor.assumeIsolated {
                guard let self, let tab else { return }
                self.wakeTimers[ObjectIdentifier(tab)] = nil
                tab.lastActive = Date()
                if tab !== self.selectedTab { tab.hostView.isHidden = true }
                self.host?.awakeChanged(self)
            }
        }
        wakeTimers[key] = sleep
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeDuration, execute: sleep)
        host?.awakeChanged(self)
        return woke
    }

    private func isAwake(_ tab: Tab) -> Bool {
        wakeTimers[ObjectIdentifier(tab)] != nil
    }

    // MARK: Unloading

    /// Checks for tabs to unload every minute, and whenever the Mac reports
    /// memory pressure.
    private func watchForUnloading() {
        unloadTimer = Timer.scheduledTimer(withTimeInterval: Self.unloadCheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.unload(self.unloadCandidates(unusedFor: Settings.tabUnloadDelay.interval))
            }
        }
        unloadTimer?.tolerance = 10
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self, let event = source?.data else { return }
                self.memoryPressureChanged(critical: event.contains(.critical))
            }
        }
        source.resume()
        memoryPressure = source
    }

    /// Short of memory: the half of the background tabs unused longest
    /// unload, or all of them when it is critical. A tab just left gets a
    /// minute's grace before a warning takes it.
    private func memoryPressureChanged(critical: Bool) {
        let candidates = unloadCandidates(unusedFor: critical ? 0 : 60)
        unload(critical ? candidates : Array(candidates.prefix((candidates.count + 1) / 2)))
    }

    /// Loaded tabs that may unload, unused longest first: not the one in
    /// front, one an agent keeps awake or waits on, or one with the screen.
    private func unloadCandidates(unusedFor minimum: TimeInterval) -> [Tab] {
        guard Settings.unloadsInactiveTabs, !closingAll else { return [] }
        let now = Date()
        let waitedOn = Set(Self.loadWaiters.map { ObjectIdentifier($0.tab) })
        return tabs
            .filter { tab in
                tab.isStarted && tab !== selectedTab && tab !== fullscreenTab && !isAwake(tab)
                    && !waitedOn.contains(ObjectIdentifier(tab)) && now.timeIntervalSince(tab.lastActive) >= minimum
            }
            .sorted { $0.lastActive < $1.lastActive }
    }

    /// The core may keep a tab whose page is in use. Such a tab is tried again
    /// only once the delay has passed once more.
    private func unload(_ tabs: [Tab]) {
        for tab in tabs {
            tab.lastActive = Date()
            tab.unload()
        }
    }

    /// Opens `url` for an extension's `chrome.tabs.create`, at `index` or at
    /// the end, and returns the new tab's browser id.
    func openTabForExtension(url: String, select: Bool, at index: Int?) -> Int32 {
        openTab(url: url, select: select, at: index).browserID
    }

    /// Selects or closes the tab with `browserID` for an extension. False when
    /// it isn't one of this window's.
    func selectTabForExtension(browserID: Int32) -> Bool {
        guard let tab = tabs.first(where: { $0.browserID == browserID }) else { return false }
        select(tab)
        return true
    }

    func closeTabForExtension(browserID: Int32) -> Bool {
        guard let tab = tabs.first(where: { $0.browserID == browserID }) else { return false }
        requestClose(tab)
        return true
    }

    /// Asks a tab to close on the user's or an agent's behalf.
    private func requestClose(_ tab: Tab) {
        closingAll = false
        tab.close()
    }

    /// Takes the tab out of the window once CEF has agreed to close it.
    private func remove(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        if tab === fullscreenTab { self.tab(tab, fullscreenChanged: false) }
        wakeTimers.removeValue(forKey: ObjectIdentifier(tab))?.cancel()
        host?.awakeChanged(self)
        failLoadWaits(for: tab)
        jevOverlay.tabClosed(tab.id)
        if !closingAll && !tab.isBlank {
            profile.session.pushClosedTab(saved(tab), at: index)
        }
        // A last tab closing on its own leaves the new tab page in its place.
        // It opens before the old view goes, so CEF never runs out of
        // browsers and quits. Closing the window or profile doesn't.
        if tabs.count == 1 && !closingAll {
            newTab(nil)
        }
        tab.detach()
        // Tearing down the view is what lets CEF finish closing the browser.
        tab.hostView.removeFromSuperview()
        tabs.remove(at: index)

        // Closing the profile or window keeps the session saved before it
        // started closing, so the next launch reopens those tabs.
        guard !tabs.isEmpty else {
            selectedTab = nil
            tabStrip.update(tabs: [], selected: nil)
            host?.browserDidClose(self)
            return
        }
        if tab === selectedTab {
            selectedTab = nil
            let next = tabs[min(index, tabs.count - 1)]
            // While every tab closes, a tab that never loaded is left alone:
            // selecting it would start its browser, which keeps Tiller running
            // after the others are gone.
            if closingAll && !next.isStarted {
                tabStrip.update(tabs: tabs, selected: nil)
                updatePermissionBar()
            } else {
                select(next, resumeSaving: false)
            }
        } else {
            tabStrip.update(tabs: tabs, selected: selectedTab)
            saveSession()
        }
    }

    /// Records the tabs for the next launch. Does nothing while they all close.
    private func saveSession() {
        guard !closingAll else { return }
        let selected = selectedTab.flatMap { selected in tabs.firstIndex { $0 === selected } } ?? 0
        profile.session.setOpenTabs(tabs.map(saved), selected: selected)
    }

    /// What the session keeps of a tab.
    private func saved(_ tab: Tab) -> SessionStore.SavedTab {
        .init(url: tab.url, title: tab.title, group: tab.group?.key, groupTitle: tab.group?.title, groupColor: tab.group?.color)
    }

    // MARK: Tab groups

    /// The window's group with `key`, while it has a tab.
    private func group(_ key: String) -> TabGroup? {
        tabs.lazy.compactMap(\.group).first { $0.key == key }
    }

    /// The group a saved tab was in: the one open with its key, else the
    /// same group again, as a tab reopened after its group's last one closed.
    private func restoredGroup(_ saved: SessionStore.SavedTab) -> TabGroup? {
        guard let key = saved.group else { return nil }
        return group(key) ?? TabGroup(
            key: key, title: saved.groupTitle ?? TabGroup.sharedTitle,
            color: saved.groupColor ?? TabGroup.freeColor(used: tabs.compactMap(\.group?.color))
        )
    }

    /// The group an agent's or the CLI's new tab joins, made if it's new.
    private func groupForNewTab(label: String?, chat: String?) -> TabGroup {
        let key = TabGroup.key(label: label, chat: chat)
        let title = title(forGroup: key, label: label)
        if let existing = group(key) {
            existing.title = title
            return existing
        }
        return TabGroup(key: key, title: title, color: TabGroup.freeColor(used: tabs.compactMap(\.group?.color)))
    }

    /// A label group shows its label, a chat's group the chat's title.
    private func title(forGroup key: String, label: String?) -> String {
        if let label = label?.trimmingCharacters(in: .whitespaces), !label.isEmpty { return label }
        if key.hasPrefix("chat:"), let title = agentPanel.chatTitle(String(key.dropFirst(5))) { return title }
        return group(key)?.title ?? (key.hasPrefix("chat:") ? "Chat" : TabGroup.sharedTitle)
    }

    /// A chat's title changes after its first turn; its group follows the
    /// next time the chat acts on a tab.
    private func refreshGroupTitle(chat: String) {
        guard let group = group("chat:" + chat), let title = agentPanel.chatTitle(chat), title != group.title else { return }
        group.title = title
        tabStrip.update(tabs: tabs, selected: selectedTab)
        saveSession()
    }

    /// Takes the tabs out of their group. They stay open where they are.
    private func ungroup(_ group: TabGroup) {
        for tab in tabs where tab.group === group { tab.group = nil }
        tabStrip.update(tabs: tabs, selected: selectedTab)
        saveSession()
    }

    private func removeFromGroup(_ tab: Tab) {
        tab.group = nil
        tabStrip.update(tabs: tabs, selected: selectedTab)
        saveSession()
    }

    /// Saves the session as it stands and stops saving while every tab closes,
    /// so the next launch gets them all back.
    func freezeSession() {
        saveSession()
        closingAll = true
        profile.session.flush()
    }

    private func showState(of tab: Tab) {
        addressBar.show(tab.url)
        showLoading(tab.isLoading)
        backButton.isEnabled = tab.canGoBack
        forwardButton.isEnabled = tab.canGoForward
        updateWindowTitle()
        addressBar.keyButton.setShown(!savedLogins(for: tab).isEmpty)
        addressBar.showZoom(tab.zoomFactor)
        updateStartPage(for: tab)
    }

    /// Puts the start page over `tab` while it is blank, and takes it away once
    /// the page it goes to has arrived.
    private func updateStartPage(for tab: Tab) {
        if tab.isBlank || tab.isLeavingBlank {
            let fading = startPageFading
            startPageFading = false
            if startPage.superview === tab.hostView {
                // Blank again while it faded out: it comes back.
                guard fading else { return }
                withEasing(Theme.Duration.quick) { startPage.animator().alphaValue = 1 }
            } else {
                // Moved from a tab it was fading out over: its fade stops.
                startPage.layer?.removeAllAnimations()
                startPage.alphaValue = 1
                startPage.frame = tab.hostView.bounds
                startPage.autoresizingMask = [.width, .height]
                tab.hostView.addSubview(startPage, positioned: .above, relativeTo: nil)
                startPage.playEntrance()
            }
            startPage.reload()
        } else if startPage.superview === tab.hostView, !startPageFading {
            startPageFading = true
            // The page fades in from under it rather than cutting in.
            fadeOut(startPage) { [weak self] in
                guard let self, self.startPageFading else { return }
                self.startPageFading = false
                self.startPage.removeFromSuperview()
                self.startPage.alphaValue = 1
            }
        }
    }

    /// Saves the page to history once it has loaded, and again whenever its
    /// URL or title changes after that.
    private func recordHistory(_ tab: Tab) {
        guard tab.url.hasPrefix("http://") || tab.url.hasPrefix("https://") else { return }
        if let icon = tab.faviconPNG, icon != tab.recordedIcon {
            profile.history.setIcon(icon, for: tab.url)
            tab.recordedIcon = icon
        }
        guard !tab.isLoading else { return }
        if tab.recordedVisit?.url != tab.url {
            profile.history.recordVisit(url: tab.url, title: tab.title, typed: tab.typedNavigation)
            tab.typedNavigation = false
        } else if tab.recordedVisit?.title != tab.title {
            profile.history.setTitle(tab.title, for: tab.url)
        } else {
            return
        }
        tab.recordedVisit = (tab.url, tab.title)
    }

    // MARK: TabDelegate

    func tabDidChange(_ tab: Tab) {
        recordHistory(tab)
        saveSession()
        tabStrip.refresh(tab)
        loadStateChanged(tab)
        if tab === selectedTab {
            showState(of: tab)
            addressBar.setProgress(tab.progress, loading: tab.isLoading)
        }
    }

    func tab(_ tab: Tab, foundMatches count: Int, active: Int, final: Bool) {
        guard tab === selectedTab, findBarShown, !findBar.text.isEmpty else { return }
        findBar.showCount((count, active))
    }

    func tabProgressChanged(_ tab: Tab) {
        if tab === selectedTab { addressBar.setProgress(tab.progress, loading: tab.isLoading) }
    }

    /// A link to a new tab, by target=_blank or a modifier. A page behind
    /// the selected one, as an agent works in, opens it behind too, and a
    /// grouped page's tab joins its group.
    func tab(_ tab: Tab, openInNewTab url: String, background: Bool) {
        let background = TabGroup.opensInBackground(requested: background, openerSelected: tab === selectedTab)
        openTab(url: url, select: !background, at: tabs.firstIndex { $0 === tab }.map { $0 + 1 }, group: tab.group)
    }

    /// A script's `window.open` into a tab, which keeps `window.opener`. Placed
    /// and grouped as a link's, while CEF creates its page, so no load
    /// comes before it.
    func tab(_ tab: Tab, openPopup url: String, background: Bool) -> Tab? {
        let background = TabGroup.opensInBackground(requested: background, openerSelected: tab === selectedTab)
        return openTab(
            url: url, select: !background, at: tabs.firstIndex { $0 === tab }.map { $0 + 1 }, adopting: true, group: tab.group
        )
    }

    /// Whether a sized popup, as a sign-in window, a page of `tab` opens
    /// should show without the keyboard: the page is an agent's, behind
    /// the selected one.
    func tabKeepsPopupsBehind(_ tab: Tab) -> Bool {
        tab.group != nil && tab !== selectedTab
    }

    func tab(_ tab: Tab, statusChanged text: String) {
        guard tab === selectedTab else { return }
        statusBubble.show(text)
    }

    /// A page taking the screen takes the window to full screen with the
    /// sidebar and the panel out of the way; giving it back puts them back.
    func tab(_ tab: Tab, fullscreenChanged fullscreen: Bool) {
        // A hidden profile's page can't have the screen either.
        guard let window else { return fullscreen ? tab.exitFullscreen() : () }
        if fullscreen {
            // A page behind the selected one, as one an agent works in,
            // can't have the screen: Chromium would hold it fullscreen all the same.
            guard tab === selectedTab else { return tab.exitFullscreen() }
            guard fullscreenTab == nil else { return }
            fullscreenTab = tab
            windowWasFullScreen = window.styleMask.contains(.fullScreen) && !windowFullScreenForPage
            leaveFullScreenWhenSettled = false
            statusBubble.show("")
            hideChromeForFullscreen()
            roundPage()
            if !windowWasFullScreen { enterFullScreenForPage() }
        } else {
            guard tab === fullscreenTab else { return }
            fullscreenTab = nil
            // Back to what the layout and the panel toggle say, not to a
            // snapshot: either may have changed meanwhile.
            sidebar.isHidden = tabLayout != .vertical
            agentPanel.isHidden = !agentPanelShown
            addressAccessory?.isHidden = false
            window.toolbar?.isVisible = true
            host?.updateRail()
            splitView.adjustSubviews()
            if tabLayout == .vertical { fitSidebar() }
            roundPage()
            guard !windowWasFullScreen, window.styleMask.contains(.fullScreen) else { return }
            if inFullScreenTransition {
                // Still arriving. Leave once there; a toggle now would be ignored.
                leaveFullScreenWhenSettled = true
                return
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.fullscreenTab == nil, let window = self.window,
                        window.styleMask.contains(.fullScreen), !self.inFullScreenTransition
                    else { return }
                    window.toggleFullScreen(nil)
                }
            }
        }
    }

    /// Takes the sidebar, the panel, the address bar and the toolbar out of
    /// the way of a page that has the screen.
    private func hideChromeForFullscreen() {
        sidebar.isHidden = true
        agentPanel.isHidden = true
        addressAccessory?.isHidden = true
        window?.toolbar?.isVisible = false
        host?.updateRail()
        splitView.adjustSubviews()
    }

    /// Takes the window to full screen for the page, on the next turn: this
    /// is reached from a Chromium callback, where AppKit won't start the
    /// transition. Nothing happens while the window is already there or on
    /// its way; `windowDidExitFullScreen` tries again after a way out.
    private func enterFullScreenForPage() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.fullscreenTab != nil, let window = self.window,
                    !window.styleMask.contains(.fullScreen), !self.inFullScreenTransition
                else { return }
                self.windowFullScreenForPage = true
                window.toggleFullScreen(nil)
            }
        }
    }

    // The window's full screen, passed on by the host to every browser in it.

    func windowWillEnterFullScreen() {
        inFullScreenTransition = true
    }

    func windowDidEnterFullScreen() {
        inFullScreenTransition = false
        guard leaveFullScreenWhenSettled else { return }
        leaveFullScreenWhenSettled = false
        if fullscreenTab == nil { window?.toggleFullScreen(nil) }
    }

    /// The page keeps the window's content area, with the chrome out of the
    /// way, as other browsers do when the screen itself can't be had.
    func windowDidFailToEnterFullScreen() {
        inFullScreenTransition = false
        leaveFullScreenWhenSettled = false
        windowFullScreenForPage = false
    }

    /// Leaving full screen by the green button or a gesture takes the page
    /// out of its fullscreen too. The window is on its way out already, so
    /// the page's exit mustn't toggle it again.
    func windowWillExitFullScreen() {
        inFullScreenTransition = true
        leaveFullScreenWhenSettled = false
        guard let fullscreenTab else { return }
        windowWasFullScreen = true
        fullscreenTab.exitFullscreen()
    }

    /// A page that took the screen again while the window was on its way
    /// out gets its full screen now.
    func windowDidExitFullScreen() {
        inFullScreenTransition = false
        windowFullScreenForPage = false
        if fullscreenTab != nil, !windowWasFullScreen { enterFullScreenForPage() }
    }

    /// While a page has the screen, the toolbar stays away unless the mouse
    /// goes to the top, as it does in other browsers.
    func fullScreenPresentationOptions(_ proposedOptions: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        fullscreenTab == nil ? proposedOptions : proposedOptions.union([.autoHideToolbar, .autoHideMenuBar, .fullScreen])
    }

    func tabReadyToClose(_ tab: Tab) {
        remove(tab)
    }

    /// A tab brought to the front or woken while it unloaded loads again.
    func tabDidUnload(_ tab: Tab) {
        if tab === fullscreenTab { self.tab(tab, fullscreenChanged: false) }
        if tab === selectedTab || isAwake(tab) { start(tab) }
    }

    func tab(_ tab: Tab, performKeyEquivalent event: NSEvent) -> Bool {
        // Escape takes a page out of the fullscreen it asked for, as in Chrome.
        if event.keyCode == 53,  // Escape
            event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift])
        {
            guard tab === fullscreenTab else { return false }
            tab.exitFullscreen()
            return true
        }
        return performMenuKeyEquivalent(event)
    }

    // MARK: Camera and microphone

    /// Answers from the site's saved choice, or waits for the user, who sees
    /// the request on the tab once it is in front.
    func tab(_ tab: Tab, requestsMedia request: MediaRequest) {
        switch profile.settings.sitePermissions.decision(for: request.devices, origin: request.origin) {
        case .block:
            tab.answerMediaRequest(request, allow: false)
        case .allow:
            grantMedia(request, in: tab)
        case .ask:
            tab.mediaRequests.append(request)
            if tab === selectedTab { updatePermissionBar() }
        }
    }

    func tabDroppedMediaRequests(_ tab: Tab) {
        if tab === selectedTab { updatePermissionBar() }
    }

    /// Grants `request` once macOS lets Tiller use its devices, asking macOS
    /// first if it hasn't been asked. When it refuses, the request is denied
    /// and the tab says how to fix it.
    private func grantMedia(_ request: MediaRequest, in tab: Tab) {
        tab.mediaRequests.removeAll { $0.id == request.id }
        SystemMediaAccess.request(request.devices) { [weak self, weak tab] refused in
            guard let tab else { return }
            tab.answerMediaRequest(request, allow: refused.isEmpty)
            guard !refused.isEmpty else { return }
            tab.mediaRefused = refused
            if tab === self?.selectedTab { self?.updatePermissionBar() }
        }
    }

    private func answerPermissionBar(_ answer: PermissionBar.Answer) {
        // A click on a bar fading out answers nothing.
        guard permissionBarShown, let tab = selectedTab, let content = permissionBar.content else { return }
        if case .app(let request) = content {
            guard tab.appRequest == request else { return updatePermissionBar() }
            tab.appRequest = nil
            switch answer {
            case .allowAlways:
                profile.settings.sitePermissions.allowApp(request.scheme, origin: request.origin)
                NSWorkspace.shared.open(request.url)
            case .allowOnce:
                NSWorkspace.shared.open(request.url)
            case .block, .dismiss:
                break
            }
            return updatePermissionBar()
        }
        guard case .request(let request) = content else {
            tab.mediaRefused = []
            return updatePermissionBar()
        }
        guard tab.mediaRequests.contains(request) else { return updatePermissionBar() }
        let permissions = profile.settings.sitePermissions
        switch answer {
        case .block:
            permissions.set(.block, for: request.devices, origin: request.origin)
            tab.answerMediaRequest(request, allow: false)
        case .dismiss:
            tab.answerMediaRequest(request, allow: false)
        case .allowOnce:
            grantMedia(request, in: tab)
        case .allowAlways:
            permissions.set(.allow, for: request.devices, origin: request.origin)
            grantMedia(request, in: tab)
        }
        // A saved choice answers the site's other requests waiting here too.
        if answer == .block || answer == .allowAlways {
            for waiting in tab.mediaRequests where waiting.origin == request.origin {
                switch permissions.decision(for: waiting.devices, origin: waiting.origin) {
                case .block: tab.answerMediaRequest(waiting, allow: false)
                case .allow: grantMedia(waiting, in: tab)
                case .ask: break
                }
            }
        }
        updatePermissionBar()
    }

    private func openMediaSettings() {
        guard let tab = selectedTab else { return }
        SystemMediaAccess.openSettings(for: tab.mediaRefused)
        tab.mediaRefused = []
        updatePermissionBar()
    }

    // MARK: Other apps

    /// Opens the link at once when the site may always open its app, and
    /// otherwise asks on the tab once it is in front.
    func tab(_ tab: Tab, requestsApp request: AppRequest) {
        if profile.settings.sitePermissions.allowsApp(request.scheme, origin: request.origin) {
            NSWorkspace.shared.open(request.url)
            return
        }
        tab.appRequest = request
        if tab === selectedTab { updatePermissionBar() }
    }

    /// Shows the selected tab's first request, or what macOS refused it, at
    /// the top left of the page, over everything else there. Hides the bar
    /// when there is neither.
    private func updatePermissionBar() {
        let content: PermissionBar.Content? =
            if let request = selectedTab?.mediaRequests.first {
                .request(request)
            } else if let request = selectedTab?.appRequest {
                .app(request)
            } else if let refused = selectedTab?.mediaRefused, !refused.isEmpty {
                .refused(refused)
            } else {
                nil
            }
        guard let content else {
            guard permissionBarShown else { return }
            permissionBarShown = false
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Theme.reduceMotion ? 0 : Theme.Duration.quick
                permissionBar.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.permissionBarShown else { return }
                    self.permissionBar.removeFromSuperview()
                }
            }
            return
        }
        permissionBar.show(content)
        // Put back on top, as a tab selected since covers it.
        if contentView.subviews.last !== permissionBar {
            permissionBar.removeFromSuperview()
            permissionBar.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(permissionBar, positioned: .above, relativeTo: nil)
            NSLayoutConstraint.activate([
                permissionBar.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Theme.Padding.row),
                permissionBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Theme.Padding.panel),
                permissionBar.trailingAnchor.constraint(
                    lessThanOrEqualTo: contentView.trailingAnchor, constant: -Theme.Padding.panel),
            ])
        }
        guard !permissionBarShown else { return }
        permissionBarShown = true
        permissionBar.alphaValue = 0
        withEasing(Theme.Duration.quick) { permissionBar.animator().alphaValue = 1 }
        permissionBar.dropIn()
        NSAccessibility.post(element: permissionBar, notification: .announcementRequested, userInfo: [
            .announcement: permissionBar.accessibilityLabel() ?? "",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// Menu shortcuts win over the page, except the Edit menu's, so editors in
    /// the page keep their own undo, select all and so on.
    private func performMenuKeyEquivalent(_ event: NSEvent) -> Bool {
        guard let menu = NSApp.mainMenu else { return false }
        for item in menu.items {
            // Of the Edit menu, only Find goes before the page.
            let submenu = item.submenu?.title == MainMenu.editTitle
                ? item.submenu?.item(withTitle: MainMenu.findTitle)?.submenu : item.submenu
            if submenu?.performKeyEquivalent(with: event) == true { return true }
        }
        return false
    }

    // MARK: TabStripDelegate

    func tabStrip(_ strip: TabStripView, select tab: Tab) {
        if tab !== selectedTab { select(tab) }
    }

    func tabStrip(_ strip: TabStripView, close tab: Tab) {
        requestClose(tab)
    }

    func tabStrip(_ strip: TabStripView, move tab: Tab, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0 === tab }), tabs.indices.contains(index) else { return }
        closingAll = false
        tabs.insert(tabs.remove(at: from), at: index)
        tabStrip.update(tabs: tabs, selected: selectedTab)
        saveSession()
    }

    func tabStripNewTab(_ strip: TabStripView) {
        newTab(nil)
    }

    /// Right-click on a tab.
    func tabStrip(_ strip: TabStripView, menuFor tab: Tab) -> NSMenu? {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(MenuActionItem(title: "New Tab") { [weak self] in self?.newTab(nil) })
        menu.addItem(.separator())
        let reload = MenuActionItem(title: "Reload") { [weak self] in
            // A tab that isn't loaded loads its page instead.
            if tab.isStarted { tab.reload() } else { self?.start(tab) }
        }
        reload.isEnabled = !tab.isBlank
        menu.addItem(reload)
        let duplicate = MenuActionItem(title: "Duplicate Tab") { [weak self] in self?.duplicate(tab) }
        duplicate.isEnabled = !tab.isBlank
        menu.addItem(duplicate)
        menu.addItem(.separator())
        menu.addItem(MenuActionItem(title: "Close Tab") { [weak self] in self?.requestClose(tab) })
        let others = MenuActionItem(title: "Close Other Tabs") { [weak self] in self?.closeTabs { $0 !== tab } }
        others.isEnabled = tabs.count > 1
        menu.addItem(others)
        // Stacked in the sidebar, the later tabs are below this one.
        let right = MenuActionItem(title: tabLayout == .vertical ? "Close Tabs Below" : "Close Tabs to the Right") { [weak self] in
            guard let self, let index = self.tabs.firstIndex(where: { $0 === tab }) else { return }
            self.closeTabs { candidate in self.tabs.firstIndex { $0 === candidate }.map { $0 > index } ?? false }
        }
        right.isEnabled = index < tabs.count - 1
        menu.addItem(right)
        if let group = tab.group {
            menu.addItem(.separator())
            menu.addItem(MenuActionItem(title: "Remove from \(group.title)") { [weak self] in self?.removeFromGroup(tab) })
        }
        return menu
    }

    /// A click on a tab group's header.
    func tabStrip(_ strip: TabStripView, menuFor group: TabGroup) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = NSMenuItem(title: group.title, action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())
        menu.addItem(MenuActionItem(title: "Ungroup") { [weak self] in self?.ungroup(group) })
        menu.addItem(MenuActionItem(title: "Close Group") { [weak self] in self?.closeTabs { $0.group === group } })
        return menu
    }

    /// Opens the same page in a new tab right after `tab`.
    private func duplicate(_ tab: Tab) {
        openTab(url: tab.url, select: true, at: tabs.firstIndex { $0 === tab }.map { $0 + 1 })
    }

    /// Asks every tab `keep` rejects to close. Each page's beforeunload may
    /// still keep its own tab.
    private func closeTabs(where close: (Tab) -> Bool) {
        closingAll = false
        for tab in tabs where close(tab) { tab.close() }
    }

    // MARK: Actions (also reached from the menu through the responder chain)

    @objc func newTab(_ sender: Any?) {
        let settings = profile.settings
        openTab(url: settings.newTabPage == .homepage ? settings.homepageURL : "about:blank", select: true)
    }

    /// Opens `url` in a new selected tab and brings the window forward. A
    /// `background` tab goes after the selected one and leaves it in front.
    func openInNewTab(_ url: String, background: Bool = false) {
        if background {
            openTab(url: url, select: false, at: selectedTab.flatMap { tab in tabs.firstIndex { $0 === tab } }.map { $0 + 1 })
            return
        }
        openTab(url: url, select: true)
        window?.makeKeyAndOrderFront(nil)
    }

    @objc func closeTab(_ sender: Any?) {
        if let selectedTab { requestClose(selectedTab) }
    }

    /// Cmd+Shift+T: opens the last closed tab where it was.
    @objc func reopenClosedTab(_ sender: Any?) {
        guard let closed = profile.session.popClosedTab() else { return }
        openTab(url: closed.tab.url, select: true, at: closed.index, restoring: closed.tab)
    }

    @objc func selectNextTab(_ sender: Any?) { selectTab(offset: 1) }
    @objc func selectPreviousTab(_ sender: Any?) { selectTab(offset: -1) }

    /// Cmd+1 to Cmd+8 pick that tab, Cmd+9 the last one. The number is the menu item's tag.
    @objc func selectTabByNumber(_ sender: Any?) {
        guard let number = (sender as? NSMenuItem)?.tag, !tabs.isEmpty else { return }
        let index = number == 9 ? tabs.count - 1 : number - 1
        if tabs.indices.contains(index) { select(tabs[index]) }
    }

    private func selectTab(offset: Int) {
        guard let current = selectedTab, let index = tabs.firstIndex(where: { $0 === current }), tabs.count > 1 else { return }
        select(tabs[(index + offset + tabs.count) % tabs.count])
    }

    @objc func goBack(_ sender: Any?) { selectedTab?.goBack() }
    @objc func goForward(_ sender: Any?) { selectedTab?.goForward() }

    @objc func reloadOrStop(_ sender: Any?) {
        guard let tab = selectedTab else { return }
        tab.isLoading ? tab.stop() : tab.reload()
    }

    @objc func reloadPage(_ sender: Any?) { selectedTab?.reload() }
    @objc func stopLoading(_ sender: Any?) { selectedTab?.stop() }
    @objc func printPage(_ sender: Any?) { selectedTab?.print() }
    @objc func showDevTools(_ sender: Any?) { selectedTab?.showDevTools() }
    /// Opens the page's source in a tab after it, as Chrome does.
    @objc func viewPageSource(_ sender: Any?) {
        guard let tab = selectedTab else { return }
        openTab(url: "view-source:" + tab.url, select: true, at: tabs.firstIndex { $0 === tab }.map { $0 + 1 })
    }

    /// Moves the tabs between the toolbar and the sidebar.
    @objc func toggleTabSidebar(_ sender: Any?) {
        guard fullscreenTab == nil else { return }
        Settings.tabLayout = tabLayout == .vertical ? .horizontal : .vertical
    }

    // MARK: Zoom

    @objc func zoomIn(_ sender: Any?) { zoom(1) }
    @objc func zoomOut(_ sender: Any?) { zoom(-1) }
    @objc func actualSize(_ sender: Any?) { zoom(0) }

    private func zoom(_ step: Int32) {
        guard let tab = selectedTab else { return }
        tab.zoom(step)
        // Chromium applies the zoom on its next turn.
        DispatchQueue.main.async { [weak self, weak tab] in
            MainActor.assumeIsolated {
                guard let self, let tab, tab === self.selectedTab else { return }
                self.addressBar.showZoom(tab.zoomFactor)
            }
        }
    }

    // MARK: Find

    @objc func showFindBar(_ sender: Any?) {
        guard selectedTab != nil else { return }
        if !findBarShown {
            findBarShown = true
            // Put back on top, in case a tab was selected over it while it
            // faded out.
            findBar.removeFromSuperview()
            findBar.translatesAutoresizingMaskIntoConstraints = false
            findBar.alphaValue = 0
            contentView.addSubview(findBar, positioned: .above, relativeTo: nil)
            NSLayoutConstraint.activate([
                findBar.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Theme.Padding.row),
                findBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Theme.Padding.panel),
                // A narrow page squeezes the bar rather than cutting off its left side.
                findBar.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: Theme.Padding.panel),
            ])
            withEasing(Theme.Duration.quick) { findBar.animator().alphaValue = 1 }
            findBar.dropIn()
            if !findBar.text.isEmpty { find(findBar.text) }
        }
        window?.makeFirstResponder(findBar.field)
        findBar.field.currentEditor()?.selectAll(nil)
    }

    @objc func findNext(_ sender: Any?) { findAgain(forward: true) }
    @objc func findPrevious(_ sender: Any?) { findAgain(forward: false) }

    private func find(_ text: String) {
        guard let tab = selectedTab else { return }
        if text.isEmpty {
            tab.stopFinding()
            findBar.showCount(nil)
        } else {
            tab.find(text)
        }
    }

    private func findAgain(forward: Bool) {
        guard let tab = selectedTab, !findBar.text.isEmpty else { return showFindBar(nil) }
        if !findBarShown { showFindBar(nil) }
        tab.find(findBar.text, forward: forward, next: true)
    }

    /// Fades the bar out and takes it away, unless it is shown again first.
    /// The search stops and the focus moves at once.
    private func hideFindBar(focusPage: Bool) {
        guard findBarShown else { return }
        findBarShown = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Theme.reduceMotion ? 0 : Theme.Duration.quick
            findBar.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.findBarShown else { return }
                self.findBar.removeFromSuperview()
            }
        }
        selectedTab?.stopFinding()
        findBar.showCount(nil)
        if focusPage { selectedTab?.focus() }
    }

    /// Slides the panel in or out. The page resizes once, before sliding in and
    /// after sliding out, since Chromium laying it out every frame would stutter.
    @objc func toggleAgentPanel(_ sender: Any?) {
        // The chrome stays out of the way while a page has the screen.
        guard fullscreenTab == nil else { return }
        agentPanelShown.toggle()
        profile.settings.defaults.set(agentPanelShown, forKey: Self.agentVisibleKey)
        agentButton.state = agentPanelShown ? .on : .off
        updateAgentBadge()
        agentToggleCount += 1
        let count = agentToggleCount
        // The page's corner by the panel rounds before the panel slides in
        // and squares once it has slid out, so the page never shows a square,
        // unoutlined edge beside an empty gap.
        if agentPanelShown {
            roundPage()
            agentPanel.isHidden = false
            splitView.adjustSubviews()
            window?.makeFirstResponder(agentPanel.input)
            slideAgentPanel(to: 0, count: count)
        } else {
            selectedTab?.focus()
            slideAgentPanel(to: agentPanel.bounds.width, count: count) { [weak self] in
                self?.agentPanel.isHidden = true
                self?.splitView.adjustSubviews()
                self?.roundPage()
            }
        }
    }

    /// Moves the panel from wherever it is now to `offset` points right of its
    /// place, then runs `completion` unless another toggle came first.
    private func slideAgentPanel(to offset: CGFloat, count: Int, completion: (() -> Void)? = nil) {
        guard let layer = agentPanel.layer else {
            completion?()
            return
        }
        let key = "slide"
        let current = layer.presentation()?.value(forKeyPath: "transform.translation.x") as? CGFloat
        // Coming out of hiding, start off the right edge.
        let start = layer.animation(forKey: key) == nil
            ? (offset == 0 ? agentPanel.bounds.width : 0) : current ?? 0
        layer.removeAnimation(forKey: key)
        let finish = { [weak self] in
            guard let self, self.agentToggleCount == count else { return }
            completion?()
            layer.removeAnimation(forKey: key)
        }
        if Theme.reduceMotion {
            return finish()
        }
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = start
        animation.toValue = offset
        animation.duration = Theme.Duration.panel
        animation.timingFunction = CAMediaTimingFunction(name: offset == 0 ? .easeOut : .easeIn)
        // Stays at the end until `finish` hides the panel, so it doesn't flash back.
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { finish() } }
        layer.add(animation, forKey: key)
        CATransaction.commit()
    }

    /// The dot shows only while the panel is hidden, where the work would
    /// otherwise go unseen. The button says so too, for VoiceOver and the
    /// tooltip, which can't see the dot.
    private func updateAgentBadge() {
        let shown = agentPanel.isBusy && !agentPanelShown
        if agentBadge.alphaValue != (shown ? 1 : 0) { agentBadge.fadeAlpha(to: shown ? 1 : 0) }
        let label = shown ? "Agent (working)" : "Agent"
        agentButton.toolTip = label
        agentButton.setAccessibilityLabel(label)
        host?.updateRail()
    }

    private static let agentVisibleKey = "agentPanelVisible"
    /// The panel's width until the divider is dragged.
    private static let defaultAgentPanelWidth: CGFloat = 400

    // MARK: Scheduled prompts

    /// Sends a scheduled prompt in a new agent chat. The panel stays as it
    /// is; while hidden, its button's dot shows the run working.
    func runScheduledPrompt(_ schedule: ScheduledPrompt, completion: @escaping (String, AgentRunOutcome) -> Void) -> String {
        agentPanel.runScheduled(schedule, completion: completion)
    }

    func isAgentChatBusy(_ id: String) -> Bool {
        agentPanel.isChatBusy(id)
    }

    /// Stops the chat's turn, in a tab or in the background.
    func stopAgentChat(_ id: String) {
        _ = agentPanel.stopChat(id)
    }

    /// Brings the window forward with the panel showing the chat, for a
    /// scheduled run's notification.
    func showAgentChat(_ id: String) {
        NSApp.activate()
        host?.show(self)
        window?.makeKeyAndOrderFront(nil)
        if !agentPanelShown { toggleAgentPanel(nil) }
        agentPanel.openScheduled(id)
    }

    #if DEBUG
    /// For testing without typing: `open Tiller.app --args -agentPrompt "..."`.
    /// `-agentPasteImage YES` pastes the clipboard twice first.
    func sendAgentPrompt(_ text: String) {
        if !agentPanelShown { toggleAgentPanel(nil) }
        if UserDefaults.standard.bool(forKey: "agentPasteImage") {
            agentPanel.pasteAndSendForTesting(text)
        } else {
            agentPanel.send(text)
        }
        let stopAfter = UserDefaults.standard.double(forKey: "agentStopAfter")
        if stopAfter > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + stopAfter) { [weak self] in
                MainActor.assumeIsolated { self?.agentPanel.stopForTesting() }
            }
        }
    }
    #endif

    @objc func openLocation(_ sender: Any?) {
        // Already editing: keep what was typed and select it.
        let editing = addressBar.field.isEditing
        if !editing { window?.makeFirstResponder(addressBar.field) }
        addressBar.field.currentEditor()?.selectAll(nil)
        // Asked for from the menu or Cmd+L, rather than by a new tab taking
        // the field, the recent pages come up as they do on a click.
        if sender != nil, !editing { suggestions.showOnFocus() }
    }

    /// Opens a URL chosen in the address bar, its suggestions or the start
    /// page. A new tab goes right after the selected one. A `typed` address,
    /// as opposed to a search, counts as typed in history once it loads.
    private func open(_ url: String, _ disposition: OpenDisposition, typed: Bool = false) {
        guard let tab = selectedTab else { return }
        switch disposition {
        case .currentTab:
            tab.load(url)
            tab.typedNavigation = typed
            addressBar.show(url)
            tab.focus()
        case .foregroundTab, .backgroundTab:
            let index = tabs.firstIndex { $0 === tab }.map { $0 + 1 }
            if disposition == .backgroundTab { addressBar.show(tab.url) }
            openTab(url: url, select: disposition == .foregroundTab, at: index).typedNavigation = typed
        }
    }

    @objc private func addressEntered(_ sender: NSTextField) {
        let input = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        go(to: input)
    }

    /// Opens what was typed or pasted: the address it names, or a search.
    private func go(to input: String) {
        let url = AddressInput.url(for: input, settings: profile.settings)
        open(url, .returnKey(OpenDisposition.currentFlags), typed: url != profile.settings.searchURL(for: input))
    }

    /// The window's tabs other than the selected one, for the address bar's
    /// suggestions to switch to.
    private func otherTabs() -> [AddressSuggestions.OpenTab] {
        tabs.filter { $0 !== selectedTab && !$0.isBlank }.map {
            AddressSuggestions.OpenTab(id: ObjectIdentifier($0), url: $0.url, title: $0.title, favicon: $0.favicon)
        }
    }

    @objc private func showSiteInfo(_ sender: Any?) {
        if let siteInfoPopover, siteInfoPopover.isShown { return siteInfoPopover.close() }
        guard let tab = selectedTab, tab.url.hasPrefix("http://") || tab.url.hasPrefix("https://") else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = SiteInfoController(url: tab.url, permissions: profile.settings.sitePermissions)
        siteInfoPopover = popover
        let anchor = addressBar.siteButton
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    @objc private func addressDisplayChanged(_ notification: Notification) {
        addressBar.field.showsFullURL = profile.settings.showsFullURLs
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleAgentPanel(_:)) {
            item.title = agentPanelShown ? "Hide Agent" : "Show Agent"
        }
        if item.action == #selector(toggleTabSidebar(_:)) {
            item.title = tabLayout == .vertical ? "Hide Tab Sidebar" : "Show Tab Sidebar"
        }
        if item.action == #selector(toggleSidebarCollapsed(_:)) {
            item.title = sidebar.isCollapsed ? "Expand Tab Sidebar" : "Collapse Tab Sidebar"
        }
        return switch item.action {
        case #selector(toggleAgentPanel(_:)), #selector(toggleTabSidebar(_:)): fullscreenTab == nil
        case #selector(toggleSidebarCollapsed(_:)): tabLayout == .vertical && fullscreenTab == nil
        case #selector(stopLoading(_:)): selectedTab?.isLoading ?? false
        case #selector(printPage(_:)), #selector(showDevTools(_:)):
            selectedTab.map { !$0.isBlank } ?? false
        case #selector(viewPageSource(_:)): selectedTab.map { !$0.isBlank && !$0.url.hasPrefix("view-source:") } ?? false
        case #selector(goBack(_:)): selectedTab?.canGoBack ?? false
        case #selector(goForward(_:)): selectedTab?.canGoForward ?? false
        case #selector(selectNextTab(_:)), #selector(selectPreviousTab(_:)): tabs.count > 1
        case #selector(reopenClosedTab(_:)): profile.session.hasClosedTabs
        case #selector(fillPassword(_:)): selectedTab.map { !savedLogins(for: $0).isEmpty } ?? false
        case #selector(findNext(_:)), #selector(findPrevious(_:)): !findBar.text.isEmpty
        case #selector(actualSize(_:)): selectedTab.map { abs($0.zoomFactor - 1) > 0.001 } ?? false
        case #selector(zoomIn(_:)), #selector(zoomOut(_:)): selectedTab != nil
        // A blank tab has nothing to find in.
        case #selector(showFindBar(_:)): selectedTab.map { !$0.isBlank } ?? false
        default: true
        }
    }

    // MARK: Window

    /// Closes every tab, for the profile or its window closing or Tiller
    /// quitting. Tabs that never loaded go right away; the others run their
    /// beforeunload first. The profile closes with the last one, the window
    /// with its last profile, and Tiller with the last window.
    func closeAllTabs() {
        freezeSession()
        tabs.forEach { $0.close() }
    }

    func windowDidResize() {
        suggestions.hide()
        fitTabStrip()
    }

    /// The gap check, which lays out the whole window, waits out a live
    /// resize, so a drag doesn't lay it out twice for every step.
    func windowDidEndLiveResize() {
        scheduleToolbarGapCheck()
    }

    /// Room left after the window buttons, back, forward, reload, new tab, the
    /// extension buttons, the profile button and the agent button. The address
    /// bar gets the same in the tabs' place, plus the new-tab button's.
    private func fitTabStrip() {
        guard let width = window?.frame.width else { return }
        let profileWidth = showsProfileButton ? fittedWidth(profileButton, cache: &profileButtonWidth) + 12 : 0
        let extensionsWidth = extensionBar.isEmpty ? 0 : fittedWidth(extensionBar, cache: &extensionBarWidth) + 12
        let downloadsWidth: CGFloat = showsToolbarItem(Item.downloads) ? 40 : 0
        tabStripWidth.constant = max(200, width - 370 + tabStripSlack - profileWidth - extensionsWidth - downloadsWidth)
        addressWidth.constant = max(200, width - 330 + addressSlack - profileWidth - extensionsWidth - downloadsWidth)
        scheduleToolbarGapCheck()
    }

    /// The profile button's and extension bar's fitting widths, which only
    /// change with their content, kept so a live resize doesn't lay them out
    /// at every step. Nil until measured, and again when the content changes.
    private var profileButtonWidth: CGFloat?
    private var extensionBarWidth: CGFloat?

    private func fittedWidth(_ view: NSView, cache: inout CGFloat?) -> CGFloat {
        if let width = cache { return width }
        let width = view.fittingSize.width
        cache = width
        return width
    }

    /// What the estimates in `fitTabStrip` leave over, learned from where
    /// the toolbar really put its items. The toolbar's spacing differs by
    /// macOS version, so a fixed estimate leaves a wide empty gap before the
    /// trailing buttons on some and would overflow them on others.
    private var tabStripSlack: CGFloat = 0
    private var addressSlack: CGFloat = 0
    private var toolbarGapCheckPending = false
    /// The most slack known to fit, lowered when the trailing buttons went
    /// into the overflow menu.
    private var slackCeiling: CGFloat = 400
    /// The space kept between the tabs' or address bar's group and the
    /// buttons at the end, about what the toolbar puts between groups.
    private static let toolbarGap: CGFloat = 10

    /// Whether the last pass widened the tabs, so a trailing button gone
    /// from the toolbar right after means they pushed it out.
    private var widenedToolbarLastPass = false
    /// Passes left to wait for the toolbar to place its items, as when the
    /// window is still being put together.
    private var toolbarGapRetries = 0

    private func scheduleToolbarGapCheck(after delay: TimeInterval = 0) {
        guard !toolbarGapCheckPending, window?.inLiveResize != true else { return }
        toolbarGapCheckPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.toolbarGapCheckPending = false
            self.closeToolbarGap()
        }
    }

    /// Widens or narrows the tabs, or the address bar with the tabs in the
    /// sidebar, so the gap before the trailing buttons is `toolbarGap`.
    private func closeToolbarGap() {
        let widened = widenedToolbarLastPass
        widenedToolbarLastPass = false
        guard let window, fullscreenTab == nil, !window.styleMask.contains(.fullScreen) else { return }
        let vertical = tabLayout == .vertical
        let lead: NSView = vertical ? addressBar : newTabButton
        let trailing: [NSView] = [extensionBar, downloadsButton, profileButton, agentButton]
        window.layoutIfNeeded()
        // Only the trailing buttons the toolbar shows; one in the overflow
        // menu has no window.
        guard lead.window != nil, agentButton.window != nil, !agentButton.isHiddenOrHasHiddenAncestor else {
            guard widened else {
                // Not placed yet: look again shortly, a few times at most.
                if toolbarGapRetries < 5 {
                    toolbarGapRetries += 1
                    scheduleToolbarGapCheck(after: 0.2)
                }
                return
            }
            // The tabs just pushed the agent's button out. Back off, and
            // don't come this far again, so passes can't take turns pushing
            // the buttons out and pulling them back in.
            let old = vertical ? addressSlack : tabStripSlack
            let slack = max(-200, old - 12)
            slackCeiling = slack
            if vertical { addressSlack = slack } else { tabStripSlack = slack }
            fitTabStrip()
            return
        }
        toolbarGapRetries = 0
        let leadEnd = lead.convert(lead.bounds, to: nil).maxX
        let trailingStart = trailing
            .filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor && $0.frame.width > 0 }
            .map { $0.convert($0.bounds, to: nil).minX }
            .min() ?? leadEnd
        let excess = (trailingStart - leadEnd - Self.toolbarGap).rounded()
        guard abs(excess) >= 2 else { return }
        let old = vertical ? addressSlack : tabStripSlack
        let slack = min(slackCeiling, max(-200, old + excess))
        // At a limit, or with the width held at its minimum, nothing moves
        // and another pass would only measure the same gap again.
        guard slack != old else { return }
        if vertical { addressSlack = slack } else { tabStripSlack = slack }
        widenedToolbarLastPass = slack > old
        fitTabStrip()
    }

    // MARK: Downloads

    /// Shows the button with the first download and keeps its ring current.
    @objc private func downloadsChanged(_ notification: Notification) {
        downloadsButton.refresh()
        let shown = !DownloadStore.shared.downloads.isEmpty
        if showsToolbarItem(Item.downloads) != shown {
            showToolbarItem(Item.downloads, shown)
            fitTabStrip()
        }
        // Only while it is open: a closed one is never shown again, as the
        // next click makes a new one, and progress comes 4 times a second.
        guard let downloadsPopover, downloadsPopover.isShown else { return }
        (downloadsPopover.contentViewController as? DownloadsController)?.reload()
    }

    /// A load that became a download leaves the tab on its page, so the tab
    /// shouldn't keep the download's URL, or the session would fetch the file
    /// again at the next launch.
    @objc private func downloadStarted(_ notification: Notification) {
        guard let download = notification.userInfo?["download"] as? Download, download.tabID >= 0,
            let tab = tabs.first(where: { $0.browserID == download.tabID }) else { return }
        tab.dropPendingLoad(of: [download.url, download.originalURL])
    }

    @objc func showDownloads(_ sender: Any?) {
        if let downloadsPopover, downloadsPopover.isShown { return downloadsPopover.close() }
        // The button is away until the first download; the menu brings it out.
        if !showsToolbarItem(Item.downloads) {
            showToolbarItem(Item.downloads, true)
            fitTabStrip()
            window?.layoutIfNeeded()
        }
        guard downloadsButton.window != nil else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = DownloadsController()
        downloadsPopover = popover
        popover.show(relativeTo: downloadsButton.bounds, of: downloadsButton, preferredEdge: .maxY)
    }

    // MARK: Theme

    @objc private func themeChanged(_ notification: Notification) {
        applyTheme()
    }

    /// Under Claude or Qoder the window takes the theme's chrome, and the
    /// titlebar lets it show, rather than the system's material.
    private func applyTheme() {
        guard let window else { return }
        let themed = Settings.theme != .tiller
        window.titlebarAppearsTransparent = themed
        window.backgroundColor = themed ? Theme.chrome : NSColor.windowBackgroundColor
        // The agent button's "on" plate, which AppKit draws in the system accent.
        agentButton.bezelColor = themed ? Theme.accentFill : nil
        splitView.needsDisplay = true
    }

    // MARK: Tab layout

    @objc private func tabLayoutChanged(_ notification: Notification) {
        guard Settings.tabLayout != tabLayout else { return }
        tabLayout = Settings.tabLayout
        applyTabLayout()
        if fullscreenTab != nil { hideChromeForFullscreen() }
        if let selectedTab { tabStrip.update(tabs: tabs, selected: selectedTab) }
    }

    /// Puts the tabs and the address bar where `tabLayout` has them, in the
    /// window if it shows this browser.
    private func applyTabLayout() {
        let vertical = tabLayout == .vertical
        // The bar moves, so the list goes at once rather than fading where it was.
        suggestions.hide(animated: false)
        if let window { uninstall(from: window) }
        addressAccessory = nil
        // Sizes that only hold in the toolbar.
        tabStripWidth.isActive = !vertical
        tabStripHeight.isActive = !vertical
        addressWidth.isActive = vertical
        addressHeight.isActive = vertical
        // What overflowed in the other layout says nothing about this one.
        slackCeiling = 400
        addressBar.inset = vertical ? 0 : 12
        tabStrip.orientation = vertical ? .vertical : .horizontal

        // A toolbar per layout, since the items differ, and per profile:
        // AppKit keeps toolbars with the same identifier in step, which
        // would show one profile's items in another's.
        let toolbar = NSToolbar(
            identifier: Self.autosaveName(vertical ? "TillerToolbarSidebar" : "TillerToolbar", profile: profile)
        )
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        self.toolbar = toolbar
        if vertical {
            sidebar.show(tabStrip)
        } else {
            addressBar.frame.size.height = 40
            let accessory = NSTitlebarAccessoryViewController()
            accessory.view = addressBar
            accessory.layoutAttribute = .bottom
            addressAccessory = accessory
        }
        splitView.hidesDividers = vertical
        sidebar.isHidden = !vertical
        roundPage()
        fitSidebar()
        if let window { install(in: window) }
    }

    /// With tabs in the sidebar the page is a card, rounded where it meets
    /// the sidebar and the agent panel.
    private func roundPage() {
        contentView.isCard = tabLayout == .vertical && fullscreenTab == nil
        contentView.roundsTrailingCorner = agentPanelShown && fullscreenTab == nil
    }

    /// Gives the sidebar its collapsed width, or the one it had before.
    private func fitSidebar() {
        let collapsed = sidebar.isCollapsed
        let range = TabSidebarView.widthRange
        let width = collapsed
            ? TabSidebarView.collapsedWidth : min(max(sidebarWidth, range.lowerBound), range.upperBound)
        // The widths it passes through on the way are not the user's choice.
        fittingSidebar = true
        defer { fittingSidebar = false }
        // Apart first, so the two never cross on the way.
        sidebarMinWidth.constant = 0
        sidebarMaxWidth.constant = collapsed ? width : range.upperBound
        sidebarMinWidth.constant = collapsed ? width : range.lowerBound
        guard !sidebar.isHidden else { return splitView.adjustSubviews() }
        // Held at its width while the split view lays out: given only the
        // range, it took the points the page gave up on the way and came
        // back from collapsed wider than it went, up to the maximum.
        sidebarMaxWidth.constant = width
        sidebarMinWidth.constant = width
        splitView.layoutSubtreeIfNeeded()
        splitView.setPosition(width, ofDividerAt: 0)
        splitView.layoutSubtreeIfNeeded()
        guard !collapsed else { return }
        // Free again for a drag of the divider.
        sidebarMinWidth.constant = range.lowerBound
        sidebarMaxWidth.constant = range.upperBound
    }

    /// Collapses the sidebar to icons or expands it, from its button or the
    /// View menu.
    @objc func toggleSidebarCollapsed(_ sender: Any?) {
        guard tabLayout == .vertical, fullscreenTab == nil else { return }
        sidebar.isCollapsed.toggle()
        Settings.sidebarCollapsed = sidebar.isCollapsed
        fitSidebar()
        // The width snaps, since easing it would resize the page on every
        // frame; the sidebar's rows fade up into their new shape instead.
        sidebar.fadeUp(from: 0.3)
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !fittingSidebar, !sidebar.isHidden, !sidebar.isCollapsed, sidebar.frame.width != sidebarWidth,
            TabSidebarView.widthRange.contains(sidebar.frame.width)
        else { return }
        sidebarWidth = sidebar.frame.width
        // Saved once the drag pauses, not on every step of it.
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(saveSidebarWidth), object: nil)
        perform(#selector(saveSidebarWidth), with: nil, afterDelay: 0.3)
    }

    @objc private func saveSidebarWidth() {
        Settings.sidebarWidth = Double(sidebarWidth)
    }

    /// Another window collapsed, expanded or resized the sidebar, which
    /// every window shares.
    @objc private func sidebarChanged(_ notification: Notification) {
        let width = Settings.sidebarWidth > 0 ? CGFloat(Settings.sidebarWidth) : sidebarWidth
        guard sidebar.isCollapsed != Settings.sidebarCollapsed || width != sidebarWidth else { return }
        sidebar.isCollapsed = Settings.sidebarCollapsed
        sidebarWidth = width
        guard tabLayout == .vertical, fullscreenTab == nil else { return }
        fitSidebar()
    }

    private static let reloadImage = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Reload")
    private static let stopImage = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Stop")

    /// Turns Reload into Stop while the page loads. Only a change of state
    /// touches the button, since this runs on every update of the selected tab.
    private func showLoading(_ loading: Bool) {
        guard loading != showsStop else { return }
        showsStop = loading
        reloadButton.image = loading ? Self.stopImage : Self.reloadImage
        let label = loading ? "Stop" : "Reload"
        reloadButton.toolTip = label
        reloadItem?.label = label
    }

    /// Shows the profile's avatar and name in the toolbar and its name in
    /// the window title, or hides them when `name` is nil.
    func showProfile(name: String?) {
        profileName = name
        profileButton.title = name ?? ""
        if name != nil, let avatar = ProfileAvatar.images(for: Profiles.all)[profile.id] {
            profileButton.image = avatar
        }
        profileButtonWidth = nil
        updateProfileButton()
        updateWindowTitle()
    }

    /// The rail names the profiles in a window with Profile Tabs, so the
    /// toolbar doesn't.
    private var showsProfileButton: Bool { profileName != nil && host?.hasRail != true }

    func updateProfileButton() {
        guard showsToolbarItem(Item.profile) != showsProfileButton else { return }
        showToolbarItem(Item.profile, showsProfileButton)
        fitTabStrip()
    }

    /// The selected page's title, then the profile's name when there are
    /// several, for the Window menu, Mission Control and VoiceOver, where two
    /// profiles' windows need telling apart.
    private func updateWindowTitle() {
        let page = selectedTab?.displayTitle ?? "Tiller"
        window?.title = profileName.map { "\(page) – \($0)" } ?? page
    }

    @objc private func showProfilesMenu(_ sender: NSButton) {
        MainMenu.profiles.popUp(
            positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : -4), in: sender
        )
    }

    /// The profile is closing: its timers stop, its agents end and its
    /// session is written.
    private var isShutDown = false

    func shutDown() {
        guard !isShutDown else { return }
        isShutDown = true
        unloadTimer?.invalidate()
        memoryPressure?.cancel()
        extensionPopover?.close()
        agentPanel.shutDown()
        profile.session.flush()
        onClose?()
    }

    // MARK: Toolbar

    private enum Item {
        static let back = NSToolbarItem.Identifier("back")
        static let forward = NSToolbarItem.Identifier("forward")
        static let reload = NSToolbarItem.Identifier("reload")
        static let tabs = NSToolbarItem.Identifier("tabs")
        static let address = NSToolbarItem.Identifier("address")
        static let newTab = NSToolbarItem.Identifier("newTab")
        static let agent = NSToolbarItem.Identifier("agent")
        static let profile = NSToolbarItem.Identifier("profile")
        static let extensions = NSToolbarItem.Identifier("extensions")
        static let downloads = NSToolbarItem.Identifier("downloads")
    }

    private func configureControls() {
        for (button, name, tip, action) in [
            (backButton, "chevron.left", "Back", #selector(goBack(_:))),
            (forwardButton, "chevron.right", "Forward", #selector(goForward(_:))),
            (reloadButton, "arrow.clockwise", "Reload", #selector(reloadOrStop(_:))),
            (newTabButton, "plus", "New Tab", #selector(newTab(_:))),
            (agentButton, "sparkles", "Agent", #selector(toggleAgentPanel(_:))),
        ] {
            button.image = NSImage(systemSymbolName: name, accessibilityDescription: tip)
            button.toolTip = tip
            button.bezelStyle = .toolbar
            button.target = self
            button.action = action
        }
        backButton.isEnabled = false
        forwardButton.isEnabled = false
        profileButton.image = NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: "Profile")
        profileButton.imagePosition = .imageLeading
        profileButton.toolTip = "Profiles"
        profileButton.bezelStyle = .toolbar
        profileButton.target = self
        profileButton.action = #selector(showProfilesMenu(_:))
        agentButton.setButtonType(.pushOnPushOff)
        agentButton.state = agentPanel.isHidden ? .off : .on
        // Faded out rather than hidden, so it can ease in and out.
        agentBadge.alphaValue = 0
        agentBadge.translatesAutoresizingMaskIntoConstraints = false
        agentButton.addSubview(agentBadge)
        NSLayoutConstraint.activate([
            agentBadge.widthAnchor.constraint(equalToConstant: Theme.busyDot),
            agentBadge.heightAnchor.constraint(equalToConstant: Theme.busyDot),
            agentBadge.topAnchor.constraint(equalTo: agentButton.topAnchor, constant: 3),
            agentBadge.trailingAnchor.constraint(equalTo: agentButton.trailingAnchor, constant: -3),
        ])
        agentPanel.onBusyChange = { [weak self] _ in self?.updateAgentBadge() }
        downloadsButton.target = self
        downloadsButton.action = #selector(showDownloads(_:))
        // The two round buttons side by side take one size, the agent's, so
        // their circles match whatever glyph each shows.
        let round = agentButton.intrinsicContentSize
        NSLayoutConstraint.activate([
            downloadsButton.widthAnchor.constraint(equalToConstant: round.width),
            downloadsButton.heightAnchor.constraint(equalToConstant: round.height),
        ])

        addressBar.field.target = self
        addressBar.field.action = #selector(addressEntered(_:))
        addressBar.field.showsFullURL = profile.settings.showsFullURLs
        addressBar.field.onClickFocus = { [weak self] in self?.suggestions.showOnFocus() }
        addressBar.field.onPasteAndGo = { [weak self] text in
            self?.suggestions.hide(animated: false)
            self?.go(to: text)
        }
        addressBar.field.onToggleFullURLs = { [weak self] in
            guard let settings = self?.profile.settings else { return }
            settings.showsFullURLs.toggle()
        }
        addressBar.siteButton.target = self
        addressBar.siteButton.action = #selector(showSiteInfo(_:))
        sidebar.collapseButton.target = self
        sidebar.collapseButton.action = #selector(toggleSidebarCollapsed(_:))
        addressBar.keyButton.target = self
        addressBar.keyButton.action = #selector(fillPassword(_:))
        addressBar.zoomButton.target = self
        addressBar.zoomButton.action = #selector(actualSize(_:))
        suggestions.onOpen = { [weak self] url, disposition, typed in self?.open(url, disposition, typed: typed) }
        suggestions.onSwitchTab = { [weak self] id in
            guard let self, let tab = self.tabs.first(where: { ObjectIdentifier($0) == id }) else { return }
            self.addressBar.show(self.selectedTab?.url ?? "")
            self.select(tab)
        }
        suggestions.openTabs = { [weak self] in self?.otherTabs() ?? [] }
        extensionBar.onPopup = { [weak self] manifest, anchor in self?.showExtensionPopup(manifest, from: anchor) }
        extensionBar.onOpen = { [weak self] url in self?.openInNewTab(url) }
        extensionBar.onResize = { [weak self] in
            self?.extensionBarWidth = nil
            self?.fitTabStrip()
        }
    }

    /// Opens the extension's popup under `anchor`, closing any other first.
    /// Clicking the button of the one that's open just closes it.
    private func showExtensionPopup(_ manifest: ExtensionManifest, from anchor: NSView) {
        if let open = extensionPopover {
            open.close()
            if open.manifest.id == manifest.id { return }
        }
        let popover = ExtensionPopover(manifest: manifest, profile: profile)
        popover.onOpenTab = { [weak self, weak popover] url, background in
            guard let self else { return }
            self.openTab(url: url, select: !background)
            if !background { popover?.close() }
        }
        popover.onKeyEquivalent = { [weak self] event in self?.performMenuKeyEquivalent(event) ?? false }
        popover.onClose = { [weak self, weak popover] in
            if let self, self.extensionPopover === popover { self.extensionPopover = nil }
        }
        extensionPopover = popover
        popover.show(relativeTo: anchor)
    }

    /// Whether the toolbar shows the item `id`.
    private func showsToolbarItem(_ id: NSToolbarItem.Identifier) -> Bool {
        guard let item = toolbar?.items.first(where: { $0.itemIdentifier == id }) else { return false }
        if #available(macOS 15, *) { return !item.isHidden }
        return true
    }

    /// Shows or hides the item `id`. NSToolbarItem.isHidden is macOS 15 and
    /// later; before that the item leaves the toolbar and comes back at its
    /// place in the default order.
    private func showToolbarItem(_ id: NSToolbarItem.Identifier, _ shown: Bool) {
        guard let toolbar else { return }
        if #available(macOS 15, *) {
            toolbar.items.first { $0.itemIdentifier == id }?.isHidden = !shown
            return
        }
        let index = toolbar.items.firstIndex { $0.itemIdentifier == id }
        if !shown, let index {
            toolbar.removeItem(at: index)
        } else if shown, index == nil {
            let before = toolbarDefaultItemIdentifiers(toolbar).prefix { $0 != id }
            toolbar.insertItem(withItemIdentifier: id, at: toolbar.items.filter { before.contains($0.itemIdentifier) }.count)
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        tabLayout == .vertical
            ? [
                Item.back, Item.forward, Item.reload, Item.address, .flexibleSpace, Item.extensions, Item.downloads,
                Item.profile, Item.agent,
            ]
            : [
                Item.back, Item.forward, Item.reload, Item.tabs, Item.newTab, .flexibleSpace, Item.extensions,
                Item.downloads, Item.profile, Item.agent,
            ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier id: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case Item.back: item.view = backButton; item.label = "Back"
        case Item.forward: item.view = forwardButton; item.label = "Forward"
        case Item.reload:
            item.view = reloadButton
            item.label = showsStop == true ? "Stop" : "Reload"
            reloadItem = item
        case Item.newTab: item.view = newTabButton; item.label = "New Tab"
        case Item.agent: item.view = agentButton; item.label = "Agent"
        case Item.extensions:
            item.view = extensionBar
            item.label = "Extensions"
        case Item.downloads:
            item.view = downloadsButton
            item.label = "Downloads"
        case Item.profile:
            item.view = profileButton
            item.label = "Profile"
        case Item.tabs:
            item.view = tabStrip
            item.label = "Tabs"
            fitTabStrip()
        case Item.address:
            item.view = addressBar
            item.label = "Address"
            // The bar draws its own capsule; without this the toolbar would
            // put a second piece of glass around it and the buttons before it.
            item.isBordered = false
            fitTabStrip()
        default: return nil
        }
        return item
    }
}

// MARK: Control socket

extension BrowserWindowController {
    /// Tab operations for tiller_mcp. Tab ids are CEF browser ids, the same ids
    /// the core's DevTools calls take. A missing `tab_id` means the selected tab.
    /// `chat` is the panel chat a request comes from, whose tabs share a group.
    func control(_ method: String, params: [String: Any], chat: String? = nil) throws -> Any {
        if let chat, method.hasPrefix("tabs.") { refreshGroupTitle(chat: chat) }
        switch method {
        case "tabs.list":
            // Tabs that aren't loaded stay that way until a tool acts on them.
            return ["tabs": tabs.map(info)]
        case "jev.progress":
            return try jevOverlay.progress(params)
        case "tabs.info":
            // One tab's info, such as whether it is loading, without loading it.
            return info(try tab(for: params))
        case "tabs.resolve":
            // Before a tool reads or drives a tab: loads it if it isn't, and
            // says so, so the caller can wait for the page.
            let tab = try tab(for: params)
            let started = !tab.isStarted
            start(tab)
            var reply = info(tab)
            reply["started"] = started
            return reply
        case "tabs.new":
            // An agent's or the CLI's tab, in its task's group after the
            // group's other tabs.
            let url = (params["url"] as? String).map { AddressInput.url(for: $0, settings: profile.settings) } ?? "about:blank"
            // Always behind the selected one: `select`, which older callers
            // pass, is ignored.
            let group = groupForNewTab(label: params["group"] as? String, chat: chat)
            let index = TabGroup.insertionIndex(in: tabs.map { $0.group?.key }, for: group.key)
            return info(openTab(url: url, select: false, at: index, group: group))
        case "tabs.select":
            throw ControlError(Self.noSelecting)
        case "tabs.wake":
            // Before a click, type or screenshot. `woke` says the page was hidden
            // until now, so it may need a moment to draw.
            let tab = try tab(for: params)
            var reply = info(tab)
            reply["woke"] = wake(tab)
            return reply
        case "tabs.navigate":
            let tab = try tab(for: params)
            guard let input = params["url"] as? String, !input.isEmpty else { throw ControlError("navigate needs a url") }
            let url = AddressInput.url(for: input, settings: profile.settings)
            if tab.isStarted {
                tab.load(url)
            } else {
                // Straight to the new page, without loading the old one first.
                tab.hostView.frame = contentView.bounds
                tab.start(url: url)
            }
            tabDidChange(tab)
            return info(tab)
        case "tabs.wait_load":
            // Answers once the tab's load ends, or once `grace_ms` pass with
            // none starting, or at `timeout_ms` with a note. Event-driven, so
            // a tool call doesn't poll the tab list every few milliseconds.
            let tab = try tab(for: params)
            let grace = (params["grace_ms"] as? Double ?? 500) / 1000
            let timeout = (params["timeout_ms"] as? Double ?? 30_000) / 1000
            return ControlDeferred { [weak self] reply in
                guard let self else { return reply(.failure(ControlError("the window closed"))) }
                self.waitForLoad(of: tab, grace: grace, timeout: timeout, reply: reply)
            }
        case "tabs.close":
            let tab = try tab(for: params)
            try keepSelection(closing: [tab])
            requestClose(tab)
            return ["closing": tab.id]
        case "tabs.back", "tabs.forward":
            let tab = try tab(for: params)
            let back = method == "tabs.back"
            guard tab.isStarted, back ? tab.canGoBack : tab.canGoForward else {
                throw ControlError("the tab has no page to go \(back ? "back" : "forward") to")
            }
            if back { tab.goBack() } else { tab.goForward() }
            return info(tab)
        case "tabs.reload":
            let tab = try tab(for: params)
            if tab.isStarted { tab.reload() } else { start(tab) }
            return info(tab)
        case "tabs.stop":
            let tab = try tab(for: params)
            tab.stop()
            return info(tab)
        case "tabs.duplicate":
            let tab = try tab(for: params)
            guard !tab.isBlank else { throw ControlError("a blank tab has nothing to duplicate") }
            let copy = openTab(url: tab.url, select: false, at: tabs.firstIndex { $0 === tab }.map { $0 + 1 })
            return info(copy)
        case "tabs.move":
            let tab = try tab(for: params)
            guard let place = (params["index"] as? NSNumber)?.intValue, (1...tabs.count).contains(place) else {
                throw ControlError("index is a place from 1 to \(tabs.count)")
            }
            tabStrip(tabStrip, move: tab, to: place - 1)
            return ["tabs": tabs.map(info)]
        case "tabs.close_others", "tabs.close_right":
            let tab = try tab(for: params)
            guard let index = tabs.firstIndex(where: { $0 === tab }) else { throw ControlError("the tab closed") }
            let closing = method == "tabs.close_others"
                ? tabs.filter { $0 !== tab } : Array(tabs[(index + 1)...])
            try keepSelection(closing: closing)
            closingAll = false
            closing.forEach { $0.close() }
            return ["closing": closing.map(\.id)]
        case "tabs.closed":
            return ["tabs": profile.session.recentlyClosed.map { ["url": $0.url, "title": $0.title] }]
        case "tabs.reopen":
            guard let closed = profile.session.popClosedTab() else { throw ControlError("no closed tab to reopen") }
            let tab = openTab(url: closed.tab.url, select: false, at: closed.index, restoring: closed.tab)
            return info(tab)
        case "tabs.zoom":
            let tab = try tab(for: params)
            guard tab.isStarted else { throw ControlError("the tab isn't loaded") }
            if let step = (params["step"] as? NSNumber)?.int32Value { tab.zoom(step) }
            // Chromium applies the zoom on its next turn.
            return ControlDeferred { [weak self, weak tab] reply in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let tab else { return reply(.failure(ControlError("the tab closed"))) }
                        if tab === self.selectedTab { self.addressBar.showZoom(tab.zoomFactor) }
                        var result = self.info(tab)
                        result["zoom"] = (tab.zoomFactor * 100).rounded()
                        reply(.success(result))
                    }
                }
            }
        case "tabs.source":
            let tab = try tab(for: params)
            guard !tab.isBlank else { throw ControlError("a blank tab has no source") }
            let source = openTab(url: "view-source:" + tab.url, select: false, at: tabs.firstIndex { $0 === tab }.map { $0 + 1 })
            return info(source)
        case "tabs.devtools":
            // Its window would take the keyboard from whatever the user is in.
            throw ControlError("""
                Developer Tools opens a window that takes the keyboard, so only the user opens it (View > Developer Tools). \
                To look into a page, run `tiller --tab <id> eval <expression>` instead.
                """)
        case "tabs.print":
            // The print dialog needs the tab in front and takes the keyboard.
            throw ControlError("""
                Printing shows a dialog in front of the tab, so only the user starts it (File > Print…). \
                To save a page, run `tiller --tab <id> pdf`, which works in the background.
                """)
        case "tabs.fill_password":
            let tab = try tab(for: params)
            var logins = savedLogins(for: tab)
            guard !logins.isEmpty else { throw ControlError("no saved login for this page's site") }
            if let username = params["username"] as? String {
                logins = logins.filter { $0.username == username }
                guard !logins.isEmpty else { throw ControlError("no saved login with username \(username) for this site") }
            }
            guard logins.count == 1 else {
                throw ControlError("the site has \(logins.count) logins: \(logins.map(\.username).joined(separator: ", ")). Give the username.")
            }
            fill(logins[0], in: tab)
            return ["filling": logins[0].username, "site": logins[0].origin]
        // Bringing the window forward, its find bar, downloads list or full
        // screen would show this profile and take the keyboard, so only the
        // user does them; each points to what works behind instead.
        case "window.show":
            throw ControlError(AppControl.noRevealing)
        case "window.downloads":
            throw ControlError("the downloads list shows in the window, which only the user brings forward. `tiller downloads` lists them here.")
        case "window.find":
            throw ControlError("the find bar takes the keyboard in the tab in front. `tiller --tab <id> find <text>` counts matches in any tab, behind.")
        case "window.fullscreen":
            throw ControlError("full screen brings the window forward, so only the user enters it (View > Enter Full Screen).")
        case "window.agent":
            // The panel slides in or out, and the keyboard stays where it was,
            // unless that was in the panel as it goes. A field being edited
            // is held by its field editor, so the field itself gets it back.
            let before = window?.firstResponder
            var responder = before
            if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSResponder {
                responder = field
            }
            let show = params["show"] as? Bool ?? !agentPanelShown
            if show != agentPanelShown { toggleAgentPanel(nil) }
            if show, let chat = params["chat"] as? String, !chat.isEmpty {
                guard profile.agentHistory.conversation(chat) != nil || agentPanel.place(of: chat) != nil else {
                    throw ControlError("no chat with id \(chat)")
                }
                agentPanel.open(chat)
            }
            let wasInPanel = (responder as? NSView)?.isDescendant(of: agentPanel) == true
            if let responder, agentPanelShown || !wasInPanel, window?.firstResponder !== before {
                window?.makeFirstResponder(responder)
            }
            return ["agent_panel": agentPanelShown]
        case "window.settings":
            // Showing Settings shows a hidden Tiller's windows with it, tabs
            // and all, so only the user opens it.
            throw ControlError("Settings opens on screen, so only the user opens it (Tiller > Settings…). `tiller settings` reads and changes settings here.")
        case _ where method.hasPrefix("agent."):
            return try agentControl(method, params: params)
        #if DEBUG
        case _ where method.hasPrefix("ui."):
            return try debugUI(String(method.dropFirst(3)), params: params)
        #endif
        default:
            throw ControlError("unknown method \(method)")
        }
    }

    /// `agent.*`: chats sent from the `tiller` CLI and the profile's chats.
    private func agentControl(_ method: String, params: [String: Any]) throws -> Any {
        let history = profile.agentHistory
        let dates = ISO8601DateFormatter()
        func chatID() throws -> String {
            guard let id = params["chat"] as? String, !id.isEmpty else { throw ControlError("name the chat by its id") }
            return id
        }
        func describe(_ conversation: AgentConversation) -> [String: Any] {
            var result: [String: Any] = [
                "id": conversation.id, "title": conversation.title, "agent": conversation.choice.rawValue,
                "agent_name": profile.providers.displayName(conversation.choice),
                "created": dates.string(from: conversation.created), "updated": dates.string(from: conversation.updated),
                "busy": agentPanel.isChatBusy(conversation.id), "scheduled": conversation.scheduleID != nil,
            ]
            if let place = agentPanel.place(of: conversation.id) { result["tab"] = place }
            if let options = conversation.modelOptions {
                if let model = options.model { result["model"] = model }
                if let effort = options.effort { result["effort"] = effort }
            }
            return result
        }
        switch method {
        case "agent.chats":
            let limit = (params["limit"] as? NSNumber)?.intValue ?? 50
            return ["chats": history.conversations.prefix(max(limit, 1)).map(describe)]
        case "agent.status":
            let id = try chatID()
            guard let conversation = history.conversation(id) else {
                guard agentPanel.place(of: id) != nil else { throw ControlError("no chat with id \(id)") }
                return ["id": id, "busy": agentPanel.isChatBusy(id)]
            }
            return describe(conversation)
        case "agent.transcript":
            let id = try chatID()
            guard let conversation = history.conversation(id) else { throw ControlError("no chat with id \(id)") }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let saved = history.records(for: id)
            // All in one pass; one by one only if a record won't encode, to
            // leave just that one out.
            let records = (try? encoder.encode(saved)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
                ?? saved.compactMap { record -> Any? in
                    (try? encoder.encode(record)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
                }
            var result = describe(conversation)
            result["records"] = records
            return result
        case "agent.send":
            guard let text = (params["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                throw ControlError("send needs a message")
            }
            let providers = profile.providers
            let kind = try (params["agent"] as? String).map { name in
                guard let kind = AgentChoice(rawValue: name), providers.exists(kind) else {
                    throw ControlError("agent is one of \(providers.all.map(\.rawValue).joined(separator: ", "))")
                }
                return kind
            }
            let chosen = kind ?? providers.current
            var options: AgentModelOptions?
            let keys = ["model", "effort", "context"]
            if keys.contains(where: { params[$0] != nil }) || params["fast"] != nil {
                var picked = Settings.agentModelOptions(for: chosen)
                if let model = params["model"] as? String { picked.model = model.isEmpty ? nil : model }
                if let effort = params["effort"] as? String { picked.effort = effort.isEmpty ? nil : effort }
                if let context = params["context"] as? String { picked.context = context.isEmpty ? nil : context }
                if let fast = params["fast"] as? Bool { picked.fast = fast }
                if let effort = picked.effort, !chosen.effortLevels(model: picked.model).contains(effort) {
                    throw ControlError("effort for \(providers.displayName(chosen)) is one of \(chosen.effortLevels(model: picked.model).joined(separator: ", "))")
                }
                if let context = picked.context, !chosen.contextSizes.contains(where: { $0.value == context }) {
                    throw ControlError("context for \(providers.displayName(chosen)) is one of \(chosen.contextSizes.map(\.value).joined(separator: ", "))")
                }
                options = picked
            }
            let tools = try (params["tools"] as? [String]).map { names in
                try names.map { name in
                    guard let tool = AgentTool(rawValue: name) else { throw ControlError("tools are any of read, write and shell") }
                    return tool
                }
            }
            let existing = params["chat"] as? String
            if existing != nil, kind != nil || options != nil || tools != nil {
                throw ControlError("a chat keeps its agent, model and tools; leave them out when continuing one")
            }
            var chat = ""
            let job = try ControlJobs.startThrowing { finish in
                chat = try self.agentPanel.runFromCommandLine(text, chat: existing, kind: kind, tools: tools, options: options) { outcome in
                    switch outcome {
                    case .finished(let text): finish(.success(["chat": chat, "status": "done", "text": text ?? ""]))
                    case .failed(let message): finish(.success(["chat": chat, "status": "failed", "error": message]))
                    case .stopped: finish(.success(["chat": chat, "status": "stopped"]))
                    }
                }
            }
            return ["job": job, "chat": chat]
        case "agent.stop":
            let id = try chatID()
            guard agentPanel.stopChat(id) else { throw ControlError("that chat isn't working") }
            return ["stopping": id]
        case "agent.delete":
            let id = try chatID()
            guard history.conversation(id) != nil else { throw ControlError("no chat with id \(id)") }
            agentPanel.deleteChat(id)
            return ["deleted": id]
        default:
            throw ControlError("unknown method \(method)")
        }
    }

    /// The tab `params` names, or the selected one. An agent using it counts
    /// as use, which keeps it from unloading.
    private func tab(for params: [String: Any]) throws -> Tab {
        guard let id = params["tab_id"] as? Int else {
            guard let selectedTab else { throw ControlError("no tab is open") }
            return selectedTab
        }
        guard let tab = tabs.first(where: { $0.id == id }) else { throw ControlError("no tab with id \(id)") }
        tab.lastActive = Date()
        return tab
    }

    /// Why a request can't bring a tab to the front: only the user changes
    /// which tab is in front, so tools and the CLI work in tabs where they are.
    static let noSelecting = """
        Tiller doesn't bring tabs to the front for tools or the tiller command: only the user does. \
        Every page action works in a tab behind the user's. Keep the id `tiller new` or new_tab returned \
        and pass it each time, as `tiller --tab <id> read`, or as tab_id to the tools.
        """

    /// Fails when closing `closing` would close the tab in front, which would
    /// bring another to the front in its place. Nothing closes then.
    private func keepSelection(closing: [Tab]) throws {
        guard let selectedTab, closing.contains(where: { $0 === selectedTab }) else { return }
        throw ControlError("""
            tab \(selectedTab.id) is the one in front, and closing it would bring another tab to the front, so nothing was closed. \
            Close only tabs behind it, by id; the user closes the one in front.
            """)
    }

    private func info(_ tab: Tab) -> [String: Any] {
        [
            "id": tab.id,
            "url": tab.url,
            "title": tab.displayTitle,
            "loading": tab.isLoading,
            "loaded": tab.isStarted,
            "selected": tab === selectedTab,
            "group": tab.group?.title ?? NSNull(),
        ]
    }

    // MARK: Waiting for loads

    /// A `tabs.wait_load` request in progress.
    private final class LoadWaiter {
        let tab: Tab
        let reply: (Result<Any, ControlError>) -> Void
        /// Whether the tab was seen loading since the wait began.
        var sawLoading: Bool
        var graceTimer: Timer?
        var timeoutTimer: Timer?

        init(tab: Tab, sawLoading: Bool, reply: @escaping (Result<Any, ControlError>) -> Void) {
            self.tab = tab
            self.sawLoading = sawLoading
            self.reply = reply
        }
    }

    private static var loadWaiters: [LoadWaiter] = []

    private func waitForLoad(of tab: Tab, grace: TimeInterval, timeout: TimeInterval, reply: @escaping (Result<Any, ControlError>) -> Void) {
        let waiter = LoadWaiter(tab: tab, sawLoading: tab.isLoading, reply: reply)
        Self.loadWaiters.append(waiter)
        // The timers find the waiter by id: they may fire after it is gone.
        let id = ObjectIdentifier(waiter)
        if !tab.isLoading {
            // Nothing has started yet. A click's navigation starts within a
            // moment; after that, there is nothing to wait for.
            waiter.graceTimer = Timer.scheduledTimer(withTimeInterval: grace, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let waiter = Self.loadWaiters.first(where: { ObjectIdentifier($0) == id }), !waiter.sawLoading
                    else { return }
                    self.finish(waiter, note: nil)
                }
            }
        }
        waiter.timeoutTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let waiter = Self.loadWaiters.first(where: { ObjectIdentifier($0) == id }) else { return }
                self.finish(waiter, note: "still loading after \(Int(timeout.rounded())) seconds")
            }
        }
    }

    /// A tab's loading state changed: waits on it move along.
    private func loadStateChanged(_ tab: Tab) {
        for waiter in Self.loadWaiters where waiter.tab === tab {
            if tab.isLoading {
                waiter.sawLoading = true
                waiter.graceTimer?.invalidate()
            } else if waiter.sawLoading {
                finish(waiter, note: nil)
            }
        }
    }

    private func finish(_ waiter: LoadWaiter, note: String?) {
        guard let index = Self.loadWaiters.firstIndex(where: { $0 === waiter }) else { return }
        Self.loadWaiters.remove(at: index)
        waiter.graceTimer?.invalidate()
        waiter.timeoutTimer?.invalidate()
        var result = info(waiter.tab)
        if let note { result["note"] = note }
        waiter.reply(.success(result))
    }

    /// The tab closed under a wait.
    private func failLoadWaits(for tab: Tab) {
        for waiter in Self.loadWaiters where waiter.tab === tab {
            Self.loadWaiters.removeAll { $0 === waiter }
            waiter.graceTimer?.invalidate()
            waiter.timeoutTimer?.invalidate()
            waiter.reply(.failure(ControlError("tab \(tab.id) closed")))
        }
    }
}

#if DEBUG
// MARK: UI driving for screenshots and tests

extension BrowserWindowController {
    /// `ui.<action>` on the control socket, for driving the window from a
    /// script without the keyboard or mouse: `agent` toggles the panel,
    /// `agentAction` runs one of the panel's buttons (`text` names it),
    /// `agentText` puts `text` in the message field, `runSchedule` runs the
    /// scheduled prompt named `text` now, `scheduleEditor` opens a new
    /// scheduled prompt with `text` as its prompt, `find` searches for
    /// `text`, `location` types `text` in the address bar, `downloads`,
    /// `sidebar` and `settings` open those, `appearance` forces `light` or
    /// `dark`, `tabLayout` puts the tabs at `horizontal` or `vertical`,
    /// `unloadTabs` unloads background tabs as critical memory pressure does,
    /// and `resize` sets the window to `width` by `height`.
    func debugUI(_ action: String, params: [String: Any]) throws -> Any {
        let text = params["text"] as? String ?? ""
        switch action {
        case "agent":
            toggleAgentPanel(nil)
        case "agentAction":
            agentPanel.performForTesting(text)
        case "agentText":
            agentPanel.setTextForTesting(text)
        case "runSchedule":
            guard let schedule = profile.schedules.schedules.first(where: { $0.name == text }) else {
                throw ControlError("no scheduled prompt named \(text)")
            }
            profile.scheduler.runNow(schedule.id)
        case "scheduleEditor":
            (NSApp.delegate as? AppDelegate)?.showSettings(pane: ScheduledSettingsPane.paneTitle, profile: profile)
            ScheduledSettingsPane.shown?.addForTesting(prompt: text)
        case "find":
            showFindBar(nil)
            findBar.field.stringValue = text
            find(text)
            findBar.field.currentEditor()?.selectedRange = NSRange(location: text.utf16.count, length: 0)
        case "location":
            openLocation(nil)
            if let editor = addressBar.field.currentEditor() as? NSTextView {
                editor.insertText(text, replacementRange: editor.selectedRange())
            }
        case "locationCommand":
            // A text command in the address field, such as `moveDown:`, as
            // the keys bound to it would send.
            guard let editor = addressBar.field.currentEditor() as? NSTextView else {
                throw ControlError("the address bar isn't being edited")
            }
            editor.doCommand(by: Selector(text))
        case "downloads":
            showDownloads(nil)
        case "sidebar":
            toggleSidebarCollapsed(nil)
        case "settings":
            (NSApp.delegate as? AppDelegate)?.showSettings(pane: text, profile: profile)
        case "tabLayout":
            guard let layout = TabLayout(rawValue: text) else { throw ControlError("no tab layout \(text)") }
            Settings.tabLayout = layout
        case "appearance":
            NSApp.appearance = switch text {
            case "dark": NSAppearance(named: .darkAqua)
            case "light": NSAppearance(named: .aqua)
            default: nil
            }
        case "resize":
            guard let window, let width = params["width"] as? Double, let height = params["height"] as? Double else {
                throw ControlError("resize needs width and height")
            }
            var frame = window.frame
            frame.origin.y += frame.height - height
            frame.size = NSSize(width: width, height: height)
            window.setFrame(frame, display: true)
        case "unloadTabs":
            memoryPressureChanged(critical: true)
        case "focusPage":
            selectedTab?.focus()
        case "clickTab":
            // A click on a tab in the tab row, by its id.
            guard let tab = tabs.first(where: { String($0.id) == text }) else { throw ControlError("no tab with id \(text)") }
            tabStrip(tabStrip, select: tab)
        case "menu":
            // A menu item's action, as its key sends it, leaving the app and
            // window as they are, unlike `action`.
            guard NSApp.sendAction(Selector(text), to: self, from: nil) else { throw ControlError("nothing took \(text)") }
        case "firstResponder":
            // Where the window's keyboard is, whether or not the window is key.
            let responder = window?.firstResponder
            let inPanel = (responder as? NSView)?.isDescendant(of: agentPanel) == true
            let inPage = selectedTab.map { (responder as? NSView)?.isDescendant(of: $0.hostView) == true } ?? false
            var reply: [String: Any] = [
                "responder": responder.map { String(describing: type(of: $0)) } ?? "none", "in_panel": inPanel, "in_page": inPage,
            ]
            // A field being edited: the field its field editor works for.
            if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate {
                reply["editing"] = String(describing: type(of: field))
                reply["in_address_bar"] = (field as? NSView)?.isDescendant(of: addressBar) == true
            }
            return reply
        case "status":
            statusBubble.show(text)
        case "action":
            // Any menu action by selector name, such as `showDevTools:`.
            let selector = Selector(text)
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
            // Else the responder chain's, up to the app's, as a menu sends it.
            let target: AnyObject? = responds(to: selector) ? self : window?.responds(to: selector) == true ? window : nil
            guard NSApp.sendAction(selector, to: target, from: nil) else { throw ControlError("nothing took \(text)") }
        default:
            throw ControlError("unknown ui action \(action)")
        }
        return ["ok": true]
    }
}
#endif

// MARK: Agent panel

extension BrowserWindowController {
    func agentPanelContext(_ panel: AgentPanelView) -> String {
        guard let tab = selectedTab else { return "[Tiller: no tab is open]" }
        return "[Tiller: selected tab \(tab.id), \"\(tab.displayTitle)\", \(tab.isBlank ? "about:blank" : tab.url)]"
    }

    func agentPanelTabs(_ panel: AgentPanelView) -> [AgentTabMention] {
        // The tab in front first, then the others in the window's order.
        let open = tabs.filter { !$0.isBlank }
        return (open.filter { $0 === selectedTab } + open.filter { $0 !== selectedTab }).map {
            AgentTabMention(title: $0.displayTitle, url: $0.url, favicon: $0.favicon, isSelected: $0 === selectedTab)
        }
    }

    /// Widens the divider's grab area into the panel. The divider is a point
    /// wide, and the page beside it takes the mouse for itself.
    func splitView(
        _ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect,
        ofDividerAt dividerIndex: Int
    ) -> NSRect {
        if dividerIndex == 0 {
            // The sidebar's divider, grabbed from the sidebar's side.
            guard !sidebar.isHidden, !sidebar.isCollapsed else { return .zero }
            return NSRect(x: drawnRect.minX - 6, y: drawnRect.minY, width: drawnRect.width + 6, height: drawnRect.height)
        }
        guard !agentPanel.isHidden else { return .zero }
        return NSRect(x: drawnRect.minX, y: drawnRect.minY, width: drawnRect.width + 6, height: drawnRect.height)
    }
}

// MARK: History, passwords and import

extension BrowserWindowController {
    /// A page from the History menu. The URL is the item's represented object.
    /// Cmd and Cmd+Shift open it in a new tab, as a click on a link does.
    @objc func openHistoryItem(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? String else { return }
        open(url, .click(OpenDisposition.currentFlags))
    }

    /// Empties history, the start page's favicons and the recently closed
    /// tabs, for Clear History… and `tiller history clear`.
    func clearHistoryNow() {
        profile.history.clear()
        profile.session.clearClosedTabs()
        // So each open tab saves its favicon again.
        tabs.forEach { $0.recordedIcon = nil }
    }

    var tabCount: Int { tabs.count }

    @objc func clearHistory(_ sender: Any?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Clear all history?"
        alert.informativeText = "Removes every page from Tiller's history, including pages imported from Chrome, and forgets recently closed tabs. Cookies and saved passwords stay."
        alert.addButton(withTitle: "Clear History")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated { self.clearHistoryNow() }
        }
    }

    @objc func importFromChrome(_ sender: Any?) {
        guard let window, chromeImport == nil else { return }
        let controller = ChromeImportController(profile: profile)
        chromeImport = controller
        controller.begin(on: window) { [weak self] in self?.chromeImport = nil }
    }

    /// Fills the page's saved login. With several, asks which one from a menu
    /// under the key button.
    @objc func fillPassword(_ sender: Any?) {
        guard let tab = selectedTab else { return }
        let logins = savedLogins(for: tab)
        if logins.count == 1 { return fill(logins[0], in: tab) }
        guard !logins.isEmpty else { return }
        let menu = NSMenu()
        for login in logins {
            let item = MenuActionItem(title: login.username.isEmpty ? "(no username)" : login.username) { [weak self] in
                self?.fill(login, in: tab)
            }
            menu.addItem(item)
        }
        let button = addressBar.keyButton
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 4 : -4), in: button)
    }

    private func savedLogins(for tab: Tab) -> [PasswordStore.Entry] {
        SavedLogin.origin(of: tab.url).map { profile.passwords.logins(for: $0) } ?? []
    }

    private func fill(_ login: PasswordStore.Entry, in tab: Tab) {
        Task {
            do {
                let password = try await profile.passwords.password(for: login)
                guard tabs.contains(where: { $0 === tab }) else { return }
                tab.executeJavaScript(LoginFill.script(origin: login.origin, username: login.username, password: password))
            } catch {
                guard let window else { return }
                NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    @objc private func passwordsChanged(_ notification: Notification) {
        if let selectedTab { showState(of: selectedTab) }
    }
}

/// The link under the mouse, in a small plate at the bottom left of the page,
/// as other browsers show it. It fades in once a link is hovered and out
/// when the mouse leaves.
final class StatusBubbleView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var shownText = ""
    private var pendingShow: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        alphaValue = 0
        isHidden = true
        label.font = .systemFont(ofSize: Theme.FontSize.secondary)
        label.textColor = Theme.secondaryText
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = Theme.Radius.row
        layer.cornerCurve = .continuous
        layer.maskedCorners = [.layerMaxXMaxYCorner]
        layer.backgroundColor = Theme.background.dynamic(alpha: 0.96).layerColor
        layer.borderWidth = Theme.hairlineWidth
        layer.borderColor = Theme.hairline.layerColor
    }

    /// Shows `text`, or hides the bubble when it is empty. The URL loses its
    /// scheme, which is noise where it shows.
    func show(_ text: String) {
        var shown = text
        for scheme in ["https://", "http://"] where shown.hasPrefix(scheme) { shown.removeFirst(scheme.count) }
        guard shown != shownText else { return }
        shownText = shown
        pendingShow?.cancel()
        pendingShow = nil
        if shown.isEmpty {
            NSAnimationContext.runAnimationGroup { context in
                // Under Reduce Motion the bubble goes at once.
                context.duration = Theme.reduceMotion ? 0 : Theme.Duration.quick
                animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.shownText.isEmpty else { return }
                    self.isHidden = true
                }
            }
            return
        }
        label.stringValue = shown
        toolTip = text
        isHidden = false
        // A short wait keeps a sweep of the mouse across links from flashing.
        let show = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.shownText.isEmpty else { return }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Theme.reduceMotion ? 0 : Theme.Duration.standard
                    self.animator().alphaValue = 1
                }
            }
        }
        pendingShow = show
        DispatchQueue.main.asyncAfter(deadline: .now() + (alphaValue > 0 ? 0 : 0.12), execute: show)
    }

    // Lets the page under it take the mouse.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Holds the tabs' pages. As a card its top corners are rounded where it
/// meets the sidebar and the agent panel, and a hairline sets it apart from
/// them, which a light page on the light window would otherwise run into.
/// The hairline is a bordered layer with the card's own continuous corners,
/// so it follows the clip exactly.
final class PageCardView: NSView {
    var isCard = false { didSet { needsDisplay = true } }
    /// Whether the corner next to the agent panel is rounded too.
    var roundsTrailingCorner = false {
        didSet {
            needsDisplay = true
            needsLayout = true
        }
    }

    private let outline = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        outline.cornerCurve = .continuous
        outline.borderWidth = Theme.hairlineWidth
        // Above the pages, which are sublayers too.
        outline.zPosition = 1
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        let corners: CACornerMask = roundsTrailingCorner
            ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner] : [.layerMinXMaxYCorner]
        layer.cornerRadius = isCard ? Theme.Radius.card : 0
        layer.masksToBounds = isCard
        layer.maskedCorners = corners
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outline.isHidden = !isCard
        outline.cornerRadius = Theme.Radius.card
        outline.maskedCorners = corners
        outline.borderColor = Theme.hairline.layerColor
        CATransaction.commit()
        if outline.superlayer == nil { layer.addSublayer(outline) }
    }

    override func layout() {
        super.layout()
        // The top and the sides next to the sidebar and the panel. The bottom
        // and an open trailing side are the window's edge, so the outline
        // reaches past them and the card's clip cuts those lines off.
        let overhang = Theme.hairlineWidth
        var frame = bounds
        frame.origin.y -= overhang
        frame.size.height += overhang
        if !roundsTrailingCorner { frame.size.width += overhang }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outline.frame = frame
        CATransaction.commit()
    }
}

/// The dot on the agent button. Its color is set in `updateLayer`, so it
/// follows light and dark mode and the accent color as they change.
private final class AgentBadgeView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = Theme.busyDot / 2
        layer?.backgroundColor = Theme.accentColor.layerColor
    }

    // Faded out, it is still there; clicks go to the button under it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A menu item that runs a closure.
final class MenuActionItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run(_:)), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run(_ sender: Any?) { handler() }
}
