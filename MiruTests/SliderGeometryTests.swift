#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import Miru

/// #349: on the Mac, measuring the slider's thumb (an NSSlider's knob rect) inside a SwiftUI
/// update made AppKit render the view graph again from within that update, and AttributeGraph
/// aborted ("Miru crashes when play is pressed", 0.4.0). Marks on the scrubber measure from a
/// GeometryReader, as PlaybackView does: the window lays out and draws without crashing.
@MainActor struct SliderGeometryTests {
    private struct Scrubber: View {
        @State private var value = 0.3
        var body: some View {
            Slider(value: $value)
                .overlay {
                    GeometryReader { geometry in
                        let inset = SliderGeometry.thumbInset(width: geometry.size.width, height: geometry.size.height)
                        Capsule().frame(width: 2, height: 8).position(x: inset, y: geometry.size.height / 2)
                    }
                }
                .frame(width: 413, height: 29)
        }
    }

    @Test func measuringTheThumbInsideAViewUpdateDoesNotReenterTheGraph() async throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Scrubber())
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        window.orderOut(nil)
    }

    /// The thumb's inset comes from AppKit's own geometry once measured (outside any update), and
    /// the stand-in before that is the same, so the chapter marks don't move when it lands.
    @Test func theInsetIsMeasuredAfterwardsWithoutAJump() async throws {
        let sizes: [(CGFloat, CGFloat)] = [(287, 21), (600, 24), (1200, 29)]
        let before = sizes.map { SliderGeometry.thumbInset(width: $0.0, height: $0.1) }
        try await Task.sleep(for: .milliseconds(150))
        let after = sizes.map { SliderGeometry.thumbInset(width: $0.0, height: $0.1) }
        #expect(after.allSatisfy { $0 > 2 && $0 < 30 }, "\(after)")
        #expect(before == after, "before \(before), after \(after)")
    }
}
#endif
