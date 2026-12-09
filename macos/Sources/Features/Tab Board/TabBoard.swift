import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    /// Posted when a shared tab board preference (layout or visibility) changes.
    static let tabBoardPreferencesDidChange = Notification.Name("com.mitchellh.ghostty.tabBoardPreferencesDidChange")
}

enum TerminalTabLayout: String, CaseIterable {
    case board
    case sidebar

    var title: String {
        switch self {
        case .board: "Tab Board"
        case .sidebar: "Sidebar Tabs"
        }
    }
}

/// The state behind the tab board of a single terminal window.
///
/// Ghostty tabs are separate NSWindows grouped by AppKit into a native tab group, so
/// every window in a group owns its own model and renders its own copy of the board.
/// Only the selected window is visible, so the copies never appear side by side. Tab
/// metadata comes from the shared `TabBoardStore`.
@MainActor
class TabBoardModel: ObservableObject {
    // MARK: Shared preferences

    private static let layoutKey = "TerminalTabLayout"
    private static let visibleKey = "TabSidebarVisible"
    private static let collapsedKey = "TabPanelCollapsed"
    private static let projectGroupingKey = "TabBoardGroupByProject"
    private static let heightKey = "TabBoardHeight"
    private static let emptyColumnVisibilityKey = "TabBoardEmptyColumnVisibility"
    private static let collapsedSidebarColumnsKey = "TabSidebarCollapsedStatuses"
    static let minimumHeight: CGFloat = 148
    static let collapsedHeight: CGFloat = 32
    static let collapseHeightThreshold: CGFloat = 80

    static var isVisible: Bool {
        get { UserDefaults.standard.object(forKey: visibleKey) as? Bool ?? true }
        set { setPreference(newValue, forKey: visibleKey) }
    }

    static var isCollapsed: Bool {
        get { UserDefaults.standard.bool(forKey: collapsedKey) }
        set { setPreference(newValue, forKey: collapsedKey) }
    }

    static var layout: TerminalTabLayout {
        let stored = UserDefaults.standard.string(forKey: layoutKey)
        return stored.flatMap(TerminalTabLayout.init(rawValue:)) ?? .board
    }

    static func selectLayout(_ layout: TerminalTabLayout) {
        if Self.layout != layout {
            isExpanded = false
            setPreference(layout.rawValue, forKey: layoutKey)
        }
        if !isVisible { isVisible = true }
        if isCollapsed { isCollapsed = false }
    }

    static var hasCustomHeight: Bool {
        UserDefaults.standard.object(forKey: heightKey) != nil
    }

    static var height: CGFloat {
        get {
            let stored = UserDefaults.standard.object(forKey: heightKey) as? Double ?? 300
            return max(CGFloat(stored), minimumHeight)
        }
        set { setPreference(Double(newValue), forKey: heightKey) }
    }

    static var groupsByProject: Bool {
        get { UserDefaults.standard.bool(forKey: projectGroupingKey) }
        set { setPreference(newValue, forKey: projectGroupingKey) }
    }

    private static var emptyColumnVisibility: [String: Bool] {
        UserDefaults.standard.dictionary(forKey: emptyColumnVisibilityKey) as? [String: Bool] ?? [:]
    }

    private static var collapsedSidebarColumns: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: collapsedSidebarColumnsKey) ?? [])
    }

    static var isExpanded = false {
        didSet {
            NotificationCenter.default.post(name: .tabBoardPreferencesDidChange, object: nil)
        }
    }

    /// Whether the native tab bar should be hidden because the board replaces it.
    static var hidesNativeTabBar: Bool { isVisible }

    static func setPreference(_ value: Any, forKey key: String) {
        UserDefaults.standard.set(value, forKey: key)
        NotificationCenter.default.post(name: .tabBoardPreferencesDidChange, object: nil)
    }

    /// Asks the boards to re-read their tabs. Call this whenever tabs are added,
    /// removed, reordered or selected.
    static func setNeedsRefresh() {
        TabBoardStore.shared.setNeedsUpdate()
        refreshAll()
    }

    /// Re-reads the selection of every window's board right away. Switching tabs
    /// changes nothing in the tab metadata, so this can't wait for the store to publish.
    static func refreshAll() {
        for window in NSApp.windows {
            (window.windowController as? TerminalController)?.tabBoard.refresh()
        }
    }

    // MARK: Per-window state

    @Published private(set) var tabs: [TabInfo] = []
    @Published fileprivate(set) var selectedID: ObjectIdentifier?
    @Published var query: String = ""
    @Published private(set) var groupsByProject = TabBoardModel.groupsByProject
    @Published var moveError: String?
    @Published private var emptyColumnVisibility = TabBoardModel.emptyColumnVisibility
    @Published private var collapsedSidebarColumns = TabBoardModel.collapsedSidebarColumns

    let frame = TabBoardFrame()
    let sidebarFrame = TabSidebarFrame()

    /// The window this board belongs to.
    weak var window: NSWindow? {
        didSet { refresh() }
    }

    private var cancellables: Set<AnyCancellable> = []

    /// Observes the tab group's selected window so the highlight follows tab switches
    /// (clicks, ⌘1-9, ⌘⇧[ / ]) in the same run loop turn.
    private var selectionObservation: NSKeyValueObservation?
    private weak var observedTabGroup: NSWindowTabGroup?

    init() {
        TabBoardStore.shared.$tabs
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .tabBoardPreferencesDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.frame.sync()
                self.sidebarFrame.sync()
                if self.groupsByProject != Self.groupsByProject {
                    self.groupsByProject = Self.groupsByProject
                }
                if self.emptyColumnVisibility != Self.emptyColumnVisibility {
                    self.emptyColumnVisibility = Self.emptyColumnVisibility
                }
                if self.collapsedSidebarColumns != Self.collapsedSidebarColumns {
                    self.collapsedSidebarColumns = Self.collapsedSidebarColumns
                }
                self.refresh()
            }
            .store(in: &cancellables)
    }

    private var groupWindows: [NSWindow] {
        guard let window else { return [] }
        return window.tabGroup?.windows ?? [window]
    }

    func refresh() {
        guard window != nil else {
            tabs = []
            return
        }

        let store = TabBoardStore.shared.tabs
        let next = groupWindows.compactMap { store[ObjectIdentifier($0)] }
        if next != tabs {
            tabs = next
            frame.updateCompactLayout(next.count == 1 && next.first?.issueKey == nil && next.first?.pullRequest == nil)
        }

        updateSelection()
        observeSelection()
        syncNativeTabBar()
    }

    private func updateSelection() {
        guard let window else { return }
        let selected = ObjectIdentifier(window.tabGroup?.selectedWindow ?? window)
        if selected != selectedID {
            selectedID = selected
        }
    }

    private func observeSelection() {
        let tabGroup = window?.tabGroup
        guard tabGroup !== observedTabGroup else { return }
        observedTabGroup = tabGroup
        selectionObservation = tabGroup?.observe(\.selectedWindow, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.updateSelection() }
        }
    }

    /// The board replaces the native tab bar, so collapse the tab bar accessory while
    /// the board is shown. `toggleTabBar` is unreliable for Ghostty windows, so we hide
    /// the accessory AppKit uses for the tab bar instead. TerminalWindow also applies this
    /// when AppKit adds the accessory later.
    private func syncNativeTabBar() {
        guard let window else { return }
        for accessory in window.titlebarAccessoryViewControllers
        where accessory.identifier == TerminalWindow.tabBarIdentifier && accessory.isHidden != Self.hidesNativeTabBar {
            accessory.isHidden = Self.hidesNativeTabBar
        }
    }

    var availableColumns: [TabBoardColumn] {
        TabBoardColumn.grouping(tabs, workflow: tabs.flatMap { $0.issue?.workflow ?? [] })
    }

    func visibleColumns(in columns: [TabBoardColumn], includeEmpty: Bool) -> [TabBoardColumn] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty {
            return columns.compactMap { $0.matching(search) }
        }
        return columns.filter { !$0.tabs.isEmpty || (includeEmpty && showsEmptyColumn($0.id)) }
    }

    func showsEmptyColumn(_ kind: TabBoardColumn.Kind) -> Bool {
        guard let key = kind.visibilityKey else { return false }
        return emptyColumnVisibility[key] ?? kind.shownWhenEmptyByDefault
    }

    func setShowsEmptyColumn(_ visible: Bool, for kind: TabBoardColumn.Kind) {
        guard let key = kind.visibilityKey else { return }
        var preferences = Self.emptyColumnVisibility
        preferences[key] = visible == kind.shownWhenEmptyByDefault ? nil : visible
        emptyColumnVisibility = preferences
        Self.setPreference(preferences, forKey: Self.emptyColumnVisibilityKey)
    }

    func toggleProjectGrouping() {
        Self.groupsByProject.toggle()
    }

    func isSidebarColumnCollapsed(_ column: TabBoardColumn.Kind) -> Bool {
        collapsedSidebarColumns.contains(column.collapseKey)
    }

    func toggleSidebarColumn(_ column: TabBoardColumn.Kind) {
        var collapsed = Self.collapsedSidebarColumns
        let key = column.collapseKey
        if collapsed.remove(key) == nil { collapsed.insert(key) }
        collapsedSidebarColumns = collapsed
        Self.setPreference(collapsed.sorted(), forKey: Self.collapsedSidebarColumnsKey)
    }

    func toggleExpanded() {
        if !Self.isExpanded && Self.isCollapsed {
            Self.isCollapsed = false
        }
        Self.isExpanded.toggle()
    }

    func toggleCollapsed() {
        setCollapsed(!Self.isCollapsed)
    }

    func setCollapsed(_ collapsed: Bool) {
        if collapsed && Self.isExpanded {
            Self.isExpanded = false
        }
        if Self.isCollapsed != collapsed {
            Self.isCollapsed = collapsed
        }
    }

    func canDrop(_ tab: TabInfo, on column: TabBoardColumn.Kind) -> Bool {
        guard !tab.isMovingIssue else { return false }
        return TabBoardColumn.Kind(tab: tab) == column || tab.issue?.status(in: column) != nil
    }

    func dropPlacement(for tab: TabInfo, in column: TabBoardColumn, at y: CGFloat,
                       frames: [ObjectIdentifier: CGRect]) -> TabDropPlacement? {
        let destinations = dropNeighbors(of: tab, in: column.tabs).compactMap { candidate in
            frames[candidate.id].map { (candidate.id, $0) }
        }
        if let next = destinations.first(where: { y <= $0.1.maxY }) {
            return TabDropPlacement(target: next.0, after: y >= next.1.midY)
        }
        return destinations.last.map { TabDropPlacement(target: $0.0, after: true) }
    }

    private func dropNeighbors(of tab: TabInfo, in candidates: [TabInfo]) -> [TabInfo] {
        candidates.filter { candidate in
            guard candidate.id != tab.id else { return false }
            return !groupsByProject || candidate.issue?.project?.id == tab.issue?.project?.id
        }
    }

    func drop(_ id: ObjectIdentifier, into column: TabBoardColumn.Kind, placement: TabDropPlacement?) async {
        guard let tab = tabs.first(where: { $0.id == id }), canDrop(tab, on: column) else { return }

        let changesStatus = TabBoardColumn.Kind(tab: tab) != column
        if changesStatus {
            guard let issue = tab.issue, let status = issue.status(in: column),
                  !LinearClient.shared.isMoving(issue.identifier) else { return }
            moveError = nil
            guard await LinearClient.shared.move(issue, to: status) else {
                moveError = "Couldn’t move \(issue.identifier) to \(status.name) in Linear."
                return
            }
        }

        let neighbors = dropNeighbors(of: tab, in: tabs.filter { TabBoardColumn.Kind(tab: $0) == column })
        if let placement, neighbors.contains(where: { $0.id == placement.target }) {
            move(id, to: placement.target, after: placement.after)
        } else if changesStatus, let last = neighbors.last {
            move(id, to: last.id, after: true)
        }
        if changesStatus { Self.refreshAll() }
    }

    var shortcuts: [ObjectIdentifier: String] {
        guard let controller = window?.windowController as? TerminalController else { return [:] }

        var shortcuts: [ObjectIdentifier: String] = [:]
        for (index, tab) in orderedTabs.prefix(9).enumerated() {
            if let shortcut = controller.ghostty.config.keyboardShortcut(for: "goto_tab:\(index + 1)") {
                shortcuts[tab.id] = "\(shortcut)"
            }
        }
        return shortcuts
    }

    private var orderedTabs: [TabInfo] {
        guard Self.isVisible else { return tabs }
        return tabsByStatus(in: availableColumns).flatMap { $0 }
    }

    private func tabsByStatus(in columns: [TabBoardColumn]) -> [[TabInfo]] {
        columns.compactMap { column in
            guard !column.tabs.isEmpty else { return nil }
            return column.sections(groupedByProject: groupsByProject).flatMap(\.tabs)
        }
    }

    // MARK: Actions

    private func window(for id: ObjectIdentifier) -> NSWindow? {
        groupWindows.first { ObjectIdentifier($0) == id }
    }

    func select(_ id: ObjectIdentifier, preservingBoard: Bool = false) {
        guard let target = window(for: id) else { return }

        // Move the highlight in every copy of the board before switching, so the
        // window that appears already shows itself as selected.
        for groupWindow in groupWindows {
            guard let board = (groupWindow.windowController as? TerminalController)?.tabBoard else { continue }
            if preservingBoard && board.query != query { board.query = query }
            board.selectedID = id
        }

        if Self.isExpanded && !preservingBoard { Self.isExpanded = false }
        target.tabGroup?.selectedWindow = target
        target.makeKeyAndOrderFront(nil)
        if let controller = target.windowController as? TerminalController, let surface = controller.focusedSurface {
            Ghostty.moveFocus(to: surface)
        }
    }

    func close(_ id: ObjectIdentifier) {
        guard let target = window(for: id) else { return }
        (target.windowController as? TerminalController)?.closeTab(nil)
    }

    private func move(_ id: ObjectIdentifier, to targetID: ObjectIdentifier, after: Bool) {
        guard id != targetID, let tabGroup = window?.tabGroup else { return }
        let windows = tabGroup.windows
        guard let source = windows.firstIndex(where: { ObjectIdentifier($0) == id }),
              let target = windows.firstIndex(where: { ObjectIdentifier($0) == targetID }) else { return }

        var destination = target
        if source < target { destination -= 1 }
        if after { destination += 1 }
        guard source != destination else { return }

        let moving = windows[source]

        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        if moving === tabGroup.selectedWindow {
            if destination < source {
                for passed in windows[destination..<source].reversed() {
                    reposition(passed, in: tabGroup, nextTo: moving, ordered: .above)
                }
            } else {
                for passed in windows[(source + 1)...destination] {
                    reposition(passed, in: tabGroup, nextTo: moving, ordered: .below)
                }
            }
        } else {
            reposition(moving, in: tabGroup, nextTo: windows[target], ordered: after ? .above : .below)
        }
        NSAnimationContext.endGrouping()

        (moving.windowController as? TerminalController)?.relabelTabs()
        Self.setNeedsRefresh()
    }

    private func reposition(_ moving: NSWindow, in group: NSWindowTabGroup, nextTo target: NSWindow,
                            ordered: NSWindow.OrderingMode) {
        let windows = group.windows
        guard let original = windows.firstIndex(of: moving) else { return }
        group.removeWindow(moving)
        if !target.addTabbedWindowSafely(moving, ordered: ordered) {
            if original > 0 {
                windows[original - 1].addTabbedWindowSafely(moving, ordered: .above)
            } else if windows.count > 1 {
                windows[1].addTabbedWindowSafely(moving, ordered: .below)
            }
        }
    }

    func newTab() {
        if Self.isExpanded { Self.isExpanded = false }
        (window?.windowController as? TerminalController)?.newTab(nil)
    }

    func setUnread(_ id: ObjectIdentifier, _ unread: Bool) {
        TabBoardStore.shared.setUnread(id, unread)
    }

    func openIssue(_ tab: TabInfo) {
        guard let url = tab.linearURL else { return }
        NSWorkspace.shared.open(url, configuration: .init()) { _, error in
            if error != nil, let webURL = tab.issue?.url {
                DispatchQueue.main.async { NSWorkspace.shared.open(webURL) }
            }
        }
    }

    var navigationWindows: [NSWindow] {
        let windows = groupWindows
        let byID = Dictionary(uniqueKeysWithValues: windows.map { (ObjectIdentifier($0), $0) })
        let ordered = orderedTabs.compactMap { byID[$0.id] }
        return ordered + windows.filter { !ordered.contains($0) }
    }

    func navigate(_ direction: Int, betweenColumns: Bool) {
        guard Self.isVisible && (!Self.isCollapsed || Self.isExpanded) else {
            if !betweenColumns { selectAdjacent(direction, unreadOnly: false) }
            return
        }

        let sidebarIsVisible = Self.layout == .sidebar && !Self.isExpanded
        let visible = visibleColumns(in: availableColumns, includeEmpty: !sidebarIsVisible)
            .filter { !sidebarIsVisible || !isSidebarColumnCollapsed($0.id) }
        let groups = tabsByStatus(in: visible)
        let isSidebarList = sidebarIsVisible && !betweenColumns
        let columns = isSidebarList ? [groups.flatMap { $0 }] : groups
        guard let first = columns.first?.first, let last = columns.last?.last else { return }
        guard let column = columns.firstIndex(where: { $0.contains(where: { $0.id == selectedID }) }),
              let row = columns[column].firstIndex(where: { $0.id == selectedID }) else {
            select(direction > 0 ? first.id : last.id, preservingBoard: true)
            return
        }

        if betweenColumns {
            let nextColumn = column + direction
            guard columns.indices.contains(nextColumn) else { return }
            let nextRow = min(row, columns[nextColumn].count - 1)
            select(columns[nextColumn][nextRow].id, preservingBoard: true)
        } else {
            let cards = columns[column]
            var nextRow = row + direction
            if isSidebarList {
                nextRow = (nextRow + cards.count) % cards.count
            }
            guard cards.indices.contains(nextRow), nextRow != row else { return }
            select(cards[nextRow].id, preservingBoard: true)
        }
    }

    /// Selects the tab above (negative offset) or below the selected one, wrapping
    /// around. With `unreadOnly`, skips to the nearest tab that needs attention,
    /// like Slack's ⌥⇧↑/↓.
    func selectAdjacent(_ direction: Int, unreadOnly: Bool) {
        let ordered = orderedTabs
        guard !ordered.isEmpty else { return }

        let current = ordered.firstIndex { $0.id == selectedID } ?? (direction > 0 ? -1 : ordered.count)
        for step in 1...ordered.count {
            let index = ((current + direction * step) % ordered.count + ordered.count) % ordered.count
            let candidate = ordered[index]
            if candidate.id == selectedID { return }
            if !unreadOnly || candidate.needsAttention {
                select(candidate.id)
                return
            }
        }
    }
}

@MainActor
final class TabBoardFrame: ObservableObject {
    @Published private(set) var layout = TabBoardModel.layout
    @Published private(set) var isVisible = TabBoardModel.isVisible
    @Published private(set) var isCollapsed = TabBoardModel.isCollapsed
    @Published private(set) var preferredHeight = TabBoardModel.height
    @Published private(set) var isExpanded = TabBoardModel.isExpanded
    private var isCompact = false

    func updateCompactLayout(_ isCompact: Bool) {
        guard self.isCompact != isCompact else { return }
        self.isCompact = isCompact
        syncHeight()
    }

    func sync() {
        if layout != TabBoardModel.layout {
            layout = TabBoardModel.layout
        }
        if isVisible != TabBoardModel.isVisible {
            isVisible = TabBoardModel.isVisible
        }
        if isCollapsed != TabBoardModel.isCollapsed {
            isCollapsed = TabBoardModel.isCollapsed
        }
        syncHeight()
        if isExpanded != TabBoardModel.isExpanded {
            isExpanded = TabBoardModel.isExpanded
        }
    }

    private func syncHeight() {
        let height = isCompact && !TabBoardModel.hasCustomHeight ? TabBoardModel.minimumHeight : TabBoardModel.height
        if preferredHeight != height {
            preferredHeight = height
        }
    }

    func commitHeight(_ height: CGFloat) {
        TabBoardModel.height = height
        syncHeight()
    }

    func setCollapsed(_ collapsed: Bool) {
        if collapsed && TabBoardModel.isExpanded {
            TabBoardModel.isExpanded = false
        }
        if TabBoardModel.isCollapsed != collapsed {
            TabBoardModel.isCollapsed = collapsed
        }
    }
}

struct TabDropPlacement: Equatable {
    let target: ObjectIdentifier
    let after: Bool
}

struct TabBoardColumn: Identifiable {
    enum Kind: Hashable {
        case status(type: String, name: String)
        case unknownStatus
        case otherTabs

        init(status: LinearIssue.Status) {
            self = .status(type: status.type, name: status.name)
        }

        init(tab: TabInfo) {
            if let status = tab.issue?.status {
                self.init(status: status)
            } else if tab.issueKey != nil {
                self = .unknownStatus
            } else {
                self = .otherTabs
            }
        }

        var title: String {
            switch self {
            case .status(_, let name): name
            case .unknownStatus: "Unknown status"
            case .otherTabs: "Other tabs"
            }
        }

        var type: String {
            if case .status(let type, _) = self { return type }
            return ""
        }

        var visibilityKey: String? {
            guard case .status(let type, let name) = self, type != "duplicate" else { return nil }
            return "\(type):\(name)"
        }

        var collapseKey: String {
            switch self {
            case .status(let type, let name): "status:\(type):\(name)"
            case .unknownStatus: "unknownStatus"
            case .otherTabs: "otherTabs"
            }
        }

        var shownWhenEmptyByDefault: Bool {
            guard case .status(let type, let name) = self else { return false }
            switch (type, name.lowercased()) {
            case ("started", "in progress"), ("started", "in review"), ("completed", "done"): return true
            default: return false
            }
        }

        var order: Int {
            switch self {
            case .status(let type, _):
                switch type {
                case "triage": 0
                case "backlog": 1
                case "unstarted": 2
                case "started": 3
                case "completed": 4
                case "canceled", "duplicate": 5
                default: 6
                }
            case .unknownStatus: 7
            case .otherTabs: -1
            }
        }
    }

    struct Section: Identifiable {
        let id: String
        let project: LinearIssue.Project?
        let title: String?
        let tabs: [TabInfo]
    }

    let id: Kind
    let tabs: [TabInfo]
    private let status: LinearIssue.Status?
    let progress: Double

    var color: Color { Color(linearHex: status?.color) ?? .secondary }

    func matching(_ query: String) -> Self? {
        let matchingTabs = tabs.filter { $0.matches(query) }
        guard !matchingTabs.isEmpty else { return nil }
        return Self(id: id, tabs: matchingTabs, status: status, progress: progress)
    }

    func sections(groupedByProject: Bool, displaying displayTabs: [TabInfo]? = nil) -> [Section] {
        let tabs = displayTabs ?? self.tabs
        guard groupedByProject, id != .otherTabs else {
            return [Section(id: "", project: nil, title: nil, tabs: tabs)]
        }

        return Dictionary(grouping: tabs, by: { $0.issue?.project?.id ?? "" })
            .map { id, tabs in
                let project = tabs.first?.issue?.project
                return Section(id: id, project: project, title: project?.name ?? "No project", tabs: tabs)
            }
            .sorted { ($0.id.isEmpty ? 1 : 0, $0.title ?? "", $0.id) < ($1.id.isEmpty ? 1 : 0, $1.title ?? "", $1.id) }
    }

    static func grouping(_ tabs: [TabInfo], workflow: [LinearIssue.Status] = []) -> [Self] {
        let groupedTabs = Dictionary(grouping: tabs.filter { !$0.isAwaitingBoardColumn }, by: Kind.init(tab:))
        let states = Dictionary(
            grouping: workflow.filter { $0.type != "duplicate" } + tabs.compactMap { $0.issue?.status },
            by: Kind.init(status:))
        let kinds = Set(groupedTabs.keys).union(states.keys)
        let representative = states.compactMapValues { $0.min { ($0.position, $0.id) < ($1.position, $1.id) } }
        let ordered = kinds.sorted { a, b in
            (a.order, representative[a]?.position ?? 0, a.title, a.type) < (b.order, representative[b]?.position ?? 0, b.title, b.type)
        }
        let started = ordered.filter { $0.type == "started" }

        return ordered.map { kind in
            let index = started.firstIndex(of: kind) ?? 0
            let progress = 0.25 + 0.5 * Double(index) / Double(max(1, started.count - 1))
            return Self(id: kind, tabs: groupedTabs[kind] ?? [], status: representative[kind], progress: progress)
        }
    }
}

private extension LinearIssue {
    func status(in column: TabBoardColumn.Kind) -> Status? {
        let matches = workflow.filter { $0.type != "duplicate" && TabBoardColumn.Kind(status: $0) == column }
        guard matches.count == 1 else { return nil }
        return matches.first
    }
}

struct TerminalTabsLayout<Content: View>: View {
    let model: TabBoardModel
    @ObservedObject var frame: TabBoardFrame
    @ObservedObject var sidebarFrame: TabSidebarFrame
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var availableHeight: CGFloat?
    let content: Content

    init(model: TabBoardModel, @ViewBuilder content: () -> Content) {
        self.model = model
        self.frame = model.frame
        self.sidebarFrame = model.sidebarFrame
        self.content = content()
    }

    private var panelAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 1.0)
    }

    var body: some View {
        let sidebarWidth = frame.isCollapsed ? TabSidebarFrame.collapsedWidth : sidebarFrame.width
        HStack(spacing: 0) {
            if frame.isVisible && frame.layout == .sidebar && !frame.isExpanded {
                ZStack(alignment: .topLeading) {
                    TabBoardView(model: model, isExpanded: false, isSidebar: true)
                        .frame(width: sidebarFrame.width, alignment: .leading)
                        .opacity(frame.isCollapsed ? 0 : 1)
                        .allowsHitTesting(!frame.isCollapsed)
                        .accessibilityHidden(frame.isCollapsed)

                    CollapsedTabSidebarView(model: model, onExpand: { frame.setCollapsed(false) })
                        .frame(width: TabSidebarFrame.collapsedWidth)
                        .opacity(frame.isCollapsed ? 1 : 0)
                        .allowsHitTesting(frame.isCollapsed)
                        .accessibilityHidden(!frame.isCollapsed)
                }
                .frame(width: sidebarWidth, alignment: .leading)
                .clipped()
                .background(TabBoardPalette.canvas)
                .acceptsClicksWhileWindowInactive()
                .overlay(alignment: .trailing) {
                    if !frame.isCollapsed {
                        TabSidebarResizeHandle(frame: sidebarFrame, onCollapse: { frame.setCollapsed(true) })
                    }
                }
                TabSidebarDivider(frame: sidebarFrame)
            }

            terminalAndBoard
        }
        .animation(panelAnimation, value: frame.isCollapsed)
        .animation(panelAnimation, value: frame.isExpanded)
    }

    private var terminalAndBoard: some View {
        let showsBoard = frame.isVisible && (frame.layout == .board || frame.isExpanded)
        let isExpanded = showsBoard && frame.isExpanded
        let isBoardCollapsed = showsBoard && frame.isCollapsed && !isExpanded
        let windowHeight = availableHeight ?? frame.preferredHeight
        let openHeight = min(frame.preferredHeight, windowHeight)
        let collapsedHeight = min(TabBoardModel.collapsedHeight, windowHeight)
        let activeHeight = isBoardCollapsed ? collapsedHeight : openHeight
        let overlayHeight = isExpanded ? windowHeight : activeHeight
        let coversTerminal = isExpanded || (showsBoard && !isBoardCollapsed && availableHeight != nil && openHeight == windowHeight)
        return VStack(spacing: 0) {
            content
                .accessibilityHidden(coversTerminal)
                .allowsHitTesting(!coversTerminal)

            if frame.isVisible && frame.layout == .board {
                Color.clear.frame(height: activeHeight)
            }
        }
        .frame(minHeight: 0, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if showsBoard {
                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        if isExpanded {
                            Divider()
                        } else {
                            TabBoardResizeHandle(
                                height: openHeight,
                                availableHeight: windowHeight,
                                onCommit: frame.commitHeight,
                                onCollapse: { frame.setCollapsed(true) })
                                .zIndex(1)
                        }
                        TabBoardView(model: model, isExpanded: isExpanded)
                    }
                    .frame(height: isExpanded ? windowHeight : openHeight, alignment: .top)
                    .opacity(isBoardCollapsed ? 0 : 1)
                    .allowsHitTesting(!isBoardCollapsed)
                    .accessibilityHidden(isBoardCollapsed)

                    CollapsedTabBoardView(model: model, onExpand: { frame.setCollapsed(false) })
                        .frame(height: collapsedHeight)
                        .opacity(isBoardCollapsed ? 1 : 0)
                        .allowsHitTesting(isBoardCollapsed)
                        .accessibilityHidden(!isBoardCollapsed)
                }
                .frame(height: overlayHeight, alignment: .top)
                .clipped()
                .background(TabBoardPalette.canvas)
                .acceptsClicksWhileWindowInactive()
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { height in
            if height > 0 {
                availableHeight = height
            }
        })
    }

}

private extension View {
    @ViewBuilder
    func acceptsClicksWhileWindowInactive() -> some View {
        if #available(macOS 15.0, *) {
            allowsWindowActivationEvents(true)
        } else {
            self
        }
    }
}

/// Adds board items to the View menu and the tab navigation shortcuts.
@MainActor
final class TabBoardMenu: NSObject, NSMenuItemValidation {
    private static let shared = TabBoardMenu()
    private static var installed = false
    private static var keyMonitor: Any?
    private static var preferencesObserver: AnyCancellable?

    private static let upArrowKeyCode: UInt16 = 126
    private static let downArrowKeyCode: UInt16 = 125
    private static let leftArrowKeyCode: UInt16 = 123
    private static let rightArrowKeyCode: UInt16 = 124

    static func install() {
        guard !installed,
              let viewMenu = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == "View" })?.submenu else { return }
        installed = true

        let collapse = NSMenuItem(title: "Collapse Tab Board", action: #selector(toggleCollapsed(_:)), keyEquivalent: "b")
        collapse.target = shared

        let toggle = NSMenuItem(title: "Hide Tab Board", action: #selector(toggleVisible(_:)), keyEquivalent: "")
        toggle.target = shared

        let group = NSMenuItem(title: "Group Tabs by Project", action: #selector(toggleGrouping(_:)), keyEquivalent: "")
        group.target = shared

        let previousStatus = navigationItem("Previous Status", #selector(previousStatus(_:)),
                                            arrow: NSLeftArrowFunctionKey, modifiers: statusNavigationModifiers)
        let nextStatus = navigationItem("Next Status", #selector(nextStatus(_:)),
                                        arrow: NSRightArrowFunctionKey, modifiers: statusNavigationModifiers)
        let items = [
            layoutMenuItem(),
            collapse,
            toggle,
            group,
            navigationItem("Previous Tab", #selector(previousTab(_:)), arrow: NSUpArrowFunctionKey),
            navigationItem("Next Tab", #selector(nextTab(_:)), arrow: NSDownArrowFunctionKey),
            previousStatus,
            nextStatus,
            navigationItem("Previous Unread Tab", #selector(previousUnreadTab(_:)),
                           arrow: NSUpArrowFunctionKey, modifiers: [.option, .shift]),
            navigationItem("Next Unread Tab", #selector(nextUnreadTab(_:)),
                           arrow: NSDownArrowFunctionKey, modifiers: [.option, .shift]),
            testNotificationItem(),
            NSMenuItem.separator(),
        ]
        for (index, item) in items.enumerated() {
            viewMenu.insertItem(item, at: index)
        }

        preferencesObserver = NotificationCenter.default.publisher(for: .tabBoardPreferencesDidChange)
            .sink { _ in
                previousStatus.keyEquivalentModifierMask = statusNavigationModifiers
                nextStatus.keyEquivalentModifierMask = statusNavigationModifiers
            }
        installKeyMonitor()
    }

    private static func layoutMenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "Tab Layout", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: parent.title)
        for layout in TerminalTabLayout.allCases {
            let key = layout == .board ? "B" : "S"
            let item = NSMenuItem(title: layout.title, action: #selector(selectLayout(_:)), keyEquivalent: key)
            item.target = shared
            item.representedObject = layout.rawValue
            menu.addItem(item)
        }
        parent.submenu = menu
        return parent
    }

    /// The menu items show the shortcuts, but the terminal consumes arrow keys before
    /// the menu sees them, so a local monitor handles the keys first.
    private static func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let direction: Int
            let betweenColumns: Bool
            switch event.keyCode {
            case upArrowKeyCode: (direction, betweenColumns) = (-1, false)
            case downArrowKeyCode: (direction, betweenColumns) = (1, false)
            case leftArrowKeyCode: (direction, betweenColumns) = (-1, true)
            case rightArrowKeyCode: (direction, betweenColumns) = (1, true)
            default: return event
            }

            guard let model = keyModel else { return event }
            let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
            switch flags {
            case [.option] where !betweenColumns:
                model.navigate(direction, betweenColumns: false)
            case statusNavigationModifiers where betweenColumns && TabBoardModel.isVisible && (!TabBoardModel.isCollapsed || TabBoardModel.isExpanded):
                model.navigate(direction, betweenColumns: true)
            case [.option, .shift] where !betweenColumns:
                model.selectAdjacent(direction, unreadOnly: true)
            default: return event
            }

            return nil
        }
    }

    private static var keyModel: TabBoardModel? {
        (NSApp.keyWindow?.windowController as? TerminalController)?.tabBoard
    }

    private static var statusNavigationModifiers: NSEvent.ModifierFlags {
        TabBoardModel.layout == .sidebar ? [.command, .option, .shift] : .option
    }

    private static func navigationItem(_ title: String, _ action: Selector, arrow: Int,
                                       modifiers: NSEvent.ModifierFlags = .option) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: String(Character(UnicodeScalar(arrow)!)))
        item.keyEquivalentModifierMask = modifiers
        item.target = shared
        return item
    }

    private static func testNotificationItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: "Send Test Agent Notification (in 5s)",
            action: #selector(sendTestNotification(_:)),
            keyEquivalent: "")
        item.target = shared
        return item
    }

    @objc private func sendTestNotification(_ sender: Any?) {
        TabBoardStore.shared.sendTestNotification()
    }

    @objc private func previousTab(_ sender: Any?) {
        Self.keyModel?.navigate(-1, betweenColumns: false)
    }

    @objc private func nextTab(_ sender: Any?) {
        Self.keyModel?.navigate(1, betweenColumns: false)
    }

    @objc private func previousStatus(_ sender: Any?) {
        Self.keyModel?.navigate(-1, betweenColumns: true)
    }

    @objc private func nextStatus(_ sender: Any?) {
        Self.keyModel?.navigate(1, betweenColumns: true)
    }

    @objc private func previousUnreadTab(_ sender: Any?) {
        Self.keyModel?.selectAdjacent(-1, unreadOnly: true)
    }

    @objc private func nextUnreadTab(_ sender: Any?) {
        Self.keyModel?.selectAdjacent(1, unreadOnly: true)
    }

    @objc private func toggleCollapsed(_ sender: Any?) {
        if !TabBoardModel.isVisible {
            TabBoardModel.isVisible = true
            TabBoardModel.isCollapsed = false
            return
        }
        if TabBoardModel.isCollapsed {
            TabBoardModel.isCollapsed = false
        } else {
            TabBoardModel.isExpanded = false
            TabBoardModel.isCollapsed = true
        }
    }

    @objc private func toggleVisible(_ sender: Any?) {
        TabBoardModel.isVisible.toggle()
        if !TabBoardModel.isVisible { TabBoardModel.isExpanded = false }
    }

    @objc private func selectLayout(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let layout = TerminalTabLayout(rawValue: raw) else { return }
        TabBoardModel.selectLayout(layout)
    }

    @objc private func toggleGrouping(_ sender: Any?) {
        TabBoardModel.groupsByProject.toggle()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleCollapsed(_:)):
            let isCollapsedOrHidden = !TabBoardModel.isVisible || (TabBoardModel.isCollapsed && !TabBoardModel.isExpanded)
            let action = isCollapsedOrHidden ? "Expand" : "Collapse"
            menuItem.title = "\(action) \(TabBoardModel.layout.title)"
        case #selector(toggleVisible(_:)):
            let action = TabBoardModel.isVisible ? "Hide" : "Show"
            menuItem.title = "\(action) \(TabBoardModel.layout.title)"
        case #selector(selectLayout(_:)):
            let layout = (menuItem.representedObject as? String).flatMap(TerminalTabLayout.init(rawValue:))
            menuItem.state = layout == TabBoardModel.layout ? .on : .off
        case #selector(toggleGrouping(_:)):
            menuItem.state = TabBoardModel.groupsByProject ? .on : .off
        case #selector(previousStatus(_:)), #selector(nextStatus(_:)):
            return TabBoardModel.isVisible && (!TabBoardModel.isCollapsed || TabBoardModel.isExpanded) && Self.keyModel != nil
        default:
            break
        }
        return true
    }
}
