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
    @MainActor private static let ageFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
    /// A coarse, static age keeps rows calm; the inspector shows the exact copy time.
    @MainActor static func age(_ date: Date, now: Date = Date()) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return String(localized: "Just now", bundle: L10n.bundle) }
        return ageFormatter.localizedString(for: date, relativeTo: now)
    }
    /// Selection and primary actions follow the accent colour the user chose in macOS (blue by
    /// default). Winnel's own blue stays on the app icon.
    static let accent = Color.accentColor
    /// Content sits on solid "paper"; glass is reserved for the chrome around it.
    static let paper = Color(nsColor: .textBackgroundColor)
    static let paperEdge = Color(nsColor: .separatorColor).opacity(0.6)

    // Supaste-inspired adaptive surface tokens: deep calm charcoal in dark mode, clean crisp light mode.
    static func panelSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.075, green: 0.075, blue: 0.085) : Color(red: 0.965, green: 0.967, blue: 0.975)
    }
    static func cardSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.118, green: 0.118, blue: 0.133) : Color.white
    }
    static func cardBorder(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
    }
    static func inactivePill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.075) : Color.black.opacity(0.06)
    }
    static func activePill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white : Color(red: 0.11, green: 0.11, blue: 0.13)
    }
    static func activePillForeground(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.07, green: 0.07, blue: 0.08) : Color.white
    }
    static func linkTint(index: Int) -> Color {
        let palette: [Color] = [.blue, .indigo, .teal, .purple, .mint, .cyan, .orange, .pink]
        return palette[abs(index) % palette.count]
    }
    static func highlighted(_ text: String, query: String, font: Font = .system(size: 13, weight: .medium)) -> AttributedString {
        var result = AttributedString(text)
        let terms = SearchQuery.parse(query).highlightTerms
        guard !terms.isEmpty else { return result }
        for range in SearchEngine.highlightRanges(in: text, terms: terms) {
            if let attributedRange = Range(range, in: result) {
                result[attributedRange].backgroundColor = Color.accentColor.opacity(0.28)
                result[attributedRange].font = font.bold()
            }
        }
        return result
    }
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
    var label: String {
        switch self {
        case .oneHour: String(localized: "1 hour", bundle: L10n.bundle)
        case .oneDay: String(localized: "24 hours", bundle: L10n.bundle)
        case .sevenDays: String(localized: "7 days", bundle: L10n.bundle)
        case .thirtyDays: String(localized: "30 days", bundle: L10n.bundle)
        case .ninetyDays: String(localized: "90 days", bundle: L10n.bundle)
        case .ramOnly: String(localized: "Clear on quit (RAM only)", bundle: L10n.bundle)
        }
    }
}
extension DeduplicationMode {
    var label: String {
        switch self {
        case .consecutive: String(localized: "Consecutive copies only", bundle: L10n.bundle)
        case .moveExistingToTop: String(localized: "Move existing recent copy to top", bundle: L10n.bundle)
        }
    }
}
extension CombinationFormat {
    var label: String { switch self { case .newline: String(localized: "Newline separated", bundle: L10n.bundle); case .bullets: String(localized: "Bullets", bundle: L10n.bundle); case .numbered: String(localized: "Numbered list", bundle: L10n.bundle); case .markdownLinks: String(localized: "Markdown links", bundle: L10n.bundle); case .jsonArray: String(localized: "JSON string array", bundle: L10n.bundle) } }
}
extension TextTransformGroup {
    var label: String {
        switch self {
        case .caseAndWhitespace: String(localized: "Case & Whitespace", bundle: L10n.bundle)
        case .lines: String(localized: "Lines", bundle: L10n.bundle)
        case .structuredAndWeb: String(localized: "JSON, Links & Markdown", bundle: L10n.bundle)
        }
    }
}
extension TextTransform {
    var label: String {
        switch self {
        case .uppercase: String(localized: "UPPERCASE", bundle: L10n.bundle)
        case .lowercase: String(localized: "lowercase", bundle: L10n.bundle)
        case .titleCase: String(localized: "Title Case", bundle: L10n.bundle)
        case .trimWhitespace: String(localized: "Trim Whitespace", bundle: L10n.bundle)
        case .singleLine: String(localized: "Single Line", bundle: L10n.bundle)
        case .camelCase: String(localized: "camelCase", bundle: L10n.bundle)
        case .snakeCase: String(localized: "snake_case", bundle: L10n.bundle)
        case .kebabCase: String(localized: "kebab-case", bundle: L10n.bundle)
        case .sortLines: String(localized: "Sort Lines", bundle: L10n.bundle)
        case .deduplicateLines: String(localized: "Deduplicate Lines", bundle: L10n.bundle)
        case .prettyJSON: String(localized: "Pretty JSON", bundle: L10n.bundle)
        case .minifyJSON: String(localized: "Minify JSON", bundle: L10n.bundle)
        case .cleanURL: String(localized: "Clean URL (Remove Tracking)", bundle: L10n.bundle)
        case .urlToMarkdownLink: String(localized: "URL to Markdown Link", bundle: L10n.bundle)
        case .stripMarkdown: String(localized: "Strip Markdown", bundle: L10n.bundle)
        }
    }
}
extension ColorFormat {
    var label: String {
        switch self {
        case .hex: "HEX"
        case .rgb: "RGB"
        case .hsl: "HSL"
        case .cmyk: "CMYK"
        }
    }
}

/// Real local macOS app icon resolved from bundle identifier (zero network), with a quiet fallback.
struct SourceAppIconView: View {
    let source: SourceApplication
    var size: CGFloat = 15
    var body: some View {
        if let icon = LocalIconCache.shared.appIcon(bundleIdentifier: source.bundleIdentifier) {
            Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
                .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                .accessibilityHidden(true)
        } else {
            Image(systemName: "app.dashed").font(.system(size: size * 0.78, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: size, height: size).accessibilityHidden(true)
        }
    }
}

/// Supaste-style compact capsule collection tab with live item count.
struct CollectionPillButton: View {
    let title: String
    var count: Int? = nil
    var symbol: String? = nil
    var dotColor: Color? = nil
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
                } else if let dotColor {
                    Circle().fill(isSelected ? WinnelStyle.activePillForeground(for: scheme) : dotColor).frame(width: 6, height: 6).accessibilityHidden(true)
                }
                if !title.isEmpty {
                    Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                }
                if let count {
                    Text(verbatim: "\(count)").font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .opacity(isSelected ? 0.65 : 0.55)
                }
            }
            .padding(.horizontal, title.isEmpty ? 9 : 11).frame(height: 28)
            .foregroundStyle(isSelected ? WinnelStyle.activePillForeground(for: scheme) : Color.primary.opacity(0.85))
            .background(isSelected ? WinnelStyle.activePill(for: scheme) : WinnelStyle.inactivePill(for: scheme), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct ItemRow: View {
    let item: ClipboardItem
    var query = ""
    var isSelected = false
    /// Position in a multi-item selection, shown so the paste order is visible before acting.
    var order: Int? = nil
    var thumbnail: NSImage? = nil
    var body: some View {
        HStack(spacing: 10) {
            leadingVisual
            VStack(alignment: .leading, spacing: 2) {
                if let title = item.title, !title.isEmpty {
                    Text(WinnelStyle.highlighted(WinnelStyle.displayText(title), query: query, font: .system(size: 13, weight: .semibold)))
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(WinnelStyle.highlighted(WinnelStyle.displayText(item.textPreview.isEmpty ? item.kind.label : item.textPreview), query: query))
                    .font(item.title?.isEmpty == false ? .system(size: 11.5) : .system(size: 13, weight: .medium))
                    .foregroundStyle(item.title?.isEmpty == false ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 5) {
                    SourceAppIconView(source: item.source, size: 13)
                    Text(sourceLabel).lineLimit(1)
                    Text(verbatim: "·").accessibilityHidden(true)
                    // Refreshes once a minute so a long-lived palette never shows a stale age.
                    TimelineView(.everyMinute) { context in Text(WinnelStyle.age(item.copiedAt, now: context.date)).lineLimit(1) }
                    if item.hasAnnotations {
                        ItemAnnotationChipsView(item: item, maxTags: 2)
                    }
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
    @ViewBuilder private var leadingVisual: some View {
        if item.kind == .image, let thumbnail {
            Image(nsImage: thumbnail).resizable().scaledToFill().frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityLabel(item.kind.label)
        } else if [.text, .richText].contains(item.kind), let literal = ColorLiteral(hexLiteral: item.textPreview) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(.sRGB, red: literal.red, green: literal.green, blue: literal.blue, opacity: literal.alpha))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.secondary.opacity(0.35), lineWidth: 0.5))
                .frame(width: 28, height: 28)
                .accessibilityLabel(String(localized: "Color \(literal.hexString)", bundle: L10n.bundle))
        } else {
            ClipTypeBadge(kind: item.kind, announcesKind: true)
        }
    }
    private var sourceLabel: String {
        let name = item.source.name ?? String(localized: "Unknown source", bundle: L10n.bundle)
        return item.source.confidence == .inferred ? String(localized: "\(name) (inferred)", bundle: L10n.bundle) : name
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
        VStack(alignment: .leading, spacing: 10) {
            metaRow(String(localized: "CREATED", bundle: L10n.bundle)) {
                Text(item.copiedAt.formatted(date: .abbreviated, time: .shortened))
            }
            metaRow(String(localized: "SOURCE", bundle: L10n.bundle)) {
                HStack(spacing: 6) {
                    SourceAppIconView(source: item.source, size: 15)
                    Text(item.source.name ?? String(localized: "Unknown", bundle: L10n.bundle))
                    if item.source.confidence == .inferred {
                        Text(String(localized: "(inferred)", bundle: L10n.bundle)).foregroundStyle(.secondary)
                    }
                }
            }
            HStack(alignment: .top, spacing: 18) {
                metaRow(String(localized: "TYPE", bundle: L10n.bundle)) { Text(item.kind.label) }
                metaRow(String(localized: "SIZE", bundle: L10n.bundle)) { Text(WinnelStyle.bytes(item.payloadByteCount)).monospacedDigit() }
            }
            if let title = item.title, !title.isEmpty {
                metaRow(String(localized: "TITLE", bundle: L10n.bundle)) {
                    Text(WinnelStyle.displayText(title)).fontWeight(.semibold).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let keptLabel {
                metaRow(String(localized: "KEPT", bundle: L10n.bundle)) {
                    Text(keptLabel).fixedSize(horizontal: false, vertical: true)
                }
            }
            if item.effectiveCopyCount > 1 {
                metaRow(String(localized: "COPIES", bundle: L10n.bundle)) {
                    Text(String(localized: "\(item.effectiveCopyCount) times", bundle: L10n.bundle)).monospacedDigit()
                }
            }
            if let note = item.note, !note.isEmpty {
                metaRow(String(localized: "NOTE", bundle: L10n.bundle)) {
                    Text(WinnelStyle.displayText(note)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !item.effectiveTags.isEmpty {
                metaRow(String(localized: "TAGS", bundle: L10n.bundle)) {
                    Text(item.effectiveTags.map { "#\($0)" }.joined(separator: "  "))
                        .foregroundStyle(WinnelStyle.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func metaRow<Content: View>(_ heading: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(heading).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
            content()
        }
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
