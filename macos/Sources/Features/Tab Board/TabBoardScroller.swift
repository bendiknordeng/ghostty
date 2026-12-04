import SwiftUI

struct TabBoardScroller: NSViewRepresentable {
    let showsThumb: Bool

    func makeNSView(context: Context) -> Installer { Installer() }

    func updateNSView(_ view: Installer, context: Context) {
        view.showsThumb = showsThumb
        view.install()
    }

    final class Installer: NSView {
        var showsThumb = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            install()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func install() {
            guard let scrollView = enclosingScrollView, let original = scrollView.verticalScroller else { return }

            if let scroller = original as? SlimScroller {
                scroller.showsThumb = showsThumb
                return
            }

            scrollView.scrollerStyle = .legacy
            let scroller = SlimScroller(frame: original.frame)
            scroller.controlSize = original.controlSize
            scroller.showsThumb = showsThumb
            scrollView.verticalScroller = scroller
        }
    }

    private final class SlimScroller: NSScroller {
        var showsThumb = false {
            didSet {
                if showsThumb != oldValue { needsDisplay = true }
            }
        }

        override static var isCompatibleWithOverlayScrollers: Bool { true }

        override static func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat {
            7
        }

        override func drawKnob() {
            let knob = rect(for: .knob)
            guard showsThumb, knob.height > 4 else { return }
            let thumb = NSRect(x: bounds.midX - 1.5, y: knob.minY + 2, width: 3, height: knob.height - 4)
            NSColor.secondaryLabelColor.withAlphaComponent(0.54).setFill()
            NSBezierPath(roundedRect: thumb, xRadius: 1.5, yRadius: 1.5).fill()
        }

        override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
    }
}
