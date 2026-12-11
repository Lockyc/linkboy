import AppKit
import LinkboyCore

/// The reading window: toolbar over a list | viewer split. Reads a `Snapshot` of the chosen scope
/// (docs/architecture.md § The snapshot rule).
final class MainWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate, NSMenuItemValidation {
    /// Called once each time Miniflux starts rejecting the key; the app reopens setup and calls `attach` again on
    /// success.
    var onUnauthorized: (() -> Void)?

    private let session: ReadingSession
    private let prefs: PreferencesModel
    private var store: Store { session.store }
    private var snapshot: Snapshot {
        get { session.snapshot }
        set { session.snapshot = newValue }
    }
    private var current: Entry? {
        get { session.current }
        set { session.current = newValue }
    }
    private var pane: ViewerPane = .page
    /// nil until loaded, and when they couldn't be.
    private var categories: [CategoryRef]?
    private var categoriesLoading = false
    /// Why the last load failed, shown while there are no categories.
    private var categoriesFailure = MinifluxError.transport("").unavailable("Categories")
    private let undo = UndoManager()

    private let toolbar = ToolbarView()
    private let split = NSSplitView()
    private let listColumn = NSView()
    private let scopePopup = NSPopUpButton()
    private let status = NSTextField(labelWithString: "")
    private let list = EntryListView()
    private let viewer = ViewerContainer()
    private var settingSplit = false
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []

    init(store: Store, preferences: PreferencesModel) throws {
        self.session = try ReadingSession(store: store)
        self.prefs = preferences
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "linkboy"
        window.animationBehavior = .none
        window.minSize = NSSize(width: 860, height: 420)   // wider than the toolbar, so no control is clipped
        super.init(window: window)
        window.delegate = self
        undo.groupsByEvent = true
        buildContent(in: window)
        window.center()
        window.setFrameAutosaveName("main")

        toolbar.onAction = { [weak self] in self?.perform($0) }
        list.onSelect = { [weak self] in self?.open(index: $0) }
        viewer.onSplitFractionChange = { [weak self] f in self?.prefs.update { $0.splitFraction = f } }
        prefs.observe { [weak self] in self?.apply($0) }
        session.onChange = { [weak self] in self?.apply($0) }

        apply(prefs.value)
        rebuildScopeMenu()
        reloadList()
        viewer.showEmpty(layout: prefs.value.layout)
        setStatus("Updating…")
        refreshChrome()
        installMonitors()
        // Undoing or redoing Mark All can change the open item's read state.
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: undo, queue: .main) { [weak self] _ in
                self?.refreshChrome()
            })
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        monitors.forEach(NSEvent.removeMonitor)
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Starts syncing with `api` at `server` (`ReadingSession.attach`). On another server than the cache's, this
    /// window's per-server state (categories, the open pane, undo) goes too.
    func attach(api: MinifluxAPI, server: URL) {
        if session.attach(api: api, server: server) {
            categories = nil
            pane = .page
            undo.removeAllActions()
            viewer.showEmpty(layout: prefs.value.layout)
        }
        categoriesLoading = false
        loadCategories()
    }

    private func apply(_ change: ReadingSession.Change) {
        switch change {
        case .status(let text): setStatus(text)
        case .listTaken:
            reloadList()
            prefetchNext()
            rebuildScopeMenu()
            refreshChrome()
        case .listKept: rebuildScopeMenu()
        case .listRefreshed:
            reloadList(holding: true)
            prefetchNext()
            refreshChrome()
        case .synced: loadCategories(refresh: true)
        case .unauthorized: onUnauthorized?()
        case .chrome: refreshChrome()
        }
    }

    // MARK: - Layout

    private func buildContent(in window: NSWindow) {
        scopePopup.autoenablesItems = false
        scopePopup.target = self
        scopePopup.action = #selector(scopeChosen)
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let scopeRow = NSStackView(views: [scopePopup])
        scopeRow.orientation = .horizontal
        scopeRow.spacing = 8
        let header = NSStackView(views: [scopeRow, status])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 4
        header.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 6, right: 8)
        scopeRow.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -16).isActive = true
        status.widthAnchor.constraint(equalTo: scopeRow.widthAnchor).isActive = true

        let headerRule = NSBox()
        headerRule.boxType = .separator
        let column = NSStackView(views: [header, headerRule, list])
        column.orientation = .vertical
        column.spacing = 0
        column.alignment = .leading
        for v in [header, headerRule, list] { v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        pin(column, in: listColumn)

        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.addArrangedSubview(listColumn)
        split.addArrangedSubview(viewer)
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)

        let toolbarRule = NSBox()
        toolbarRule.boxType = .separator
        let root = NSStackView(views: [toolbar, toolbarRule, split])
        root.orientation = .vertical
        root.spacing = 0
        for v in [toolbar, toolbarRule, split] { v.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        let content = NSView()
        pin(root, in: content)
        window.contentView = content
        content.layoutSubtreeIfNeeded()
    }

    private func apply(_ p: Preferences) {
        list.apply(fontSize: p.listFontSize, density: p.density)
        WebViewer.pageKeys = p.bindings.pageKeys
        viewer.splitFraction = p.splitFraction
        if abs(listColumn.frame.width - p.listWidth) > 0.5 {
            settingSplit = true
            split.setPosition(p.listWidth, ofDividerAt: 0)
            settingSplit = false
        }
        if let current { viewer.show(entry: current, layout: p.layout, pane: pane) } else { viewer.showEmpty(layout: p.layout) }
        viewer.applySplitFraction()
        refreshChrome()
    }

    private func pin(_ child: NSView, in host: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            child.topAnchor.constraint(equalTo: host.topAnchor),
            child.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    // MARK: - Scope

    private func rebuildScopeMenu() {
        let menu = NSMenu()
        func add(_ title: String, _ scope: ListScope?) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = scope.map(ScopeBox.init)
            menu.addItem(item)
            return item
        }
        _ = add("Unread", .unread(category: nil, feed: nil))
        _ = add("Starred", .starred)
        menu.addItem(.separator())
        if let categories {
            for c in categories { _ = add(c.title, .unread(category: c.id, feed: nil)) }
        } else {
            let item = add("Categories", nil)
            item.isEnabled = false
            item.toolTip = categoriesLoading ? "Loading categories…" : categoriesFailure
        }
        scopePopup.menu = menu
        let index = menu.items.firstIndex { ($0.representedObject as? ScopeBox)?.scope == snapshot.scope } ?? 0
        scopePopup.selectItem(at: index)
    }

    /// Loads the categories, or with `refresh` (each successful sync) reloads them, so one added, renamed or
    /// deleted in Miniflux reaches the scope menu; the current list stays shown while it reloads, and through a
    /// failed reload.
    private func loadCategories(refresh: Bool = false) {
        guard let api = session.api, !categoriesLoading, refresh || categories == nil else { return }
        categoriesLoading = true
        if categories == nil { rebuildScopeMenu() }
        let generation = session.generation
        Task { @MainActor [weak self] in
            let result: Result<[CategoryRef], Error>
            do { result = .success(try await api.categories()) } catch { result = .failure(error) }
            guard let self, self.session.generation == generation else { return }
            self.categoriesLoading = false
            switch result {
            case .success(let loaded):
                self.categories = loaded.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            case .failure(let error):
                Log.sync.error("categories load failed: \(String(describing: error), privacy: .public)")
                self.categoriesFailure = (error as? MinifluxError ?? .transport("")).unavailable("Categories")
            }
            self.rebuildScopeMenu()
        }
    }

    @objc private func scopeChosen() {
        guard let scope = (scopePopup.selectedItem?.representedObject as? ScopeBox)?.scope else { return }
        guard scope != snapshot.scope else { return }
        current = nil
        pane = .page
        take(scope)
        viewer.showEmpty(layout: prefs.value.layout)
        refreshChrome()
    }

    private func take(_ scope: ListScope) { session.take(scope) }

    /// Points the prefetcher at the item after the open one in the current snapshot; nothing open, nothing held.
    private func prefetchNext() {
        guard let current else { return viewer.prefetcher.discardAll() }
        let targets = snapshot.prefetchTargets(after: current.id, depth: viewer.prefetcher.depth, admitted: session.admitted())
        viewer.prefetcher.prepare(targets) { [store] ids in (try? store.entries(ids: ids)) ?? [] }
    }

    /// `holding` keeps the selected row (else the top visible row) where it sits on screen.
    private func reloadList(holding: Bool = false) {
        let entries: [Entry]
        do { entries = try store.entries(ids: snapshot.ids) } catch {
            setStatus(ReadingSession.cacheReadFailed(error, reading: "the list's rows"))
            entries = []
        }
        list.setRows(ids: snapshot.ids, entries: entries, emptyText: emptyText(), holding: holding)
        list.select(row: snapshot.cursor)
    }

    private func emptyText() -> String {
        switch snapshot.scope {
        case .starred: return "No starred items"
        case .unread(let category?, _):
            let title = categories?.first { $0.id == category }?.title
            return title.map { "No unread items in \($0)" } ?? "No unread items"
        case .unread: return "No unread items"
        }
    }

    // MARK: - Keys and mouse

    /// The only route for reading keys, ⌘[ / ⌘] and ⌘R (the Go menu shows them as text, never as key equivalents). Keys are caught
    /// before the first responder sees them, but never in another window or while one of the window's own text
    /// fields is being edited. While a page has keyboard focus its unmodified keys go to the page, whose
    /// `FocusProbe` listener sends bound ones back through `routePageKey` when no text control has focus.
    private func installMonitors() {
        viewer.onPageKey = { [weak self] in self?.routePageKey($0) }
        // A nil from the router swallows the event; only a released controller passes it on unseen.
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            guard let self else { return e }
            return self.routeKey(e)
        }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown, handler: { [weak self] e in
            guard let self else { return e }
            return self.routeMouse(e)
        }) {
            monitors.append(m)
        }
    }

    private func routeKey(_ event: NSEvent) -> NSEvent? {
        guard let window, window.isKeyWindow, event.window === window,
              !(window.firstResponder is NSText || window.firstResponder is NSTextField),
              let combo = KeyCombo(event: event)
        else { return event }
        if let fixed = Self.fixedKeys.first(where: { $0.combo == combo }) {
            NSApp.sendAction(fixed.action, to: self, from: nil)
            return nil
        }
        guard let action = KeyRouter.route(combo, editableFocused: viewer.pageHasKeyboard, bindings: prefs.value.bindings)
        else { return event }
        let responder = window.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        Log.keys.info("""
            \(combo.display, privacy: .public) → \(action.rawValue, privacy: .public) via app, focus \(responder, privacy: .public)\
            \(event.isARepeat ? ", repeat" : "", privacy: .public)
            """)
        perform(action)
        return nil
    }

    /// The shortcuts no setting rebinds. The Go menu and Settings ▸ Keys list them from here, and `routeKey`
    /// answers them before the reading bindings.
    static let fixedKeys: [(title: String, combo: KeyCombo, action: Selector)] = [
        ("Back", KeyCombo(key: "[", modifiers: [.command]), #selector(historyBack(_:))),
        ("Forward", KeyCombo(key: "]", modifiers: [.command]), #selector(historyForward(_:))),
        ("Sync Now", KeyCombo(key: "r", modifiers: [.command]), #selector(syncNow(_:))),
    ]

    /// A key the page has already found bound and outside any text control.
    private func routePageKey(_ combo: KeyCombo) {
        guard window?.isKeyWindow == true,
              let action = KeyRouter.route(combo, editableFocused: false, bindings: prefs.value.bindings) else { return }
        Log.keys.info("\(combo.display, privacy: .public) → \(action.rawValue, privacy: .public) via page")
        perform(action)
    }

    /// Mouse buttons 4 and 5 (side buttons) go back and forward in the viewer under the pointer, and do nothing
    /// anywhere else. WebKit never hands them to the page, so they're handled here.
    private func routeMouse(_ event: NSEvent) -> NSEvent? {
        guard event.window === window, event.buttonNumber == 3 || event.buttonNumber == 4,
              let target = viewer.viewer(atWindowPoint: event.locationInWindow) else { return event }
        if event.buttonNumber == 3 { target.goBack() } else { target.goForward() }
        return nil
    }

    private func perform(_ action: Action) {
        switch action {
        case .next: goNext(nil)
        case .previous: goPrevious(nil)
        case .togglePane: togglePane()
        case .star: toggleStar()
        case .toggleRead: toggleRead(nil)
        case .openInBrowser: openInBrowser()
        }
    }

    /// Does what clicking the other segment of the Page/Comments control would, and nothing while that is disabled.
    private func togglePane() {
        let s = toolbarState()
        guard s.pane == nil else { return }
        if pane == .page {
            if s.comments == nil { showPane(.comments) }
        } else {
            showPane(.page)
        }
    }

    @objc func historyBack(_ sender: Any?) { viewer.focusedViewer.goBack() }

    @objc func historyForward(_ sender: Any?) { viewer.focusedViewer.goForward() }

    // MARK: - Reading

    private func perform(_ action: ToolbarView.Action) {
        switch action {
        case .previous: goPrevious(nil)
        case .next: goNext(nil)
        case .page: showPane(.page)
        case .comments: showPane(.comments)
        case .star: toggleStar()
        case .toggleRead: toggleRead(nil)
        case .openInBrowser: openInBrowser()
        }
    }

    @objc func goNext(_ sender: Any?) {
        if let sender { Log.keys.info("next via \(String(describing: type(of: sender)), privacy: .public)") }
        guard snapshot.next(admitted: session.admitted()) != nil, let cursor = snapshot.cursor else { return }
        open(index: cursor)
    }

    @objc func goPrevious(_ sender: Any?) {
        if let sender { Log.keys.info("previous via \(String(describing: type(of: sender)), privacy: .public)") }
        guard snapshot.previous() != nil, let cursor = snapshot.cursor else { return }
        open(index: cursor)
    }

    private func open(index: Int) {
        guard snapshot.ids.indices.contains(index),
              var entry = (try? store.entries(ids: [snapshot.ids[index]]))?.first else { return }
        let movesForward = current.flatMap { snapshot.ids.firstIndex(of: $0.id) }.map { $0 < index } ?? true
        snapshot.cursor = index
        if entry.status == .unread {
            entry.status = .read
            record([.status(id: entry.id, .read)])
            list.update([entry])
        }
        current = entry
        pane = .page
        list.select(row: index)
        viewer.show(entry: entry, layout: prefs.value.layout, pane: pane, usePrefetched: movesForward)
        prefetchNext()
        refreshChrome()
    }

    private func showPane(_ p: ViewerPane) {
        guard let current else { return }
        if p == .comments && current.commentsURL == nil { return refreshChrome() }
        pane = p
        viewer.show(entry: current, layout: prefs.value.layout, pane: p)
        refreshChrome()
    }

    private func toggleStar() {
        guard var entry = current else { return }
        entry.starred.toggle()
        current = entry
        record([.starred(id: entry.id, entry.starred)])
        list.update([entry])
        refreshChrome()
    }

    /// Marks the open item unread, or read again; it stays open and in the list either way.
    @objc func toggleRead(_ sender: Any?) {
        guard var entry = current else { return }
        entry.status = entry.status == .unread ? .read : .unread
        current = entry
        record([.status(id: entry.id, entry.status)])
        list.update([entry])
        refreshChrome()
    }

    private func record(_ changes: [PendingChange]) { session.record(changes) }

    private func openInBrowser() {
        guard let current else { return }
        let focused = viewer.focusedViewer
        let start = focused === viewer.commentsViewer ? current.commentsURL ?? current.url : current.url
        NSWorkspace.shared.open(focused.url ?? start)
    }

    // MARK: - Mark all

    @objc func markAll(_ sender: Any?) {
        let found: MarkAllPlan?
        do { found = try MarkAllPlan.plan(for: snapshot, store: store) } catch {
            return setStatus(ReadingSession.cacheReadFailed(error, reading: "Mark All as Read's items"))
        }
        guard let plan = found else { return }
        let alert = NSAlert()
        alert.messageText = plan.prompt
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Mark as Read")
        alert.window.animationBehavior = .none
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        apply(plan, as: .read)
    }

    /// Applies `plan` (or, for `.unread`, takes it back), and registers the opposite with the window's undo.
    private func apply(_ plan: MarkAllPlan, as status: EntryStatus) {
        let ids = plan.ids
        record(ids.map { .status(id: $0, status) })
        let changed = ((try? store.entries(ids: ids)) ?? []).map { e -> Entry in
            var e = e
            e.status = status
            return e
        }
        list.update(changed)
        if let id = current?.id, ids.contains(id) { current?.status = status }
        undo.registerUndo(withTarget: self) { target in
            target.apply(plan, as: status == .read ? .unread : .read)
        }
        undo.setActionName("Mark All")
        refreshChrome()
    }

    // MARK: - Sync

    @objc func syncNow(_ sender: Any?) { session.syncNow() }

    private var syncUnavailable: String? { session.syncUnavailable }

    private func setStatus(_ text: String) {
        status.stringValue = text
        status.toolTip = text
    }

    // MARK: - Chrome

    private func refreshChrome() {
        toolbar.update(toolbarState())
    }

    private func toolbarState() -> ToolbarState {
        var s = ToolbarState()
        let cursor = snapshot.cursor
        if snapshot.ids.isEmpty {
            s.previous = "The list is empty"
            s.next = "The list is empty"
        } else {
            if cursor == nil || cursor == 0 { s.previous = "No earlier item" }
            var probe = snapshot
            if probe.next(admitted: session.admitted()) == nil {
                if case .starred = snapshot.scope { s.next = "This is the last item" } else { s.next = "Nothing unread below" }
            }
        }
        if let current {
            if prefs.value.layout == .sideBySide { s.pane = "Page and comments are side by side" }
            if current.commentsURL == nil { s.comments = ViewerContainer.noComments }
            s.showingComments = pane == .comments && prefs.value.layout == .single
            s.starred = current.starred
            s.isRead = current.status != .unread
        } else {
            s.pane = ViewerContainer.noItem
            s.comments = ViewerContainer.noItem
            s.star = ViewerContainer.noItem
            s.read = ViewerContainer.noItem
            s.isRead = true
            s.openInBrowser = ViewerContainer.noItem
        }
        return s
    }

    /// Why Mark All as Read is unavailable, or nil when it can run.
    private var markAllUnavailable: String? {
        ((try? store.unreadCount(among: snapshot.ids)) ?? 0) == 0 ? "Nothing unread in this list" : nil
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let s = toolbarState()
        switch item.action {
        case #selector(toggleRead(_:)):
            item.title = s.isRead ? "Mark as Unread" : "Mark as Read"
            item.toolTip = s.read
            return s.read == nil
        case #selector(markAll(_:)): item.toolTip = markAllUnavailable; return markAllUnavailable == nil
        case #selector(goNext(_:)): item.toolTip = s.next; return s.next == nil
        case #selector(goPrevious(_:)): item.toolTip = s.previous; return s.previous == nil
        case #selector(historyBack(_:)):
            let ok = viewer.focusedViewer.canGoBack
            item.toolTip = ok ? nil : "No earlier page in this pane"
            return ok
        case #selector(historyForward(_:)):
            let ok = viewer.focusedViewer.canGoForward
            item.toolTip = ok ? nil : "No later page in this pane"
            return ok
        case #selector(syncNow(_:)): item.toolTip = syncUnavailable; return syncUnavailable == nil
        default: return true
        }
    }

    // MARK: - NSWindowDelegate / NSSplitViewDelegate

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undo }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat { Preferences.listWidthRange.lowerBound }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(Preferences.listWidthRange.upperBound, splitView.bounds.width - 300)
    }

    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool { view !== listColumn }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !settingSplit, NSApp.currentEvent?.type == .leftMouseDragged else { return }
        let width = listColumn.frame.width.rounded()
        prefs.update { $0.listWidth = width }
    }
}

/// `ListScope` as a menu item's represented object.
private final class ScopeBox: NSObject {
    let scope: ListScope
    init(_ scope: ListScope) { self.scope = scope }
}
