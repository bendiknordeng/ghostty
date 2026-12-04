import Combine
import SwiftUI

@MainActor
final class TabSidebarModel: ObservableObject {
    private static let groupedKey = "TabSidebarGrouped"
    private static let widthKey = "TabSidebarWidth"
    private static let collapsedKey = "TabSidebarCollapsed"

    static let widthRange: ClosedRange<CGFloat> = 200...480

    /// Whether tabs are grouped into a project and issue tree.
    static var isGrouped: Bool {
        get { UserDefaults.standard.object(forKey: groupedKey) as? Bool ?? true }
        set { TabBoardModel.setPreference(newValue, forKey: groupedKey) }
    }

    static var width: CGFloat {
        get {
            let stored = UserDefaults.standard.object(forKey: widthKey) as? Double ?? 260
            return min(max(CGFloat(stored), widthRange.lowerBound), widthRange.upperBound)
        }
        set { TabBoardModel.setPreference(Double(newValue), forKey: widthKey) }
    }

    /// The collapsed tree nodes (projects and issues). Shared by all windows so that
    /// switching tabs keeps the tree as it was.
    static var collapsed: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: collapsedKey) ?? []) }
        set { TabBoardModel.setPreference(Array(newValue).sorted(), forKey: collapsedKey) }
    }

    @Published private(set) var isGrouped = TabSidebarModel.isGrouped
    @Published private(set) var collapsed = TabSidebarModel.collapsed
    @Published var query = ""

    struct DragState: Equatable {
        let id: ObjectIdentifier
        let frames: [ObjectIdentifier: CGRect]
        var insertBefore: ObjectIdentifier?
    }

    @Published private(set) var drag: DragState?
    var cardFrames: [ObjectIdentifier: CGRect] = [:]

    let frame = TabSidebarFrame()
    private weak var tabModel: TabBoardModel?
    private var cancellables: Set<AnyCancellable> = []

    init(tabModel: TabBoardModel) {
        self.tabModel = tabModel

        tabModel.$tabs.combineLatest(tabModel.$selectedID)
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .tabBoardPreferencesDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.frame.sync()
                if self.isGrouped != Self.isGrouped { self.isGrouped = Self.isGrouped }
                if self.collapsed != Self.collapsed { self.collapsed = Self.collapsed }
            }
            .store(in: &cancellables)
    }

    private var tabs: [TabInfo] { tabModel?.tabs ?? [] }
    var selectedID: ObjectIdentifier? { tabModel?.selectedID }

    var navigationTabs: [TabInfo] {
        guard Self.isGrouped else { return tabs }
        return Self.sections(of: tabs).flatMap { $0.groups.flatMap(\.tabs) }
    }

    func select(_ id: ObjectIdentifier) { tabModel?.select(id) }
    func close(_ id: ObjectIdentifier) { tabModel?.close(id) }
    func newTab() { tabModel?.newTab() }
    func setUnread(_ id: ObjectIdentifier, _ unread: Bool) { tabModel?.setUnread(id, unread) }
    func openIssue(_ tab: TabInfo) { tabModel?.openIssue(tab) }
    func shortcut(for id: ObjectIdentifier) -> String? { tabModel?.shortcuts[id] }

    func toggleGrouping() { Self.isGrouped.toggle() }

    // MARK: Sections

    var filteredTabs: [TabInfo] {
        previewTabs.filter { $0.matches(query) }
    }

    /// The tab order, with the dragged tab already moved to where it would land.
    private var previewTabs: [TabInfo] {
        guard let drag, let moving = tabs.first(where: { $0.id == drag.id }) else { return tabs }
        var rest = tabs.filter { $0.id != drag.id }
        let index = drag.insertBefore.flatMap { before in rest.firstIndex { $0.id == before } } ?? rest.count
        rest.insert(moving, at: index)
        return rest
    }

    // MARK: Dragging

    /// The tab that currently follows the given one in the native order, or nil if it is last.
    private func nextTabID(after id: ObjectIdentifier) -> ObjectIdentifier? {
        guard let index = tabs.firstIndex(where: { $0.id == id }), index + 1 < tabs.count else { return nil }
        return tabs[index + 1].id
    }

    /// Updates the preview while a card is dragged. `y` is in the list's coordinate
    /// space; anywhere below the last card means the end of the list.
    func dragChanged(_ id: ObjectIdentifier, y: CGFloat) {
        if drag?.id != id {
            drag = DragState(
                id: id,
                frames: cardFrames.filter { $0.key != id },
                insertBefore: nextTabID(after: id))
        }

        guard var state = drag else { return }
        let before = state.frames
            .sorted { $0.value.minY < $1.value.minY }
            .first { $0.value.midY > y }?
            .key

        guard before != state.insertBefore else { return }
        state.insertBefore = before
        withAnimation(.easeInOut(duration: 0.15)) {
            drag = state
        }
    }

    func dragEnded() {
        guard let state = drag else { return }
        drag = nil

        guard state.insertBefore != nextTabID(after: state.id) else { return }
        if let before = state.insertBefore {
            tabModel?.move(state.id, to: before, after: false)
        } else if let last = tabs.last(where: { $0.id != state.id }) {
            tabModel?.move(state.id, to: last.id, after: true)
        }
    }

    /// Tabs grouped by Linear project and then by Linear issue. Issues without a project
    /// share a "No project" section, and tabs without an issue come last on their own.
    var sections: [TabSidebarSection] {
        Self.sections(of: filteredTabs)
    }

    private static func sections(of tabs: [TabInfo]) -> [TabSidebarSection] {
        var sections: [TabSidebarSection] = []
        for tab in tabs {
            let kind = TabSidebarSection.Kind(tab)
            let index = sections.firstIndex { $0.id == kind.id } ?? {
                sections.append(TabSidebarSection(kind: kind, groups: []))
                return sections.count - 1
            }()
            sections[index].insert(tab)
        }

        return sections.enumerated()
            .sorted { ($0.element.kind.order, $0.offset) < ($1.element.kind.order, $1.offset) }
            .map(\.element)
    }

    func isCollapsed(_ id: String) -> Bool {
        collapsed.contains(id)
    }

    func toggleCollapsed(_ id: String) {
        var next = Self.collapsed
        if next.contains(id) {
            next.remove(id)
        } else {
            next.insert(id)
        }
        Self.collapsed = next
    }

    /// Every collapsible node currently in the tree.
    private var treeNodeIDs: Set<String> {
        Set(sections.flatMap { section in
            [section.id] + section.groups.filter { $0.issueKey != nil }.map(\.id)
        })
    }

    /// True when at least one visible node is expanded, so the toolbar offers to collapse.
    var canCollapseAll: Bool {
        !treeNodeIDs.isSubset(of: collapsed)
    }

    func toggleCollapseAll() {
        let nodes = treeNodeIDs
        if canCollapseAll {
            Self.collapsed = Self.collapsed.union(nodes)
        } else {
            Self.collapsed = Self.collapsed.subtracting(nodes)
        }
    }
}

@MainActor
final class TabSidebarFrame: ObservableObject {
    @Published private(set) var width: CGFloat = TabSidebarModel.width
    @Published var isResizing = false

    func sync() {
        if width != TabSidebarModel.width {
            width = TabSidebarModel.width
        }
    }

    /// Updates the width while dragging without persisting it.
    func setLiveWidth(_ proposed: CGFloat) {
        let clamped = min(max(proposed, TabSidebarModel.widthRange.lowerBound),
                          TabSidebarModel.widthRange.upperBound).rounded()
        if clamped != width {
            width = clamped
        }
    }

    /// Persists the current width once the drag ends so every window picks it up.
    func commitWidth() {
        TabSidebarModel.width = width
    }
}

/// A section of the grouped sidebar.
struct TabSidebarSection: Identifiable {
    /// Tabs that share a Linear issue, or a single tab without one.
    struct Group: Identifiable {
        let id: String
        let issueKey: String?
        let issue: LinearIssue?
        var tabs: [TabInfo]

        /// The issue title from Linear, or from a tab titled after the issue while Linear
        /// is unreachable or not configured.
        var title: String? {
            issue?.title ?? tabs.lazy.compactMap(\.titleAfterIssueKey).first
        }
    }

    /// What a section collects: one Linear project, issues without a project, or tabs
    /// without an issue.
    enum Kind {
        case project(LinearIssue.Project)
        case noProject
        case noIssue

        init(_ tab: TabInfo) {
            if let project = tab.issue?.project {
                self = .project(project)
            } else if tab.issueKey != nil {
                self = .noProject
            } else {
                self = .noIssue
            }
        }

        var id: String {
            switch self {
            case .project(let project): "project:\(project.id)"
            case .noProject: "no-project"
            case .noIssue: "no-issue"
            }
        }

        var title: String {
            switch self {
            case .project(let project): project.name
            case .noProject: "No project"
            case .noIssue: "Other tabs"
            }
        }

        /// Projects keep their tab order, followed by issues without a project and then
        /// tabs without an issue.
        var order: Int {
            switch self {
            case .project: 0
            case .noProject: 1
            case .noIssue: 2
            }
        }
    }

    let kind: Kind
    var groups: [Group]

    var id: String { kind.id }
    var tabCount: Int { groups.reduce(0) { $0 + $1.tabs.count } }

    mutating func insert(_ tab: TabInfo) {
        guard let key = tab.issueKey else {
            groups.append(Group(id: "tab:\(tab.id.hashValue)", issueKey: nil, issue: nil, tabs: [tab]))
            return
        }

        if let index = groups.firstIndex(where: { $0.issueKey == key }) {
            groups[index].tabs.append(tab)
        } else {
            groups.append(Group(id: "\(id)|issue:\(key)", issueKey: key, issue: tab.issue, tabs: [tab]))
        }
    }
}
