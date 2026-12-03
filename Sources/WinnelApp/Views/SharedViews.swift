import SwiftUI
import WinnelCore
import WinnelPlatform

/// Native adaptive surfaces keep system contrast, text scaling and VoiceOver behavior.
enum WinnelStyle {
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let border = Color(nsColor: .separatorColor)
    static func displayText(_ text: String) -> String {
        let controls: Set<UInt32> = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
        guard text.unicodeScalars.contains(where: { controls.contains($0.value) }) else { return text }
        var result = String(); result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            // Keep clipboard bytes unchanged; avoid an allocation per character in ordinary text.
            if controls.contains(scalar.value) { result += "⟦U+" + String(scalar.value, radix: 16).uppercased() + "⟧" }
            else { result.unicodeScalars.append(scalar) }
        }
        return result
    }
    /// Storage sizes use binary units so the 20 MB and 2 GB budgets read as configured.
    static func bytes(_ count: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .binary) }
    /// The capture limit measures the encoded copy; Base64 encoding makes the original data about three quarters of it.
    static func captureLimitLabel(_ serializedLimit: Int) -> String { String(localized: "about \(bytes(serializedLimit / 4 * 3))", bundle: L10n.bundle) }
    /// A coarse, static age keeps rows calm; the inspector shows the exact copy time.
    static func age(_ date: Date, now: Date = Date()) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return String(localized: "Just now", bundle: L10n.bundle) }
        let formatter = RelativeDateTimeFormatter(); formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }
    /// Selection and primary actions follow the accent colour the user chose in macOS (blue by
    /// default). Winnel's own blue stays on the app icon.
    static let accent = Color.accentColor
    /// Content sits on solid "paper"; glass is reserved for the chrome around it.
    static let paper = Color(nsColor: .textBackgroundColor)
    static let paperEdge = Color(nsColor: .separatorColor).opacity(0.6)
}

struct WinnelSectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if let symbol {
                Image(systemName: symbol).font(.title2).foregroundStyle(.secondary)
                    .frame(width: 40, height: 40)
                    .background(WinnelStyle.canvas, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }
}

struct WinnelCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WinnelStyle.paperEdge, lineWidth: 0.5))
    }
}

struct ClipTypeBadge: View {
    let kind: ClipKind
    /// Rows rely on the badge to name the type; headers that print the type keep it hidden.
    var announcesKind = false
    var size: CGFloat = 28
    var body: some View {
        Image(systemName: kind.symbol).font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(kind.tint).frame(width: size, height: size)
            .background(kind.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
            .accessibilityLabel(kind.label).accessibilityHidden(!announcesKind)
    }
}

extension CaptureState {
    /// One wording for capture state across the palette, Settings and the menu bar.
    var label: String {
        switch self {
        case .active: String(localized: "Capture on", bundle: L10n.bundle)
        case .disabled: String(localized: "Capture off", bundle: L10n.bundle)
        case .paused: String(localized: "Capture paused", bundle: L10n.bundle)
        case .suspended: String(localized: "Paused while locked or asleep", bundle: L10n.bundle)
        }
    }
}

extension ClipKind {
    var label: String {
        switch self { case .text: String(localized: "Text", bundle: L10n.bundle); case .richText: String(localized: "Rich text", bundle: L10n.bundle); case .url: String(localized: "Link", bundle: L10n.bundle); case .image: String(localized: "Image", bundle: L10n.bundle); case .files: String(localized: "Files", bundle: L10n.bundle) }
    }
    var symbol: String {
        switch self { case .text: "text.alignleft"; case .richText: "textformat"; case .url: "link"; case .image: "photo"; case .files: "doc" }
    }
    /// A quiet per-type tint so rows are recognisable at a glance; the label still names the type.
    var tint: Color {
        switch self { case .text: .secondary; case .richText: .indigo; case .url: .blue; case .image: .orange; case .files: .purple }
    }
}
extension Retention {
    var label: String { switch self { case .oneHour: String(localized: "1 hour", bundle: L10n.bundle); case .oneDay: String(localized: "24 hours", bundle: L10n.bundle); case .sevenDays: String(localized: "7 days", bundle: L10n.bundle); case .ramOnly: String(localized: "Clear on quit (RAM only)", bundle: L10n.bundle) } }
}
extension CombinationFormat {
    var label: String { switch self { case .newline: String(localized: "Newline separated", bundle: L10n.bundle); case .bullets: String(localized: "Bullets", bundle: L10n.bundle); case .numbered: String(localized: "Numbered list", bundle: L10n.bundle); case .markdownLinks: String(localized: "Markdown links", bundle: L10n.bundle); case .jsonArray: String(localized: "JSON string array", bundle: L10n.bundle) } }
}

struct ItemRow: View {
    let item: ClipboardItem
    var query = ""
    var isSelected = false
    /// Position in a multi-item selection, shown so the paste order is visible before acting.
    var order: Int? = nil
    var body: some View {
        HStack(spacing: 10) {
            ClipTypeBadge(kind: item.kind, announcesKind: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(highlighted(WinnelStyle.displayText(item.textPreview.isEmpty ? item.kind.label : item.textPreview)))
                    .font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 4) {
                    Text(sourceLabel).lineLimit(1)
                    Text(verbatim: "·").accessibilityHidden(true)
                    // Refreshes once a minute so a long-lived palette never shows a stale age.
                    TimelineView(.everyMinute) { context in Text(WinnelStyle.age(item.copiedAt, now: context.date)).lineLimit(1) }
                }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if item.isPinned { Image(systemName: "pin.fill").font(.system(size: 11)).foregroundStyle(.secondary).accessibilityLabel(String(localized: "Pinned", bundle: L10n.bundle)) }
            if let order {
                Text(verbatim: "\(order)").font(.system(size: 11, weight: .bold)).monospacedDigit()
                    .frame(minWidth: 20, minHeight: 20).background(.background, in: Circle()).foregroundStyle(WinnelStyle.accent)
                    .accessibilityLabel(String(localized: "Selection order \(order)", bundle: L10n.bundle))
            }
        }
        .padding(.vertical, 4).padding(.horizontal, 2)
        .accessibilityElement(children: .combine)
    }
    private var sourceLabel: String {
        let name = item.source.name ?? String(localized: "Unknown source", bundle: L10n.bundle)
        return item.source.confidence == .inferred ? String(localized: "\(name) (inferred)", bundle: L10n.bundle) : name
    }
    private func highlighted(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard !query.isEmpty else { return result }
        var search = text.startIndex..<text.endIndex
        while let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: search) {
            if let attributedRange = Range(range, in: result) { result[attributedRange].backgroundColor = Color.yellow.opacity(0.35); result[attributedRange].font = .system(size: 13, weight: .bold) }
            guard range.upperBound < text.endIndex else { break }; search = range.upperBound..<text.endIndex
        }
        return result
    }
}

struct EmptyLibraryView: View {
    let title: String
    let description: String
    let symbol: String
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 12) {
                    Image(systemName: symbol).font(.system(size: 28, weight: .light)).foregroundStyle(WinnelStyle.accent)
                        .frame(width: 64, height: 64).background(WinnelStyle.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 20)).accessibilityHidden(true)
                    Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    Text(description).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360).fixedSize(horizontal: false, vertical: true)
                }.padding(24).frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
    }
}

struct ItemMetadataView: View {
    let item: ClipboardItem
    /// How long Winnel keeps the item, stated without promising an exact time.
    var keptLabel: String? = nil
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
            GridRow { Text(String(localized: "Type", bundle: L10n.bundle)).foregroundStyle(.secondary); Text(item.kind.label) }
            GridRow { Text(String(localized: "Copied", bundle: L10n.bundle)).foregroundStyle(.secondary); Text(item.copiedAt.formatted(date: .abbreviated, time: .standard)) }
            GridRow { Text(String(localized: "Source", bundle: L10n.bundle)).foregroundStyle(.secondary); Text(item.source.name ?? String(localized: "Unknown", bundle: L10n.bundle)) }
            if item.source.confidence == .inferred { GridRow { Text(String(localized: "Attribution", bundle: L10n.bundle)).foregroundStyle(.secondary); Text(String(localized: "Inferred from app activity", bundle: L10n.bundle)) } }
            GridRow { Text(String(localized: "Payload", bundle: L10n.bundle)).foregroundStyle(.secondary); Text(WinnelStyle.bytes(item.payloadByteCount)) }
            if let keptLabel { GridRow { Text(String(localized: "Kept", bundle: L10n.bundle)).foregroundStyle(.secondary); Text(keptLabel) } }
        }.font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct NamedTextSheet: View {
    let title: String
    let fieldLabel: String
    let actionLabel: String
    let initialValue: String
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title).font(.title2.bold())
            TextField(fieldLabel, text: $value).textFieldStyle(.roundedBorder).focused($focused).onSubmit(save)
            HStack { Spacer(); Button(String(localized: "Cancel", bundle: L10n.bundle)) { dismiss() }.keyboardShortcut(.cancelAction); Button(actionLabel, action: save).keyboardShortcut(.defaultAction).disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
        }.padding(24).frame(minWidth: 360).onAppear { value = initialValue; focused = true }
    }
    private func save() { let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return }; onSave(trimmed); dismiss() }
}

extension FileAvailability {
    var label: String {
        switch self {
        case .unknown: String(localized: "Unknown", bundle: L10n.bundle)
        case .available: String(localized: "Available", bundle: L10n.bundle)
        case .unavailable: String(localized: "Unavailable", bundle: L10n.bundle)
        case .relative: String(localized: "Relative", bundle: L10n.bundle)
        }
    }
}
