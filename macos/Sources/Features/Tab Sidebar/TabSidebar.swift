import SwiftUI

@MainActor
final class TabSidebarFrame: ObservableObject {
    private static let widthKey = "TabSidebarWidth"
    private static let widthRange: ClosedRange<CGFloat> = 200...480
    static let collapsedWidth: CGFloat = 36
    static let collapseThreshold: CGFloat = 120

    static var width: CGFloat {
        get {
            let stored = UserDefaults.standard.object(forKey: widthKey) as? Double ?? 260
            return min(max(CGFloat(stored), widthRange.lowerBound), widthRange.upperBound)
        }
        set { TabBoardModel.setPreference(Double(newValue), forKey: widthKey) }
    }

    @Published private(set) var width: CGFloat = TabSidebarFrame.width
    @Published var isResizing = false

    func sync() {
        if width != Self.width {
            width = Self.width
        }
    }

    /// Updates the width while dragging without persisting it.
    func setLiveWidth(_ proposed: CGFloat) {
        let clamped = min(max(proposed, Self.widthRange.lowerBound),
                          Self.widthRange.upperBound).rounded()
        if clamped != width {
            width = clamped
        }
    }

    /// Persists the current width once the drag ends so every window picks it up.
    func commitWidth() {
        Self.width = width
    }
}

/// A section of the grouped sidebar.
