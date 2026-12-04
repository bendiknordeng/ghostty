import SwiftUI

/// Horizontal space each tree level is indented by.
private let treeIndent: CGFloat = 16

struct TabSidebarView: View {
    @ObservedObject var model: TabSidebarModel

    /// The coordinate space cards report their frames in and drags are measured in.
    static let listSpace = "TabSidebarList"

    var body: some View {
        VStack(spacing: 0) {
            TabSidebarHeader(model: model)

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if model.isGrouped {
                        ForEach(model.sections) { section in
                            TabSidebarSectionView(model: model, section: section)
                        }
                    } else {
                        ForEach(model.filteredTabs) { tab in
                            TabCard(model: model, tab: tab)
                        }
                    }

                    if model.filteredTabs.isEmpty {
                        Text(model.query.isEmpty ? "No tabs" : "No matching tabs")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .coordinateSpace(name: Self.listSpace)
                .onPreferenceChange(TabCardFramesKey.self) { model.cardFrames = $0 }
            }
        }
        .background(.regularMaterial)
    }
}

private struct TabSidebarHeader: View {
    @ObservedObject var model: TabSidebarModel

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                TextField("Search tabs…", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))

                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .backport.pointerStyle(.link)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))

            if model.isGrouped {
                TabSidebarIconButton(
                    systemImage: model.canCollapseAll ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
                    help: model.canCollapseAll ? "Collapse All" : "Expand All",
                    action: model.toggleCollapseAll)
            }

            TabSidebarIconButton(
                systemImage: model.isGrouped ? "list.bullet.indent" : "list.bullet",
                help: model.isGrouped ? "Show as List" : "Group by Project and Issue",
                action: model.toggleGrouping)

            TabSidebarIconButton(systemImage: "plus", help: "New Tab", action: model.newTab)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }
}

private struct TabSidebarIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(isHovering ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .backport.pointerStyle(.link)
        .foregroundStyle(.secondary)
        .help(help)
        .onHover { isHovering = $0 }
    }
}

// MARK: Tree

/// A collapsible tree node: a header row with a chevron and its children indented
/// below it.
private struct TreeNode<Label: View, Children: View>: View {
    @ObservedObject var model: TabSidebarModel
    let id: String
    let label: Label
    let children: Children

    @State private var isHovering = false

    private var isExpanded: Bool { !model.isCollapsed(id) }

    init(
        model: TabSidebarModel,
        id: String,
        @ViewBuilder label: () -> Label,
        @ViewBuilder children: () -> Children
    ) {
        self.model = model
        self.id = id
        self.label = label()
        self.children = children()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                model.toggleCollapsed(id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12, height: 12)

                    label
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(isHovering ? 0.05 : 0)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    children
                }
                .padding(.leading, treeIndent)
            }
        }
    }
}

private struct TabSidebarSectionView: View {
    @ObservedObject var model: TabSidebarModel
    let section: TabSidebarSection

    var body: some View {
        TreeNode(model: model, id: section.id) {
            TabSidebarSectionIcon(kind: section.kind)

            Text(section.kind.title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)

            Spacer(minLength: 4)

            TreeCount(count: section.tabCount)
        } children: {
            ForEach(section.groups) { group in
                if group.issueKey != nil {
                    TabSidebarIssueNode(model: model, group: group)
                } else {
                    ForEach(group.tabs) { tab in
                        TabCard(model: model, tab: tab)
                    }
                }
            }
        }
    }
}

private struct TabSidebarSectionIcon: View {
    let kind: TabSidebarSection.Kind

    var body: some View {
        switch kind {
        case .project(let project):
            RoundedRectangle(cornerRadius: 3)
                .fill(Color(linearHex: project.color) ?? .secondary)
                .frame(width: 10, height: 10)
        case .noProject:
            symbol("square.dashed")
        case .noIssue:
            symbol("terminal")
        }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(width: 10, height: 10)
    }
}

private struct TabSidebarIssueNode: View {
    @ObservedObject var model: TabSidebarModel
    let group: TabSidebarSection.Group

    var body: some View {
        TreeNode(model: model, id: group.id) {
            Circle()
                .strokeBorder(Color(linearHex: group.issue?.status.color) ?? .secondary, lineWidth: 1.5)
                .frame(width: 10, height: 10)

            Text(group.issueKey ?? "")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize()

            if let title = group.title {
                Text(title)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            if group.tabs.count > 1 {
                TreeCount(count: group.tabs.count)
            }
        } children: {
            ForEach(group.tabs) { tab in
                TabCard(model: model, tab: tab, showsIssue: false)
            }
        }
        .help(group.issue.map { "\($0.identifier) · \($0.status.name)\n\($0.title)" } ?? (group.issueKey ?? ""))
    }
}

private struct TreeCount: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(.tertiary)
    }
}

// MARK: Card

private struct TabCard: View {
    @ObservedObject var model: TabSidebarModel
    let tab: TabInfo
    var showsIssue: Bool = true

    @State private var isHovering = false

    private var isSelected: Bool { model.selectedID == tab.id }

    /// Under its issue group a worktree named after the issue repeats the group header.
    private var visibleWorktree: String? {
        guard let worktree = tab.worktree else { return nil }
        if !showsIssue, let key = tab.issueKey, worktree.uppercased().contains(key) {
            return nil
        }
        return worktree
    }

    /// Under its issue group the issue key is already shown, so drop it from the title
    /// (`edda work` names sessions "PRO-1234 Title").
    private var displayTitle: String {
        guard !showsIssue, let rest = tab.titleAfterIssueKey else { return tab.title }
        return rest
    }
    private var isDragged: Bool { model.drag?.id == tab.id }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            TabUnreadDot(isUnread: tab.needsAttention)
                .frame(height: 26)

            TabAvatar(agent: tab.agent)
                .scaleEffect(26.0 / 18.0)
                .frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(displayTitle)
                        .font(.system(size: 12, weight: tab.needsAttention ? .bold : .medium, design: .monospaced))
                        .foregroundStyle(tab.needsAttention || isSelected ? Color.primary : Color.primary.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    trailingAccessory
                }

                if let pwd = tab.displayPwd {
                    Text(pwd)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                metadataRow
                agentStatus

                if let pull = tab.pullRequest {
                    TabPullRequestLabel(pull: pull)
                }
                if let deployment = tab.deployment {
                    TabWebDeploymentLabel(deployment: deployment)
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.leading, 4)
        .padding(.trailing, 10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(backgroundOpacity)))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(isSelected ? 0.18 : 0.06), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: TabCardFramesKey.self,
                    value: [tab.id: geometry.frame(in: .named(TabSidebarView.listSpace))])
            }
        }
        .shadow(color: .black.opacity(isDragged ? 0.35 : 0), radius: 8, y: 3)
        .scaleEffect(isDragged ? 1.02 : 1)
        .zIndex(isDragged ? 1 : 0)
        .onTapGesture { model.select(tab.id) }
        .onHover { isHovering = $0 }
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named(TabSidebarView.listSpace))
                .onChanged { model.dragChanged(tab.id, y: $0.location.y) }
                .onEnded { _ in model.dragEnded() })
        .contextMenu {
            if tab.issue?.url != nil {
                Button("Open \(tab.issueKey ?? "Issue") in Linear") { model.openIssue(tab) }
            }
            if let pull = tab.pullRequest {
                Button("Open PR \(pull.reference)") { NSWorkspace.shared.open(pull.url) }
            }
            if let url = tab.deployment?.url {
                Button("Open Web Release in Depot") { NSWorkspace.shared.open(url) }
            }
            if let pwd = tab.pwd {
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(pwd, forType: .string)
                }
            }
            Button(tab.needsAttention ? "Mark as Read" : "Mark as Unread") {
                model.setUnread(tab.id, !tab.needsAttention)
            }
            Divider()
            Button("Close Tab") { model.close(tab.id) }
        }
    }

    @ViewBuilder
    private var trailingAccessory: some View {
        if isHovering {
            Button {
                model.close(tab.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .backport.pointerStyle(.link)
            .foregroundStyle(.secondary)
            .help("Close Tab")
        } else if let shortcut = model.shortcut(for: tab.id) {
            Text(shortcut)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var metadataRow: some View {
        let issueKey = showsIssue ? tab.issueKey : nil
        if tab.branch != nil || issueKey != nil || visibleWorktree != nil || tab.diff != nil {
            HStack(spacing: 6) {
                if let worktree = visibleWorktree {
                    HStack(spacing: 3) {
                        Image(systemName: "square.on.square")
                            .font(.system(size: 9))
                        Text(worktree)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .help("Worktree \(tab.pwd ?? worktree)")
                }

                // In a worktree named after its branch the branch adds nothing.
                if let branch = tab.branch, branch != tab.worktree {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 9))
                        Text(branch)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .layoutPriority(-1)
                }

                if let issueKey {
                    Text(issueKey)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill((Color(linearHex: tab.issue?.status.color) ?? .secondary).opacity(0.2)))
                        .help(tab.issue.map { "\($0.title)\n\($0.status.name)" } ?? issueKey)
                }

                Spacer(minLength: 4)

                if let diff = tab.diff, diff.added > 0 || diff.removed > 0 {
                    TabDiffLabel(diff: diff)
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var agentStatus: some View {
        if let agent = tab.agent {
            HStack(spacing: 5) {
                if tab.isWorking {
                    TabWorkingDot()
                    Text("Working")
                        .foregroundStyle(.secondary)
                } else if tab.needsAttention {
                    Text("\(agent.name) · ready for you")
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(agent.name) · idle")
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.system(size: 11))
        }
    }

    private var backgroundOpacity: Double {
        if isSelected { return 0.11 }
        if isHovering { return 0.07 }
        return 0.035
    }

}

/// Frames of the visible tab cards in the list's coordinate space, used for dragging.
private struct TabCardFramesKey: PreferenceKey {
    static var defaultValue: [ObjectIdentifier: CGRect] = [:]

    static func reduce(value: inout [ObjectIdentifier: CGRect], nextValue: () -> [ObjectIdentifier: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

// MARK: Resize

/// The grab area along the sidebar's trailing edge. It sits inside the sidebar because
/// the terminal view next to it receives all mouse events over its own frame. The drag
/// is measured in global coordinates because the handle moves with the width, and the
/// width is only persisted when the drag ends.
struct TabSidebarResizeHandle: View {
    @ObservedObject var frame: TabSidebarFrame
    @State private var startWidth: CGFloat?

    static let hitWidth: CGFloat = 10

    var body: some View {
        Color.clear
            .frame(width: Self.hitWidth)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.set()
                } else if startWidth == nil {
                    NSCursor.arrow.set()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = startWidth ?? frame.width
                        if startWidth == nil {
                            startWidth = start
                            frame.isResizing = true
                        }
                        frame.setLiveWidth(start + value.translation.width)
                        NSCursor.resizeLeftRight.set()
                    }
                    .onEnded { _ in
                        startWidth = nil
                        frame.isResizing = false
                        frame.commitWidth()
                    })
    }
}

/// The 1pt line between the sidebar and the terminal, highlighted while resizing.
struct TabSidebarDivider: View {
    @ObservedObject var frame: TabSidebarFrame

    var body: some View {
        Rectangle()
            .fill(frame.isResizing ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.08))
            .frame(width: 1)
    }
}
