import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Where a slider's thumb centre travels: from this far in from each end (half the thumb, as
/// the platform's own slider lays it out), so marks on the track sit where the thumb would.
/// SwiftUI's `Slider` draws with the platform control's geometry (on iOS 26, a 37 pt thumb).
@MainActor enum SliderGeometry {
    private static var insets: [CGSize: CGFloat] = [:]

    static func thumbInset(width: CGFloat, height: CGFloat) -> CGFloat {
        let size = CGSize(width: width.rounded(), height: height.rounded())
        guard size.width > 1, size.height > 1 else { return 0 }
        if let inset = insets[size] { return inset }
        #if canImport(UIKit)
        let inset = measure(size)
        insets[size] = inset
        return inset
        #else
        // Don't measure here. Callers ask from inside a SwiftUI update (a GeometryReader), and on
        // macOS 27.2 an NSSlider's knob rect runs an AppKit animation group that renders the
        // view graph again from within that update: AttributeGraph aborts with "setting value
        // during update", and Miru crashed the moment play was pressed (#349). Keep this
        // deferred: measure once, on the next turn of the main run loop, outside any update.
        // The Mac's knob inset doesn't change with the slider's size (10 pt at every size on
        // macOS 27), so one measurement serves every size, and until it lands the same 10 pt
        // stands in: the chapter marks don't move when the real value arrives.
        if macInset == nil && !measuring {
            measuring = true
            DispatchQueue.main.async { macInset = measure(size) }
        }
        return macInset ?? macStandIn
        #endif
    }

    /// The inset used on the Mac until it's measured: what macOS 27 measures at every size.
    static let macStandIn: CGFloat = 10

    /// The Mac's measured knob inset (the same at every size), once measured.
    private static var macInset: CGFloat?
    private static var measuring = false

    /// The platform slider's own geometry (internal for tests; never call it from a view update
    /// on the Mac: see `thumbInset`).
    static func measure(_ size: CGSize) -> CGFloat {
        #if canImport(UIKit)
        let slider = UISlider(frame: CGRect(origin: .zero, size: size))
        let bounds = slider.bounds
        let thumb = slider.thumbRect(forBounds: bounds, trackRect: slider.trackRect(forBounds: bounds), value: slider.minimumValue)
        return thumb.midX - bounds.minX
        #else
        let slider = NSSlider(frame: CGRect(origin: .zero, size: size))
        slider.minValue = 0
        slider.maxValue = 1
        slider.doubleValue = 0
        guard let cell = slider.cell as? NSSliderCell else { return 0 }
        return cell.knobRect(flipped: false).midX
        #endif
    }
}
