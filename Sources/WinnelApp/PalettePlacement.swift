import AppKit

enum PalettePlacement {
    enum Mode: Equatable {
        case highCenter
        case nearPointer
    }
    struct Display {
        var frame: NSRect
        var visibleFrame: NSRect
        /// Stable display identity (the CoreGraphics display UUID) for remembering a moved panel.
        var id: String? = nil
    }
    /// Fraction of the spare height left above the panel: high on the display, like Spotlight.
    static let topFraction: CGFloat = 0.22
    /// Display order is NSScreen.screens order: the primary display is the fallback.
    /// In `.highCenter` mode, a panel the user moved reopens at its remembered origin on that
    /// display, clamped to the visible frame; otherwise it sits centred horizontally and high.
    /// In `.nearPointer` mode, it opens anchored near the pointer, clamped to the display's
    /// visible frame (ignoring any high-center remembered origin).
    static func frame(size: NSSize, pointer: NSPoint, displays: [Display], remembered: [String: NSPoint] = [:], mode: Mode = .highCenter) -> NSRect? {
        guard let display = displays.first(where: {
            pointer.x >= $0.frame.minX && pointer.x < $0.frame.maxX &&
            pointer.y >= $0.frame.minY && pointer.y < $0.frame.maxY
        }) ?? displays.first else { return nil }
        let bounds = display.visibleFrame
        let width = min(max(1, size.width), bounds.width)
        let height = min(max(1, size.height), bounds.height)
        if mode == .nearPointer {
            let preferredX = pointer.x - width * 0.5
            let preferredY = pointer.y - height - 16
            let x = min(max(preferredX, bounds.minX), bounds.maxX - width)
            let y = min(max(preferredY, bounds.minY), bounds.maxY - height)
            return NSRect(x: x, y: y, width: width, height: height)
        }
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
    /// Maps Command+1 through Command+9 (top number row) to 0-based visible item indices.
    static func quickCopyIndex(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, hasMarkedText: Bool) -> Int? {
        guard !hasMarkedText,
              modifiers.intersection([.command, .control, .option, .shift]) == .command else { return nil }
        let map: [UInt16: Int] = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8]
        return map[keyCode]
    }
}
