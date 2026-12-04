import SwiftUI

private let claudeColor = Color(red: 0.85, green: 0.47, blue: 0.34)

enum TabBoardPalette {
    static let canvas = adaptive(light: 0xEFF2F5, dark: 0x15191F)
    static let lane = adaptive(light: 0xE5EAF0, dark: 0x1B2028)
    static let otherTabsLane = adaptive(light: 0xE9EAEC, dark: 0x22262B)
    static let card = adaptive(light: 0xFFFFFF, dark: 0x252C36)
    static let hovered = adaptive(light: 0xF7FBFD, dark: 0x2B3541)
    static let selected = adaptive(light: 0xEDF9F5, dark: 0x243731)
    static let accent = adaptive(light: 0x1D7764, dark: 0x9AF2D3)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: Double((hex >> 16) & 0xFF) / 255,
                green: Double((hex >> 8) & 0xFF) / 255,
                blue: Double(hex & 0xFF) / 255,
                alpha: 1)
        })
    }
}

struct TabBoardView: View {
    @ObservedObject var model: TabBoardModel
    let isExpanded: Bool

    var body: some View {
        let availableColumns = model.availableColumns
        let columns = model.visibleColumns(in: availableColumns)
        let configurableColumns = availableColumns.filter { $0.id.visibilityKey != nil }
        VStack(spacing: 0) {
            toolbar(columns: configurableColumns)

            if let error = model.moveError {
                HStack {
                    Label(error, systemImage: "exclamationmark.circle")
                    Spacer()
                    Button("Dismiss") { model.moveError = nil }
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }

            if columns.isEmpty {
                if model.tabs.contains(where: \.isAwaitingBoardColumn) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Finding tab status")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text(model.query.isEmpty ? "No tabs" : "No matching tabs")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                board(columns)
            }
        }
    }

    private func toolbar(columns: [TabBoardColumn]) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.split.3x1")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TabBoardPalette.accent)
                    .frame(width: 27, height: 25)
                    .background(TabBoardPalette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityHidden(true)

                Text("Tab Board")
                    .font(.system(size: 14, weight: .semibold))
                    .tracking(-0.2)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .accessibilityHidden(true)

                TextField("Search tabs…", text: $model.query)
                    .textFieldStyle(.plain)

                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .backport.pointerStyle(.link)
                    .accessibilityLabel("Clear Search")
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 8)
            .frame(height: 26)
            .frame(maxWidth: 210)
            .background(TabBoardPalette.lane, in: RoundedRectangle(cornerRadius: 7))

            if !columns.isEmpty {
                columnsMenu(columns)
            }

            boardButton("Group by Project", icon: "folder", isSelected: model.groupsByProject, action: model.toggleProjectGrouping)

            if isExpanded {
                boardButton("Return to Terminal", icon: "arrow.down.right.and.arrow.up.left", action: model.toggleExpanded)
            } else {
                boardButton("Expand Board", icon: "arrow.up.left.and.arrow.down.right", action: model.toggleExpanded)
            }

            boardButton("New Tab", icon: "plus", action: model.newTab)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func columnsMenu(_ columns: [TabBoardColumn]) -> some View {
        Menu {
            Section("Show When Empty") {
                ForEach(columns) { column in
                    Toggle(column.id.title, isOn: Binding(
                        get: { model.showsEmptyColumn(column.id) },
                        set: { model.setShowsEmptyColumn($0, for: column.id) }))
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .backport.pointerStyle(.link)
        .help("Columns")
        .accessibilityLabel("Columns")
    }

    private func boardButton(
        _ label: String, icon: String, isSelected: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
                .background(TabBoardPalette.accent.opacity(isSelected ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.borderless)
        .backport.pointerStyle(.link)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func board(_ columns: [TabBoardColumn]) -> some View {
        let selectedColumn = columns.first { column in column.tabs.contains { $0.id == model.selectedID } }?.id
        let shortcuts = model.shortcuts

        return GeometryReader { geometry in
            let padding: CGFloat = 14
            let spacing: CGFloat = 10
            let availableWidth = geometry.size.width - 2 * padding - CGFloat(columns.count - 1) * spacing
            let columnWidth = max(244, availableWidth / CGFloat(columns.count))

            ScrollViewReader { scroll in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: spacing) {
                        ForEach(columns) { column in
                            TabBoardColumnView(
                                model: model,
                                column: column,
                                width: columnWidth,
                                shortcuts: shortcuts)
                                .id(column.id)
                        }
                    }
                    .padding(.horizontal, padding)
                    .padding(.bottom, 10)
                    .frame(minHeight: geometry.size.height)
                }
                .onAppear {
                    if let selectedColumn { scroll.scrollTo(selectedColumn) }
                }
                .onChange(of: selectedColumn) { selected in
                    if let selected { scroll.scrollTo(selected) }
                }
            }
        }
    }
}

private struct TabBoardColumnView: View {
    @ObservedObject var model: TabBoardModel
    let column: TabBoardColumn
    let width: CGFloat
    let shortcuts: [ObjectIdentifier: String]

    @State private var isDropTarget = false
    @State private var isHovering = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                LinearStatusIcon(column: column)
                    .accessibilityHidden(true)

                Text(column.id.title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .help(column.id.title)

                Spacer(minLength: 0)

                if !column.tabs.isEmpty {
                    Text(column.tabs.count, format: .number)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 10)
            .frame(height: 32)

            ScrollViewReader { scroll in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(column.sections(groupedByProject: model.groupsByProject)) { section in
                            if let title = section.title {
                                HStack(spacing: 4) {
                                    Image(systemName: "folder")
                                        .foregroundStyle(Color(linearHex: section.project?.color) ?? .secondary)
                                    Text(title)
                                        .lineLimit(1)
                                }
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.horizontal, 4)
                                .padding(.top, 3)
                            }

                            ForEach(section.tabs) { tab in
                                TabBoardCard(model: model, tab: tab, shortcut: shortcuts[tab.id])
                                    .onDrag { model.dragProvider(for: tab) }
                                    .onDrop(of: [TabBoardModel.dragType], isTargeted: nil) { providers in
                                        model.drop(providers, into: column.id, before: tab.id)
                                    }
                                    .id(tab.id)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                    .background(TabBoardScroller(showsThumb: isHovering))
                }
                .onAppear { scrollToSelection(using: scroll) }
                .onChange(of: model.selectedID) { _ in scrollToSelection(using: scroll) }
            }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(
            column.id == .otherTabs ? TabBoardPalette.otherTabsLane : TabBoardPalette.lane,
            in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            if isDropTarget && model.canDrop(on: column.id) {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(TabBoardPalette.accent, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onDrop(of: [TabBoardModel.dragType], isTargeted: $isDropTarget) { providers in
            model.drop(providers, into: column.id, before: nil)
        }
    }

    private func scrollToSelection(using scroll: ScrollViewProxy) {
        if let selected = model.selectedID, column.tabs.contains(where: { $0.id == selected }) {
            scroll.scrollTo(selected)
        }
    }
}

private struct LinearStatusIcon: View {
    let column: TabBoardColumn

    var body: some View {
        Group {
            switch column.id {
            case .otherTabs:
                symbol("terminal")
            case .unknownStatus:
                symbol("questionmark.circle")
            case .status(let type, _):
                switch type {
                case "triage":
                    markedCircle("arrow.left.arrow.right")
                case "backlog":
                    Circle().strokeBorder(style: StrokeStyle(lineWidth: 1.65, lineCap: .round, dash: [0.6, 2.45]))
                case "started":
                    progressRing
                case "completed":
                    markedCircle("checkmark")
                case "canceled":
                    markedCircle("xmark")
                case "duplicate":
                    markedCircle("square.on.square")
                default:
                    Circle().strokeBorder(lineWidth: 1.65)
                }
            }
        }
        .foregroundStyle(column.color)
        .frame(width: 13, height: 13)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .semibold))
    }

    private func markedCircle(_ name: String) -> some View {
        Circle().fill(column.color)
            .overlay {
                Image(systemName: name)
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(TabBoardPalette.lane)
            }
    }

    private var progressRing: some View {
        Circle()
            .strokeBorder(lineWidth: 1.65)
            .overlay {
                GeometryReader { geometry in
                    let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    Path { path in
                        path.move(to: center)
                        path.addArc(center: center, radius: 3.65, startAngle: .degrees(-90),
                                    endAngle: .degrees(-90 + 360 * column.progress), clockwise: false)
                        path.closeSubpath()
                    }
                    .fill()
                }
            }
    }
}

private struct TabBoardCard: View {
    @ObservedObject var model: TabBoardModel
    let tab: TabInfo
    let shortcut: String?

    @State private var isHovering = false
    @State private var isIssueIDHovering = false

    private var isSelected: Bool { model.selectedID == tab.id }
    private var title: String { tab.issue?.title ?? tab.titleAfterIssueKey ?? tab.title }

    private var backgroundColor: Color {
        if isSelected { return TabBoardPalette.selected }
        return isHovering ? TabBoardPalette.hovered : TabBoardPalette.card
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12)

        VStack(alignment: .leading, spacing: 4) {
            header

            Button {
                model.select(tab.id)
            } label: {
                titleText
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .backport.pointerStyle(.link)
            .accessibilityLabel("Select tab: \(title)")

            details
                .contentShape(Rectangle())
                .onTapGesture { model.select(tab.id) }

            footer
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(tooltip)
        .background(backgroundColor, in: shape)
        .overlay {
            shape.strokeBorder(isSelected ? TabBoardPalette.accent.opacity(0.90) : Color.primary.opacity(0.09))
                .allowsHitTesting(false)
        }
        .overlay(alignment: .topTrailing) {
            if isHovering {
                Button {
                    model.close(tab.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 20, height: 18)
                }
                .buttonStyle(.borderless)
                .backport.pointerStyle(.link)
                .help("Close Tab")
                .accessibilityLabel("Close Tab")
                .padding(.top, 6)
                .padding(.trailing, 5)
            }
        }
        .onHover { isHovering = $0 }
        .contextMenu {
            if tab.linearURL != nil {
                Button("Open in Linear") { model.openIssue(tab) }
            }
            if let pull = tab.pullRequest {
                Button("Open PR \(pull.reference)") { NSWorkspace.shared.open(pull.url) }
                if let check = pull.failedChecks.first, let url = check.url, url.scheme == "https" {
                    Button("Open Failed Check") { NSWorkspace.shared.open(url) }
                }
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
    private var footer: some View {
        let diff = tab.diff.flatMap { $0.added == 0 && $0.removed == 0 ? nil : $0 }
        let sharesPullRow = tab.pullRequest != nil && tab.localURLs.isEmpty
        let localRowDiff = sharesPullRow ? nil : diff
        if tab.pullRequest != nil || tab.deployment != nil || !tab.localURLs.isEmpty || diff != nil {
            Divider().padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 5) {
                if let pull = tab.pullRequest {
                    TabPullRequestLabel(pull: pull, diff: sharesPullRow ? diff : nil)
                }

                if let deployment = tab.deployment {
                    TabWebDeploymentLabel(deployment: deployment)
                }

                if !tab.localURLs.isEmpty || localRowDiff != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if !tab.localURLs.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(tab.localURLs, id: \.self) { url in
                                    let address = url.absoluteString.replacingOccurrences(of: "http://", with: "")
                                    TabBoardFooterLink(
                                        title: address, systemImage: "globe", destination: url,
                                        accessibilityTitle: "Open \(address) in browser"
                                    )
                                    .help(url.absoluteString)
                                }
                            }
                            .font(.system(size: 11))
                        }

                        Spacer(minLength: 0)

                        if let localRowDiff {
                            TabDiffLabel(diff: localRowDiff)
                                .fixedSize()
                        }
                    }
                }
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let terminalTitle {
                Text(terminalTitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if let location {
                Text(location)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }

            gitMetadata
            agentMetadata

            if tab.isMovingIssue {
                HStack(spacing: 5) {
                    TabStatusSpinner()
                    Text("Updating Linear…")
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 5) {
            TabAvatar(agent: tab.agent)
                .accessibilityHidden(true)

            if let issueKey = tab.issueKey, let url = tab.linearURL {
                Link(destination: url) {
                    Text(issueKey)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isIssueIDHovering ? TabBoardPalette.accent : Color.secondary)
                        .underline(isIssueIDHovering)
                        .lineLimit(1)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .backport.pointerStyle(.link)
                .onHover { isIssueIDHovering = $0 }
                .help("Open \(issueKey) in Linear")
                .accessibilityLabel("Open \(issueKey) in Linear")
            } else if let caption = tab.agent?.name {
                Text(caption)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            TabUnreadDot(isUnread: tab.needsAttention)

            Spacer(minLength: 0)

            if let shortcut, !isHovering {
                Text(shortcut)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private var titleText: some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var terminalTitle: String? {
        guard tab.issue != nil,
              let name = tab.titleAfterIssueKey ?? withoutIssueKey(tab.title),
              name.caseInsensitiveCompare(title) != .orderedSame else { return nil }
        return name
    }

    private var location: String? {
        guard let pwd = tab.displayPwd, let key = tab.issueKey else { return tab.displayPwd }
        let parts = pwd.split(separator: "/")
        guard let index = parts.firstIndex(where: { LinearClient.identifier(in: [String($0)]) == key }) else { return pwd }
        let relativePath = parts.dropFirst(index + 1).joined(separator: "/")
        return relativePath.isEmpty ? nil : relativePath
    }

    private func withoutIssueKey(_ value: String?) -> String? {
        guard let value, let key = tab.issueKey else { return value }
        return LinearClient.identifier(in: [value]) == key ? nil : value
    }

    private var tooltip: String {
        [title, tab.issue?.status.name, tab.issue?.project?.name, tab.agent?.name, tab.pwd, tab.branch]
            .compactMap { $0 }
            .joined(separator: "\n")
    }

    @ViewBuilder
    private var gitMetadata: some View {
        let worktree = withoutIssueKey(tab.worktree)
        let branch = withoutIssueKey(tab.branch)

        if worktree != nil || branch != nil {
            HStack(spacing: 5) {
                if let worktree {
                    Label(worktree, systemImage: "square.on.square")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help("Worktree \(worktree)")
                }
                if let branch, branch != worktree {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(-1)
                        .help("Branch \(branch)")
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var agentMetadata: some View {
        if let agent = tab.agent {
            HStack(spacing: 5) {
                if tab.isWorking {
                    TabStatusSpinner()
                    Text("Working")
                } else {
                    Text(tab.needsAttention ? "\(agent.name) · ready for you" : "\(agent.name) · idle")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
    }
}

private struct TabStatusSpinner: View {
    var body: some View {
        ProgressView()
            .controlSize(.mini)
            .scaleEffect(0.75)
            .frame(width: 11, height: 11)
            .accessibilityHidden(true)
    }
}

private struct TabBoardFooterLink: View {
    let title: String
    let systemImage: String
    let destination: URL
    let accessibilityTitle: String
    @State private var isHovering = false

    var body: some View {
        Link(destination: destination) {
            Label {
                Text(title)
                    .monospacedDigit()
                    .lineLimit(1)
                    .underline(isHovering)
            } icon: {
                Image(systemName: systemImage)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isHovering ? TabBoardPalette.accent : Color.primary)
        .backport.pointerStyle(.link)
        .onHover { isHovering = $0 }
        .accessibilityLabel(accessibilityTitle)
    }
}

struct TabPullRequestLabel: View {
    let pull: PullRequestStatus
    var diff: GitDiffSummary?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                pullStatus.fixedSize()
                reviewerLabel.fixedSize()
                Spacer(minLength: 0)
                checks.fixedSize()
                diffLabel
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    pullStatus
                    Spacer(minLength: 0)
                    checks.fixedSize()
                }

                if !pull.reviewers.isEmpty || diff != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        reviewerLabel
                        Spacer(minLength: 0)
                        diffLabel
                    }
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .help(tooltip)
    }

    private var pullStatus: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            TabBoardFooterLink(
                title: pull.reference, systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                destination: pull.url, accessibilityTitle: "Open PR \(pull.reference) on GitHub"
            )
            .fixedSize()

            Text(pull.reviewLabel)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var reviewerLabel: some View {
        if !pull.reviewers.isEmpty {
            let reviewers = pull.reviewers.joined(separator: ", ")
            Label(reviewers, systemImage: "person")
                .lineLimit(1)
                .accessibilityLabel("Requested reviewers: \(reviewers)")
        }
    }

    @ViewBuilder
    private var diffLabel: some View {
        if let diff {
            TabDiffLabel(diff: diff)
                .fixedSize()
        }
    }

    @ViewBuilder
    private var checks: some View {
        if pull.failedLint {
            Text("Lint failed")
                .foregroundStyle(.red)
        } else if !pull.failedChecks.isEmpty {
            Text("Checks failed")
                .foregroundStyle(.red)
        } else if pull.checksPending {
            HStack(spacing: 4) {
                TabStatusSpinner()
                Text("Checks running")
            }
        }
    }

    private var tooltip: String {
        var details = ["PR \(pull.reference) · \(pull.reviewLabel)"]
        if !pull.reviewers.isEmpty {
            details.append("Requested reviewers: \(pull.reviewers.joined(separator: ", "))")
        }
        return (details + pull.failedChecks.map(\.title)).joined(separator: "\n")
    }
}

struct TabWebDeploymentLabel: View {
    let deployment: WebDeployment

    var body: some View {
        Group {
            switch deployment.state {
            case .queued:
                Label("Web deploy queued", systemImage: "clock")
            case .deploying(let start):
                HStack(spacing: 4) {
                    TabStatusSpinner()
                    Text("Deploying Web")
                    Spacer(minLength: 0)
                    Text(timerInterval: min(start, .now)...Date.distantFuture, countsDown: false)
                        .monospacedDigit()
                        .fixedSize()
                }
            case .deployed(let at):
                HStack(spacing: 4) {
                    Label("Web deployed", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                    Spacer(minLength: 0)
                    Text(at, style: .time)
                        .monospacedDigit()
                }
                .help(at.formatted(date: .abbreviated, time: .shortened))
            case .failed:
                Label("Web deploy failed", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
}

struct TabDiffLabel: View {
    let diff: GitDiffSummary

    var body: some View {
        HStack(spacing: 4) {
            Text("+\(diff.added)")
                .foregroundStyle(Color.green)
            Text("−\(diff.removed)")
                .foregroundStyle(Color.red)
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .help("\(diff.added) lines added, \(diff.removed) removed compared with the default branch")
    }
}

struct TabUnreadDot: View {
    let isUnread: Bool

    var body: some View {
        Circle()
            .fill(TabBoardPalette.accent)
            .frame(width: 7, height: 7)
            .opacity(isUnread ? 1 : 0)
            .frame(width: 8, height: 18)
            .animation(.easeOut(duration: 0.2), value: isUnread)
            .accessibilityLabel(isUnread ? "Unread" : "")
    }
}

struct TabAvatar: View {
    let agent: TabAgent?

    var body: some View {
        ZStack {
            Circle()
                .fill(fill)

            icon
        }
        .frame(width: 18, height: 18)
    }

    @ViewBuilder
    private var icon: some View {
        switch agent {
        case .claude:
            logo("ClaudeLogo", size: 11)
        case .codex:
            logo("CodexLogo", size: 11)
        case nil:
            Image(systemName: "terminal")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }

    private func logo(_ name: String, size: CGFloat) -> some View {
        Image(name)
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(.white)
    }

    private var fill: Color {
        switch agent {
        case .claude: claudeColor
        case .codex: Color.black
        case nil: Color.primary.opacity(0.08)
        }
    }
}

struct TabWorkingDot: View {
    @State private var isDim = false

    var body: some View {
        Circle()
            .fill(claudeColor)
            .frame(width: 6, height: 6)
            .opacity(isDim ? 0.35 : 1)
            .animation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true), value: isDim)
            .onAppear { isDim = true }
    }
}

struct TabBoardResizeHandle: View {
    let height: CGFloat
    let availableHeight: CGFloat
    let onCommit: (CGFloat) -> Void

    @GestureState private var dragTranslation: CGFloat?
    @State private var isHovering = false

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(height: 1)
            .frame(height: 10, alignment: .top)
            .overlay {
                Capsule()
                    .fill(isHovering ? TabBoardPalette.accent : Color.primary.opacity(0.25))
                    .frame(width: 32, height: 2)
                    .opacity(dragTranslation == nil ? 1 : 0)
            }
            .overlay(alignment: .top) {
                if let dragTranslation {
                    Rectangle()
                        .fill(TabBoardPalette.accent)
                        .frame(height: 1)
                        .overlay {
                            Capsule()
                                .fill(TabBoardPalette.accent)
                                .frame(width: 32, height: 2)
                        }
                        .offset(y: height - proposedHeight(for: dragTranslation))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
                updateCursor()
            }
            .onChange(of: dragTranslation != nil) { _ in updateCursor() }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($dragTranslation) { value, translation, _ in
                        translation = value.translation.height
                    }
                    .onEnded { value in
                        let finalHeight = proposedHeight(for: value.translation.height)
                        if finalHeight != height { onCommit(finalHeight) }
                    })
            .accessibilityHidden(true)
    }

    private func proposedHeight(for translation: CGFloat) -> CGFloat {
        let minimum = min(TabBoardModel.minimumHeight, availableHeight)
        return min(max((height - translation).rounded(), minimum), availableHeight)
    }

    private func updateCursor() {
        if isHovering || dragTranslation != nil {
            NSCursor.resizeUpDown.set()
        } else {
            NSCursor.arrow.set()
        }
    }
}
