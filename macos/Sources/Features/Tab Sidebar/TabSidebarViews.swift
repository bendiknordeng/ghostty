import SwiftUI

/// The grab area along the sidebar's trailing edge. It sits inside the sidebar because
/// the terminal view next to it receives all mouse events over its own frame. The drag
/// is measured in global coordinates because the handle moves with the width, and the
/// width is only persisted when the drag ends.
struct TabSidebarResizeHandle: View {
    @ObservedObject var frame: TabSidebarFrame
    let onCollapse: () -> Void
    @State private var startWidth: CGFloat?
    @State private var isHovering = false
    @State private var willCollapse = false

    static let hitWidth: CGFloat = 20

    var body: some View {
        Color.clear
            .frame(width: Self.hitWidth)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .trailing) {
                if isHovering || startWidth != nil {
                    Capsule()
                        .fill(Color.primary.opacity(willCollapse ? 0.8 : 0.5))
                        .frame(width: 2, height: 28)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
                if hovering {
                    NSCursor.resizeLeftRight.set()
                } else if startWidth == nil {
                    NSCursor.arrow.set()
                }
            }
            .onTapGesture(count: 2) {
                onCollapse()
            }
            .onDisappear {
                if isHovering || startWidth != nil {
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
                        let rawWidth = start + value.translation.width
                        willCollapse = rawWidth < TabSidebarFrame.collapseThreshold
                        frame.setLiveWidth(rawWidth)
                        NSCursor.resizeLeftRight.set()
                    }
                    .onEnded { value in
                        let start = startWidth ?? frame.width
                        let shouldCollapse = (start + value.translation.width) < TabSidebarFrame.collapseThreshold
                        startWidth = nil
                        willCollapse = false
                        frame.isResizing = false
                        if shouldCollapse {
                            frame.sync()
                            onCollapse()
                        } else {
                            frame.commitWidth()
                        }
                    })
    }
}

/// The 1pt line between the sidebar and the terminal, highlighted while resizing.
struct TabSidebarDivider: View {
    @ObservedObject var frame: TabSidebarFrame

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(frame.isResizing ? 0.55 : 0.08))
            .frame(width: 1)
    }
}
