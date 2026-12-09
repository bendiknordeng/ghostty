import SwiftUI

private let claudeColor = Color(red: 0.85, green: 0.47, blue: 0.34)
private let antigravityColor = Color(red: 0.10, green: 0.11, blue: 0.14)
private let agentHubColor = Color(red: 0.05, green: 0.05, blue: 0.06)

enum TabBoardPalette {
    static let canvas = adaptive(light: 0xEFF2F5, dark: 0x15191F)
    static let lane = adaptive(light: 0xE5EAF0, dark: 0x1B2028)
    static let otherTabsLane = adaptive(light: 0xE9EAEC, dark: 0x22262B)
    static let card = adaptive(light: 0xF5F7FA, dark: 0x20252C)
    static let hovered = adaptive(light: 0xFFFFFF, dark: 0x292F37)
    static let selected = adaptive(light: 0xE0E4EA, dark: 0x3A3F46)
    static let selectedBorder = adaptive(light: 0x5C646E, dark: 0x999EA5)
    static let pressed = adaptive(light: 0xD2D8E0, dark: 0x494D54)
    static let unread = adaptive(light: 0xDEEDFC, dark: 0x213B53)
    static let unreadIndicator = adaptive(light: 0x2F6296, dark: 0xA3CDFA)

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
    var isSidebar = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSidebarHovering = false
    @State private var dragRegions: [TabBoardColumn.Kind: TabBoardDragRegion] = [:]
    @State private var drag: TabBoardDrag?
    @State private var pressedTabID: ObjectIdentifier?
    @GestureState private var isTrackingDrag = false
    @Namespace private var cardGeometry

    var body: some View {
        let availableColumns = model.availableColumns
        let columns = model.visibleColumns(in: availableColumns, includeEmpty: !isSidebar)
        let configurableColumns = isSidebar ? [] : availableColumns.filter { $0.id.visibilityKey != nil }
        VStack(spacing: 0) {
            toolbar(columns: configurableColumns)

            if let error = model.moveError {
                HStack {
                    Label(error, systemImage: "exclamationmark.circle")
                        .fixedSize(horizontal: false, vertical: true)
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
                reorderableColumns(columns)
            }
        }
        .tint(Color.primary)
    }

    private func reorderableColumns(_ columns: [TabBoardColumn]) -> some View {
        GeometryReader { geometry in
            let viewport = CGRect(origin: .zero, size: geometry.size)
            Group {
                if isSidebar {
                    sidebar(columns)
                } else {
                    board(columns)
                }
            }
            .coordinateSpace(name: TabBoardDragSpace.columns)
            .onPreferenceChange(TabBoardDragRegionsKey.self) { dragRegions = $0 }
            .background {
                TabBoardMousePress { point in
                    pressedTabID = point.flatMap { dragStarting(at: $0)?.tabID }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                pressedTabID = nil
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named(TabBoardDragSpace.columns))
                    .updating($isTrackingDrag) { _, tracking, _ in tracking = true }
                    .onChanged { updateDrag($0, in: columns, viewport: viewport) }
                    .onEnded { finishDrag($0, in: columns, viewport: viewport) }
            )
            .onChange(of: isTrackingDrag) { tracking in
                if !tracking, drag?.isCommitting == false {
                    withAnimation(dragAnimation) { drag = nil }
                }
            }
        }
    }

    private var dragAnimation: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.18)
    }

    private var heldTabID: ObjectIdentifier? {
        guard let drag else { return pressedTabID }
        return drag.isCommitting ? nil : drag.tabID
    }

    private func updateDrag(_ value: DragGesture.Value, in columns: [TabBoardColumn], viewport: CGRect) {
        guard drag?.isCommitting != true else { return }
        guard var next = drag ?? dragStarting(at: value.startLocation),
              let tab = model.tabs.first(where: { $0.id == next.tabID }) else { return }

        if let column = dragDestination(for: tab, at: value.location, from: next, in: columns, viewport: viewport),
           let region = dragRegions[column.id] {
            if next.preview?.column != column.id {
                next.reference = region
            }
            let scrollDelta = (region.contentTop ?? 0) - (next.reference.contentTop ?? 0)
            var frames = next.reference.cards
            for (id, frame) in region.cards where frames[id] == nil {
                frames[id] = frame.offsetBy(dx: 0, dy: -scrollDelta)
            }
            let isBelowColumn = region.bounds.map { value.location.y >= min($0.maxY, viewport.maxY) } ?? false
            let y = isBelowColumn ? CGFloat.infinity : value.location.y - scrollDelta
            next.preview = TabBoardDragPreview(
                column: column.id, tab: tab, source: next.source, sourceHeight: next.sourceHeight,
                placement: model.dropPlacement(for: tab, in: column, at: y, frames: frames))
        } else {
            next.preview = nil
        }

        if drag == nil || drag?.preview != next.preview {
            withAnimation(dragAnimation) { drag = next }
        }
    }

    private func dragDestination(for tab: TabInfo, at location: CGPoint, from drag: TabBoardDrag,
                                 in columns: [TabBoardColumn], viewport: CGRect) -> TabBoardColumn? {
        if viewport.contains(location),
           let hit = columns.first(where: { dragRegions[$0.id]?.bounds?.contains(location) == true }),
           model.canDrop(tab, on: hit.id) {
            return hit
        }

        let previous = drag.preview?.column ?? drag.source
        guard let bounds = dragRegions[previous]?.bounds,
              (bounds.minX...bounds.maxX).contains(location.x),
              (viewport.minX...viewport.maxX).contains(location.x),
              location.y >= min(bounds.maxY, viewport.maxY),
              let column = columns.first(where: { $0.id == previous }), model.canDrop(tab, on: column.id) else {
            return nil
        }
        return column
    }

    private func dragStarting(at location: CGPoint) -> TabBoardDrag? {
        guard let (column, region) = dragRegions.first(where: { $0.value.bounds?.contains(location) == true }),
              let id = region.cards.first(where: { $0.value.contains(location) })?.key else { return nil }
        return TabBoardDrag(tabID: id, source: column, sourceHeight: region.bounds?.height)
    }

    private func finishDrag(_ value: DragGesture.Value, in columns: [TabBoardColumn], viewport: CGRect) {
        updateDrag(value, in: columns, viewport: viewport)
        guard var drop = drag, !drop.isCommitting, let preview = drop.preview else {
            if drag?.isCommitting == false {
                withAnimation(dragAnimation) { drag = nil }
            }
            return
        }
        drop.isCommitting = true
        drag = drop
        Task { @MainActor in
            await model.drop(drop.tabID, into: preview.column, placement: preview.placement)
            if drag?.id == drop.id {
                withAnimation(dragAnimation) { drag = nil }
            }
        }
    }

    @ViewBuilder
    private func toolbar(columns: [TabBoardColumn]) -> some View {
        if isSidebar {
            VStack(spacing: 7) {
                HStack(spacing: 4) {
                    toolbarTitle
                    Spacer(minLength: 0)
                    toolbarActions(columns: columns)
                }
                searchField
            }
            .padding(.leading, 10)
            .padding(.trailing, TabSidebarResizeHandle.hitWidth)
            .padding(.vertical, 8)
        } else {
            HStack(spacing: 8) {
                toolbarTitle
                Spacer(minLength: 4)
                searchField.frame(maxWidth: 210)
                toolbarActions(columns: columns)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private var toolbarTitle: some View {
        HStack(spacing: isSidebar ? 5 : 8) {
            Image(systemName: isSidebar ? "sidebar.left" : "rectangle.split.3x1")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 27, height: 25)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)

            ViewThatFits(in: .horizontal) {
                Text(isSidebar ? "Sidebar Tabs" : "Tab Board")
                if isSidebar { Text("Tabs") }
            }
            .font(.system(size: 14, weight: .semibold))
            .tracking(-0.2)
            .lineLimit(1)
        }
    }

    private var searchField: some View {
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
        .background(TabBoardPalette.lane, in: RoundedRectangle(cornerRadius: 7))
    }

    private func toolbarActions(columns: [TabBoardColumn]) -> some View {
        HStack(spacing: isSidebar ? 2 : 8) {
            if !columns.isEmpty {
                columnsMenu(columns)
            }

            boardButton("Group by Project", icon: "folder", isSelected: model.groupsByProject, action: model.toggleProjectGrouping)

            if !isExpanded {
                let collapseLabel = isSidebar ? "Collapse Sidebar Tabs (⌘B)" : "Collapse Tab Board (⌘B)"
                let collapseIcon = isSidebar ? "chevron.left" : "chevron.down"
                boardButton(collapseLabel, icon: collapseIcon, action: model.toggleCollapsed)
            }

            if isExpanded {
                boardButton("Return to Terminal", icon: "arrow.down.right.and.arrow.up.left", action: model.toggleExpanded)
            } else {
                boardButton("Expand Board", icon: "arrow.up.left.and.arrow.down.right", action: model.toggleExpanded)
            }

            boardButton("New Tab", icon: "plus", action: model.newTab)
        }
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
                .frame(width: isSidebar ? 22 : 24, height: 24)
                .background(Color.primary.opacity(isSelected ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 5))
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
                                shortcuts: shortcuts,
                                preview: drag?.preview,
                                heldTabID: heldTabID,
                                cardGeometry: cardGeometry)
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

    private func sidebar(_ columns: [TabBoardColumn]) -> some View {
        let shortcuts = model.shortcuts
        let selectedColumn = columns.first { $0.tabs.contains { $0.id == model.selectedID } }?.id

        return ScrollViewReader { scroll in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(columns) { column in
                        TabBoardColumnView(
                            model: model, column: column, width: nil, shortcuts: shortcuts,
                            preview: drag?.preview, heldTabID: heldTabID, cardGeometry: cardGeometry)
                            .id(column.id)
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, TabSidebarResizeHandle.hitWidth - 6)
                .padding(.bottom, 10)
                .background(TabBoardScroller(showsThumb: isSidebarHovering))
            }
            .onHover { isSidebarHovering = $0 }
            .onAppear { scrollToSidebarSelection(using: scroll, column: selectedColumn) }
            .onChange(of: model.selectedID) { _ in scrollToSidebarSelection(using: scroll, column: selectedColumn) }
            .onChange(of: selectedColumn) { column in scrollToSidebarSelection(using: scroll, column: column) }
        }
    }

    private func scrollToSidebarSelection(using scroll: ScrollViewProxy, column: TabBoardColumn.Kind?) {
        if let column, model.isSidebarColumnCollapsed(column) {
            scroll.scrollTo(column)
        } else if let selected = model.selectedID {
            scroll.scrollTo(selected)
        }
    }
}

private struct TabBoardColumnView: View {
    @ObservedObject var model: TabBoardModel
    let column: TabBoardColumn
    let width: CGFloat?
    let shortcuts: [ObjectIdentifier: String]
    let preview: TabBoardDragPreview?
    let heldTabID: ObjectIdentifier?
    let cardGeometry: Namespace.ID

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    private var isCollapsed: Bool {
        width == nil && model.isSidebarColumnCollapsed(column.id) && preview?.column != column.id
    }

    private var displayedTabs: [TabInfo] {
        guard let preview else { return column.tabs }
        var tabs = column.tabs.filter { $0.id != preview.tab.id }
        if preview.column == column.id {
            let placement = preview.placement
            let index = placement.flatMap { position in
                tabs.firstIndex(where: { $0.id == position.target }).map { position.after ? $0 + 1 : $0 }
            } ?? tabs.endIndex
            tabs.insert(preview.tab, at: index)
        }
        return tabs
    }

    private var minimumHeight: CGFloat? {
        guard width == nil, let preview, preview.source == column.id, preview.column != column.id else { return nil }
        return preview.sourceHeight
    }

    var body: some View {
        VStack(spacing: 0) {
            if width == nil {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        model.toggleSidebarColumn(column.id)
                    }
                } label: {
                    heading
                }
                .buttonStyle(.plain)
                .backport.pointerStyle(.link)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLabel(column.id.title)
                .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")

                if !isCollapsed { cards }
            } else {
                heading.accessibilityAddTraits(.isHeader)
                ScrollViewReader { scroll in
                    ScrollView(.vertical) {
                        cards.background(TabBoardScroller(showsThumb: isHovering))
                    }
                    .onAppear { scrollToSelection(using: scroll) }
                    .onChange(of: model.selectedID) { _ in scrollToSelection(using: scroll) }
                }
            }
        }
        .frame(width: width)
        .frame(minHeight: minimumHeight, maxHeight: width == nil ? nil : .infinity, alignment: .top)
        .background(
            column.id == .otherTabs ? TabBoardPalette.otherTabsLane : TabBoardPalette.lane,
            in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: TabBoardDragRegionsKey.self, value: [
                    column.id: TabBoardDragRegion(bounds: geometry.frame(in: .named(TabBoardDragSpace.columns)))
                ])
            }
        }
        .onHover { isHovering = $0 }
    }

    private var heading: some View {
        HStack(spacing: 6) {
            if width == nil {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 10)
                    .accessibilityHidden(true)
            }

            LinearStatusIcon(column: column)
                .accessibilityHidden(true)

            Text(column.id.title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .help(column.id.title)

            Spacer(minLength: 0)

            if !displayedTabs.isEmpty {
                Text(displayedTabs.count, format: .number)
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .contentShape(Rectangle())
    }

    private var cards: some View {
        LazyVStack(alignment: .leading, spacing: 7) {
            ForEach(column.sections(groupedByProject: model.groupsByProject, displaying: displayedTabs)) { section in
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
                    TabBoardCard(model: model, tab: tab, shortcut: shortcuts[tab.id], isHeld: heldTabID == tab.id)
                        .backport.pointerStyle(.link)
                        .background {
                            GeometryReader { geometry in
                                Color.clear.preference(key: TabBoardDragRegionsKey.self, value: [
                                    column.id: TabBoardDragRegion(cards: [
                                        tab.id: geometry.frame(in: .named(TabBoardDragSpace.columns))
                                    ])
                                ])
                            }
                        }
                        .matchedGeometryEffect(id: tab.id, in: cardGeometry)
                        .transition(.identity)
                        .id(tab.id)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 6)
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: TabBoardDragRegionsKey.self, value: [
                    column.id: TabBoardDragRegion(contentTop: geometry.frame(in: .named(TabBoardDragSpace.columns)).minY)
                ])
            }
        }
    }

    private func scrollToSelection(using scroll: ScrollViewProxy) {
        if let selected = model.selectedID, column.tabs.contains(where: { $0.id == selected }) {
            scroll.scrollTo(selected)
        }
    }
}

private struct TabBoardMousePress: NSViewRepresentable {
    let onPress: (CGPoint?) -> Void

    func makeNSView(context: Context) -> Monitor { Monitor() }

    func updateNSView(_ view: Monitor, context: Context) {
        view.onPress = onPress
    }

    final class Monitor: NSView {
        var onPress: (CGPoint?) -> Void = { _ in }
        private var monitor: Any?
        private var isPressed = false

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            releasePress()
            guard window != nil else { return }

            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                self?.handle(event)
                return event
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        private func handle(_ event: NSEvent) {
            releasePress()
            guard event.type == .leftMouseDown, event.window === window, !event.modifierFlags.contains(.control) else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return }
            isPressed = true
            onPress(point)
        }

        private func releasePress() {
            guard isPressed else { return }
            isPressed = false
            onPress(nil)
        }
    }
}

private enum TabBoardDragSpace {
    case columns
}

private struct TabBoardDragRegion: Equatable {
    var bounds: CGRect?
    var contentTop: CGFloat?
    var cards: [ObjectIdentifier: CGRect] = [:]
}

private struct TabBoardDragRegionsKey: PreferenceKey {
    static let defaultValue: [TabBoardColumn.Kind: TabBoardDragRegion] = [:]

    static func reduce(value: inout [TabBoardColumn.Kind: TabBoardDragRegion],
                       nextValue: () -> [TabBoardColumn.Kind: TabBoardDragRegion]) {
        for (id, next) in nextValue() {
            var region = value[id] ?? TabBoardDragRegion()
            region.bounds = next.bounds ?? region.bounds
            region.contentTop = next.contentTop ?? region.contentTop
            region.cards.merge(next.cards, uniquingKeysWith: { _, last in last })
            value[id] = region
        }
    }
}

private struct TabBoardDrag {
    let id = UUID()
    let tabID: ObjectIdentifier
    let source: TabBoardColumn.Kind
    let sourceHeight: CGFloat?
    var preview: TabBoardDragPreview?
    var reference = TabBoardDragRegion()
    var isCommitting = false
}

private struct TabBoardDragPreview: Equatable {
    let column: TabBoardColumn.Kind
    let tab: TabInfo
    let source: TabBoardColumn.Kind
    let sourceHeight: CGFloat?
    let placement: TabDropPlacement?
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
    let isHeld: Bool

    @State private var isHovering = false
    @State private var isIssueIDHovering = false

    private var isSelected: Bool { model.selectedID == tab.id }
    private var title: String { tab.issue?.title ?? tab.titleAfterIssueKey ?? tab.title }

    private var backgroundColor: Color {
        if isHeld { return TabBoardPalette.pressed }
        if tab.needsAttention { return TabBoardPalette.unread }
        if isSelected { return TabBoardPalette.selected }
        return isHovering ? TabBoardPalette.hovered : TabBoardPalette.card
    }

    private var borderColor: Color {
        isSelected ? TabBoardPalette.selectedBorder : Color.primary.opacity(0.07)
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
            footer
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(tab.needsAttention ? "Unread" : "")
        .help(tooltip)
        .background(backgroundColor, in: shape)
        .onTapGesture { model.select(tab.id) }
        .overlay {
            if !isHeld && (isSelected || !tab.needsAttention) {
                shape.strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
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
        .onHover { hovering in
            isHovering = hovering
            if #unavailable(macOS 15) {
                let cursor = hovering ? NSCursor.pointingHand : .arrow
                cursor.set()
            }
        }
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
            if let tmux = tab.tmux {
                if let hubURL = tmux.hubURL {
                    Button("Open Agent Hub") { NSWorkspace.shared.open(hubURL) }
                }
                Button("Detach tmux (\(tmux.sessionName))") {
                    TmuxSessions.shared.detach(clientName: tmux.clientName)
                }
                Button("Copy tmux Session") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tmux.sessionName, forType: .string)
                }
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
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            localLinks.fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 0)
                            if let localRowDiff {
                                TabDiffLabel(diff: localRowDiff).fixedSize()
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            localLinks
                            if let localRowDiff {
                                TabDiffLabel(diff: localRowDiff)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                        }
                    }
                }
            }
        }
    }

    private var localLinks: some View {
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
        HStack(spacing: 4) {
            TabAvatar(agent: tab.agent, isAgentHub: tab.isAgentHubMenu, isTmux: tab.tmux != nil)
                .accessibilityHidden(true)

            if let issueKey = tab.issueKey, let url = tab.linearURL {
                Link(destination: url) {
                    Text(issueKey)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isIssueIDHovering ? Color.primary : Color.secondary)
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
                .layoutPriority(1)
            } else if let caption = headerCaption {
                Text(caption)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if tab.isWorking, tab.agent != nil {
                HStack(spacing: 3) {
                    TabStatusSpinner()
                    Text("Working")
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            }

            if tab.needsAttention || (shortcut != nil && !isHovering) {
                Spacer(minLength: 0)
            }

            if tab.needsAttention {
                Circle()
                    .fill(TabBoardPalette.unreadIndicator)
                    .frame(width: 7, height: 7)
                    .padding(.trailing, isHovering ? 15 : 0)
                    .accessibilityHidden(true)
            }

            if let shortcut, !isHovering {
                ViewThatFits(in: .horizontal) {
                    Text(shortcut)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Color.clear.frame(width: 0, height: 0)
                }
                .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleText: some View {
        Text(title)
            .font(.system(size: 13, weight: tab.needsAttention ? .bold : .semibold))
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

    private var headerCaption: String? {
        if let name = tab.agent?.name { return name }
        if tab.isAgentHubMenu { return "Agent Hub" }
        if tab.tmux != nil { return "tmux" }
        return nil
    }

    private var tooltip: String {
        let tmuxDescription: String?
        if let tmux = tab.tmux {
            tmuxDescription = tmux.isAgentHub ? "Agent Hub · tmux \(tmux.sessionName)" : "tmux \(tmux.sessionName)"
        } else {
            tmuxDescription = nil
        }
        return [title, tab.issue?.status.name, tab.issue?.project?.name, tab.agent?.name, tmuxDescription, tab.pwd, tab.branch]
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
        let modelLabel = tab.modelLabel.flatMap { $0.isEmpty ? nil : $0 }

        if tab.tmux != nil || modelLabel != nil {
            HStack(alignment: .center, spacing: 6) {
                if let tmux = tab.tmux {
                    TabTmuxBadge(tmux: tmux)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if let modelLabel {
                    Text(modelLabel)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if !tab.subagents.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(tab.subagents) { sub in
                    HStack(alignment: .top, spacing: 5) {
                        if let agent = sub.agent {
                            TabAvatar(agent: agent, size: 12)
                                .overlay(alignment: .bottomTrailing) {
                                    if sub.isActive {
                                        Circle().fill(Color.green).frame(width: 4, height: 4).offset(x: 1, y: 1)
                                    }
                                }
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                        } else {
                            Circle()
                                .fill(sub.isActive ? Color.green : Color.secondary.opacity(0.45))
                                .frame(width: 5, height: 5)
                                .padding(.top, 4)
                                .accessibilityHidden(true)
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text(sub.title)
                                .font(.system(size: 10.5, weight: sub.isActive ? .medium : .regular))
                                .foregroundStyle(sub.isActive ? .primary : .secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if let subModel = sub.modelLabel, !subModel.isEmpty {
                                Text(subModel)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                    }
                }
            }
            .padding(.leading, 4)
            .padding(.top, 2)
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
        .foregroundStyle(Color.primary)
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
                    pullStatus.fixedSize()
                    Spacer(minLength: 0)
                    checks.fixedSize()
                }
                reviewDetails
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    pullLink
                    Spacer(minLength: 0)
                    checks.fixedSize()
                }

                Text(pull.statusLabel).lineLimit(1)
                reviewDetails
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .help(tooltip)
    }

    private var pullStatus: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            pullLink
            Text(pull.statusLabel)
                .lineLimit(1)
        }
    }

    private var pullLink: some View {
        TabBoardFooterLink(
            title: pull.reference, systemImage: "point.topleft.down.to.point.bottomright.curvepath",
            destination: pull.url, accessibilityTitle: "Open PR \(pull.reference) on GitHub"
        )
        .fixedSize()
    }

    @ViewBuilder
    private var reviewDetails: some View {
        if !pull.reviewers.isEmpty || diff != nil {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                reviewerLabel
                Spacer(minLength: 0)
                diffLabel
            }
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
        var details = ["PR \(pull.reference) · \(pull.statusLabel)"]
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

struct TabTmuxBadge: View {
    let tmux: TabTmuxInfo

    var body: some View {
        HStack(spacing: 4) {
            if tmux.isAgentHub {
                Image("AgentHubLogo")
                    .resizable()
                    .renderingMode(.template)
                    .scaledToFit()
                    .frame(width: 10, height: 10)
            } else {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 9, weight: .semibold))
            }

            Text(tmux.sessionName)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.07), in: Capsule())
        .help(tmux.isAgentHub ? "Agent Hub · tmux session \(tmux.sessionName)" : "tmux session \(tmux.sessionName)")
    }
}

struct TabAvatar: View {
    let agent: TabAgent?
    var isAgentHub = false
    var isTmux = false
    var size: CGFloat = 18

    var body: some View {
        ZStack {
            Circle()
                .fill(fill)

            icon
                .scaleEffect(size / 18)
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private var icon: some View {
        switch agent {
        case .claude:
            logo("ClaudeLogo", size: 11)
        case .codex:
            logo("CodexLogo", size: 11)
        case .antigravity:
            Image("AntigravityLogo")
                .resizable()
                .renderingMode(.original)
                .scaledToFit()
                .frame(width: 12, height: 12)
        case nil:
            if isAgentHub {
                logo("AgentHubLogo", size: 11)
            } else {
                Image(systemName: isTmux ? "rectangle.split.2x1" : "terminal")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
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
        case .antigravity: antigravityColor
        case nil: isAgentHub ? agentHubColor : Color.primary.opacity(0.08)
        }
    }
}

struct TabBoardResizeHandle: View {
    let height: CGFloat
    let availableHeight: CGFloat
    let onCommit: (CGFloat) -> Void
    let onCollapse: () -> Void

    @GestureState private var dragTranslation: CGFloat?
    @State private var isHovering = false

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(height: 1)
            .frame(height: 22, alignment: .top)
            .overlay {
                Capsule()
                    .fill(Color.primary.opacity(isHovering ? 0.65 : 0.25))
                    .frame(width: 32, height: 2)
                    .opacity(dragTranslation == nil ? 1 : 0)
            }
            .overlay(alignment: .top) {
                if let dragTranslation {
                    let targetHeight = previewHeight(for: dragTranslation)
                    Rectangle()
                        .fill(Color.primary.opacity(0.45))
                        .frame(height: 1)
                        .overlay {
                            Capsule()
                                .fill(Color.primary.opacity(0.75))
                                .frame(width: 32, height: 2)
                        }
                        .offset(y: height - targetHeight)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
                updateCursor()
            }
            .onChange(of: dragTranslation != nil) { _ in updateCursor() }
            .onTapGesture(count: 2) {
                onCollapse()
            }
            .onDisappear {
                if isHovering || dragTranslation != nil {
                    NSCursor.arrow.set()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($dragTranslation) { value, translation, _ in
                        translation = value.translation.height
                    }
                    .onEnded { value in
                        if shouldCollapse(for: value.translation.height) {
                            onCollapse()
                            return
                        }
                        let finalHeight = proposedHeight(for: value.translation.height)
                        if finalHeight != height { onCommit(finalHeight) }
                    })
            .accessibilityHidden(true)
    }

    private func shouldCollapse(for translation: CGFloat) -> Bool {
        (height - translation) < TabBoardModel.collapseHeightThreshold
    }

    private func previewHeight(for translation: CGFloat) -> CGFloat {
        if shouldCollapse(for: translation) {
            return min(TabBoardModel.collapsedHeight, availableHeight)
        }
        return proposedHeight(for: translation)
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

struct CollapsedTabBoardView: View {
    @ObservedObject var model: TabBoardModel
    let onExpand: () -> Void
    @State private var isHovering = false

    private var unreadCount: Int {
        model.tabs.filter(\.needsAttention).count
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(height: 1)

            HStack(spacing: 8) {
                Button(action: onExpand) {
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.split.3x1")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 20)
                            .background(Color.primary.opacity(isHovering ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 5))
                            .accessibilityHidden(true)

                        Text("Tab Board")
                            .font(.system(size: 12, weight: .semibold))
                            .tracking(-0.1)

                        Text("\(model.tabs.count)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.07), in: Capsule())

                        if unreadCount > 0 {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(TabBoardPalette.unreadIndicator)
                                    .frame(width: 6, height: 6)
                                Text("\(unreadCount)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(TabBoardPalette.unreadIndicator)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(TabBoardPalette.unread, in: Capsule())
                        }

                        Spacer(minLength: 4)

                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .backport.pointerStyle(.link)
                .onHover { isHovering = $0 }
                .help("Expand Tab Board (⌘B)")
                .accessibilityLabel("Expand Tab Board")

                collapsedActionButton("Expand Board", icon: "arrow.up.left.and.arrow.down.right", action: model.toggleExpanded)
                collapsedActionButton("New Tab", icon: "plus", action: model.newTab)
            }
            .padding(.horizontal, 14)
            .frame(maxHeight: .infinity)
        }
        .tint(Color.primary)
    }

    private func collapsedActionButton(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.borderless)
        .backport.pointerStyle(.link)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct CollapsedTabSidebarView: View {
    @ObservedObject var model: TabBoardModel
    let onExpand: () -> Void
    @State private var isHovering = false

    private var unreadCount: Int {
        model.tabs.filter(\.needsAttention).count
    }

    private var countTooltip: String {
        if unreadCount > 0 {
            return "\(model.tabs.count) tabs · \(unreadCount) unread"
        }
        return "\(model.tabs.count) tabs"
    }

    var body: some View {
        VStack(spacing: 8) {
            Button(action: onExpand) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 24)
                    .background(Color.primary.opacity(isHovering ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .backport.pointerStyle(.link)
            .onHover { isHovering = $0 }
            .help("Expand Sidebar Tabs (⌘B)")
            .accessibilityLabel("Expand Sidebar Tabs")

            Button(action: onExpand) {
                VStack(spacing: 4) {
                    Text("\(model.tabs.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)

                    if unreadCount > 0 {
                        Circle()
                            .fill(TabBoardPalette.unreadIndicator)
                            .frame(width: 6, height: 6)
                    }
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 5)
            }
            .buttonStyle(.plain)
            .backport.pointerStyle(.link)
            .help(countTooltip)
            .accessibilityLabel(countTooltip)

            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: onExpand)
                .backport.pointerStyle(.link)

            VStack(spacing: 6) {
                collapsedActionButton("Expand Board", icon: "arrow.up.left.and.arrow.down.right", action: model.toggleExpanded)
                collapsedActionButton("New Tab", icon: "plus", action: model.newTab)
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tint(Color.primary)
    }

    private func collapsedActionButton(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.borderless)
        .backport.pointerStyle(.link)
        .help(label)
        .accessibilityLabel(label)
    }
}
