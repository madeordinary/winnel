import AppKit

enum PalettePlacement {
    struct Display {
        var frame: NSRect
        var visibleFrame: NSRect
        /// Stable display identity (the CoreGraphics display UUID) for remembering a moved panel.
        var id: String? = nil
    }
    /// Fraction of the spare height left above the panel: high on the display, like Spotlight.
    static let topFraction: CGFloat = 0.22
    /// Display order is NSScreen.screens order: the primary display is the fallback. A panel the
    /// user moved reopens at its remembered origin on that display, clamped to the visible frame;
    /// otherwise it sits centred horizontally and high. Another display never inherits coordinates.
    static func frame(size: NSSize, pointer: NSPoint, displays: [Display], remembered: [String: NSPoint] = [:]) -> NSRect? {
        guard let display = displays.first(where: {
            pointer.x >= $0.frame.minX && pointer.x < $0.frame.maxX &&
            pointer.y >= $0.frame.minY && pointer.y < $0.frame.maxY
        }) ?? displays.first else { return nil }
        let bounds = display.visibleFrame
        let width = min(max(1, size.width), bounds.width)
        let height = min(max(1, size.height), bounds.height)
        if let id = display.id, let origin = remembered[id] {
            let x = min(max(origin.x, bounds.minX), bounds.maxX - width)
            let y = min(max(origin.y, bounds.minY), bounds.maxY - height)
            return NSRect(x: x, y: y, width: width, height: height)
        }
        let spare = bounds.height - height
        return NSRect(x: bounds.midX - width / 2, y: bounds.maxY - height - spare * topFraction, width: width, height: height)
    }
}

enum PaletteKeyboard {
    static func copiesPlainText(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, hasMarkedText: Bool) -> Bool {
        !hasMarkedText && [36, 76].contains(keyCode) &&
        modifiers.intersection([.command, .control, .option, .shift]) == .shift
    }
}
