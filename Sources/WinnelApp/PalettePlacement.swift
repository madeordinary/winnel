import AppKit

enum PalettePlacement {
    struct Display {
        var frame: NSRect
        var visibleFrame: NSRect
    }
    /// Display order is NSScreen.screens order: the primary display is the fallback.
    /// Remember size only; center afresh so another display never inherits absolute coordinates.
    static func frame(size: NSSize, pointer: NSPoint, displays: [Display]) -> NSRect? {
        guard let display = displays.first(where: {
            pointer.x >= $0.frame.minX && pointer.x < $0.frame.maxX &&
            pointer.y >= $0.frame.minY && pointer.y < $0.frame.maxY
        }) ?? displays.first else { return nil }
        let bounds = display.visibleFrame
        let width = min(max(1, size.width), bounds.width)
        let height = min(max(1, size.height), bounds.height)
        return NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }
}

enum PaletteKeyboard {
    static func copiesPlainText(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, hasMarkedText: Bool) -> Bool {
        !hasMarkedText && [36, 76].contains(keyCode) &&
        modifiers.intersection([.command, .control, .option, .shift]) == .shift
    }
}
