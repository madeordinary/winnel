import SwiftUI
import WinnelCore
import WinnelPlatform

/// Native adaptive surfaces keep system contrast, text scaling and VoiceOver behavior.
enum WinnelStyle {
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let border = Color(nsColor: .separatorColor)
    static func displayText(_ text: String) -> String {
        DisplayTextSanitizer.escapeControls(text)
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
extension DirectPasteMode {
    var label: String {
        switch self {
        case .strictAllowlist: String(localized: "Strict allowlist (default)", bundle: L10n.bundle)
        case .safeTargets: String(localized: "Safe text fields (opt-in)", bundle: L10n.bundle)
        }
    }
}
extension InterfaceTextSize {
    var label: String {
        switch self {
        case .compact: String(localized: "Compact", bundle: L10n.bundle)
        case .standard: String(localized: "Standard", bundle: L10n.bundle)
        case .comfortable: String(localized: "Comfortable", bundle: L10n.bundle)
        }
    }
    var scale: CGFloat {
        switch self {
        case .compact: 0.92
        case .standard: 1.0
        case .comfortable: 1.12
        }
    }
}
extension PalettePresentation {
    var label: String {
        switch self {
        case .cards: String(localized: "Cards", bundle: L10n.bundle)
        case .list: String(localized: "List", bundle: L10n.bundle)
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
    @Environment(\.colorSchemeContrast) private var contrast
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
            .overlay(
                Capsule()
                    .strokeBorder(
                        contrast == .increased ? Color.primary.opacity(isSelected ? 0.85 : 0.4) : Color.clear,
                        lineWidth: contrast == .increased ? 1 : 0
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Shared Type / Source App / Tag filter menu cluster with VoiceOver values and high-contrast borders.
struct FilterMenusBar: View {
    @Binding var kindFilter: ClipKind?
    @Binding var sourceAppFilter: String?
    @Binding var tagFilter: String?
    let availableSourceApps: [(id: String, name: String)]
    let availableTags: [String]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private func circleOverlay(active: Bool) -> some View {
        Circle().strokeBorder(
            contrast == .increased ? (active ? WinnelStyle.accent : Color.primary.opacity(0.4)) : Color.clear,
            lineWidth: contrast == .increased ? 1 : 0
        )
    }

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                Button { kindFilter = nil } label: {
                    HStack { Text(String(localized: "All types", bundle: L10n.bundle)); if kindFilter == nil { Image(systemName: "checkmark") } }
                }
                Divider()
                ForEach(ClipKind.allCases, id: \.self) { kind in
                    Button { kindFilter = kindFilter == kind ? nil : kind } label: {
                        Label(kind.label, systemImage: kindFilter == kind ? "checkmark" : kind.symbol)
                    }
                }
            } label: {
                Image(systemName: kindFilter?.symbol ?? "line.3.horizontal.decrease")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(kindFilter != nil ? WinnelStyle.accent : .secondary)
                    .frame(width: 28, height: 28)
                    .background(kindFilter != nil ? WinnelStyle.accent.opacity(0.16) : WinnelStyle.inactivePill(for: scheme), in: Circle())
                    .overlay(circleOverlay(active: kindFilter != nil))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(kindFilter != nil ? WinnelStyle.accent : .secondary)
            .help(kindFilter.map { String(localized: "Type filter: \($0.label)", bundle: L10n.bundle) } ?? String(localized: "Filter by content type", bundle: L10n.bundle))
            .accessibilityLabel(String(localized: "Filter by content type", bundle: L10n.bundle))
            .accessibilityValue(kindFilter?.label ?? String(localized: "All types", bundle: L10n.bundle))

            Menu {
                Button { sourceAppFilter = nil } label: {
                    HStack { Text(String(localized: "All apps", bundle: L10n.bundle)); if sourceAppFilter == nil { Image(systemName: "checkmark") } }
                }
                if !availableSourceApps.isEmpty {
                    Divider()
                    ForEach(availableSourceApps, id: \.id) { app in
                        Button { sourceAppFilter = sourceAppFilter == app.id ? nil : app.id } label: {
                            HStack {
                                Text(app.name)
                                if sourceAppFilter == app.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "app.badge")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(sourceAppFilter != nil ? WinnelStyle.accent : .secondary)
                    .frame(width: 28, height: 28)
                    .background(sourceAppFilter != nil ? WinnelStyle.accent.opacity(0.16) : WinnelStyle.inactivePill(for: scheme), in: Circle())
                    .overlay(circleOverlay(active: sourceAppFilter != nil))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(sourceAppFilter != nil ? WinnelStyle.accent : .secondary)
            .help(String(localized: "Filter by source app", bundle: L10n.bundle))
            .accessibilityLabel(String(localized: "Filter by source app", bundle: L10n.bundle))
            .accessibilityValue(availableSourceApps.first(where: { $0.id == sourceAppFilter })?.name ?? String(localized: "All apps", bundle: L10n.bundle))

            Menu {
                Button { tagFilter = nil } label: {
                    HStack { Text(String(localized: "All tags", bundle: L10n.bundle)); if tagFilter == nil { Image(systemName: "checkmark") } }
                }
                if !availableTags.isEmpty {
                    Divider()
                    ForEach(availableTags, id: \.self) { tag in
                        Button { tagFilter = tagFilter == tag ? nil : tag } label: {
                            HStack {
                                Text(verbatim: "#\(tag)")
                                if tagFilter == tag { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "tag")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(tagFilter != nil ? WinnelStyle.accent : .secondary)
                    .frame(width: 28, height: 28)
                    .background(tagFilter != nil ? WinnelStyle.accent.opacity(0.16) : WinnelStyle.inactivePill(for: scheme), in: Circle())
                    .overlay(circleOverlay(active: tagFilter != nil))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(tagFilter != nil ? WinnelStyle.accent : .secondary)
            .help(tagFilter.map { String(localized: "Tag filter: #\($0)", bundle: L10n.bundle) } ?? String(localized: "Filter by tag", bundle: L10n.bundle))
            .accessibilityLabel(String(localized: "Filter by tag", bundle: L10n.bundle))
            .accessibilityValue(tagFilter.map { "#\($0)" } ?? String(localized: "All tags", bundle: L10n.bundle))
        }
    }
}

/// Removable active filter chips shown whenever Type, App, Tag, or Snippet Folder filters are set.
struct ActiveFilterChipsBar: View {
    @Binding var kindFilter: ClipKind?
    @Binding var sourceAppFilter: String?
    @Binding var tagFilter: String?
    let availableSourceApps: [(id: String, name: String)]

    private var activeCount: Int {
        (kindFilter != nil ? 1 : 0) + (sourceAppFilter != nil ? 1 : 0) + (tagFilter != nil ? 1 : 0)
    }

    var body: some View {
        if activeCount > 0 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let kind = kindFilter {
                        chip(label: kind.label, symbol: kind.symbol) { kindFilter = nil }
                    }
                    if let appID = sourceAppFilter {
                        let name = availableSourceApps.first(where: { $0.id == appID })?.name ?? appID
                        chip(label: name, symbol: "app") { sourceAppFilter = nil }
                    }
                    if let tag = tagFilter {
                        chip(label: "#\(tag)", symbol: "tag") { tagFilter = nil }
                    }
                    if activeCount > 1 {
                        Button(String(localized: "Clear all", bundle: L10n.bundle)) {
                            kindFilter = nil; sourceAppFilter = nil; tagFilter = nil
                        }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 5)
            }
        }
    }

    private func chip(label: String, symbol: String, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
            Text(label).font(.system(size: 11, weight: .medium)).lineLimit(1)
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Remove filter \(label)", bundle: L10n.bundle))
        }
        .foregroundStyle(WinnelStyle.accent)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(WinnelStyle.accent.opacity(0.14), in: Capsule())
    }
}

/// Shared capture state glyph that uses distinct SF Symbols when Differentiate Without Color is enabled.
struct CaptureStatusIndicator: View {
    let captureState: CaptureState
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        if differentiateWithoutColor {
            Image(systemName: captureState == .active ? "checkmark.circle.fill" : (captureState == .paused || captureState == .suspended ? "pause.circle.fill" : "slash.circle"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(captureState == .active ? Color.green : Color.secondary)
                .accessibilityHidden(true)
        } else {
            Circle()
                .fill(captureState == .active ? Color.green : Color.secondary)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
        }
    }
}

/// Horizontal snippet folder pill filter bar shared by Palette and Library Snippets views.
struct SnippetFolderPillBar: View {
    let folders: [String]
    @Binding var selectedFolder: String?

    var body: some View {
        if !folders.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    CollectionPillButton(title: String(localized: "All folders", bundle: L10n.bundle), isSelected: selectedFolder == nil) {
                        selectedFolder = nil
                    }
                    ForEach(folders, id: \.self) { folder in
                        CollectionPillButton(title: folder, symbol: "folder", isSelected: selectedFolder == folder) {
                            selectedFolder = selectedFolder == folder ? nil : folder
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 5)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "Snippet folders", bundle: L10n.bundle))
        }
    }
}

struct ItemRow: View {
    let item: ClipboardItem
    var query = ""
    var isSelected = false
    /// Position in a multi-item selection, shown so the paste order is visible before acting.
    var order: Int? = nil
    var shortcutNumber: Int? = nil
    var textScale: CGFloat = 1.0
    var thumbnail: NSImage? = nil
    var matchedInOCR = false
    var body: some View {
        HStack(spacing: 10) {
            leadingVisual
            VStack(alignment: .leading, spacing: 2) {
                if let title = item.title, !title.isEmpty {
                    Text(WinnelStyle.highlighted(WinnelStyle.displayText(title), query: query, font: .system(size: 13 * textScale, weight: .semibold)))
                        .font(.system(size: 13 * textScale, weight: .semibold)).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(WinnelStyle.highlighted(WinnelStyle.displayText(item.textPreview.isEmpty ? item.kind.label : item.textPreview), query: query, font: item.title?.isEmpty == false ? .system(size: 11.5 * textScale) : .system(size: 13 * textScale, weight: .medium)))
                    .font(item.title?.isEmpty == false ? .system(size: 11.5 * textScale) : .system(size: 13 * textScale, weight: .medium))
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
                    if matchedInOCR {
                        Label(String(localized: "Matched in image text", bundle: L10n.bundle), systemImage: "text.viewfinder")
                            .font(.system(size: 10 * textScale, weight: .semibold))
                            .foregroundStyle(WinnelStyle.accent)
                            .lineLimit(1)
                    }
                }.font(.system(size: 11 * textScale)).foregroundStyle(.secondary)
            }
            if item.isPinned { Image(systemName: "pin.fill").font(.system(size: 11)).foregroundStyle(.secondary).accessibilityLabel(String(localized: "Pinned", bundle: L10n.bundle)) }
            if let shortcutNumber, (1...9).contains(shortcutNumber) {
                Text(verbatim: "⌘\(shortcutNumber)")
                    .font(.system(size: 10 * textScale, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .accessibilityHidden(true)
            }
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

extension SecretIgnorePreset {
    var label: String {
        switch self {
        case .awsAccessKeys: String(localized: "AWS access key IDs (AKIA / ASIA)", bundle: L10n.bundle)
        case .jwtTokens: String(localized: "JSON Web Tokens (JWT)", bundle: L10n.bundle)
        case .privateKeys: String(localized: "PEM & PGP private key blocks", bundle: L10n.bundle)
        case .apiTokens: String(localized: "Common API tokens (GitHub, Stripe, Slack, Google)", bundle: L10n.bundle)
        case .paymentCards: String(localized: "Payment card numbers (Luhn check)", bundle: L10n.bundle)
        }
    }
}

/// Zero-content lock screen shown across Palette, Library, and Settings while Full Library Lock is active.
/// Exposes zero clipboard items, counts, search results, or rules to SwiftUI or VoiceOver.
struct LockedLibraryView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(WinnelStyle.accent)
                .accessibilityHidden(true)
            Text(String(localized: "Winnel is locked", bundle: L10n.bundle))
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(String(localized: "Authenticate with Touch ID or your Mac password to view your clipboard history and saved stacks.", bundle: L10n.bundle))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button {
                Task { await model.unlockLibrary() }
            } label: {
                Label(
                    !model.libraryReady
                        ? String(localized: "Opening Library…", bundle: L10n.bundle)
                        : (model.accessState == .authenticating
                            ? String(localized: "Authenticating…", bundle: L10n.bundle)
                            : String(localized: "Unlock Winnel", bundle: L10n.bundle)),
                    systemImage: "touchid"
                )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.libraryReady || model.accessState == .authenticating)
            .keyboardShortcut(.defaultAction)
            if model.hasUnpersistedAutomationOptOut {
                Text(String(localized: "An automation opt-out could not be written to disk. Unlock Winnel (and resolve any storage recovery) to finish saving privacy settings.", bundle: L10n.bundle))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
            if model.libraryReady && !model.canAuthenticateWithDevice {
                Text(String(localized: "macOS authentication is currently unavailable. Configure Touch ID or a login password in System Settings to unlock.", bundle: L10n.bundle))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Winnel is locked", bundle: L10n.bundle))
    }
}

struct PayloadPreviewView: View {
    let item: ClipboardItem
    let payload: ClipPayload?
    let thumbnailData: Data?
    var thumbnailImage: NSImage? = nil
    let thumbnailFinished: Bool
    var linkAction: PreviewLinkAction? = nil
    var precomputedCodeHighlight: CodeHighlightResult? = nil
    var precomputedSafeHTML: SafeHTMLPreviewResult? = nil
    var textScale: CGFloat = 1.0
    var recognizedOCRText: String? = nil
    var isExtractingOCR: Bool = false
    var onExtractOCR: (() -> Void)? = nil
    var onCopyOCRText: (() -> Void)? = nil
    var onSaveOCRAsClip: ((String) -> Void)? = nil
    var onCopyColorFormat: ((ColorFormat) -> Void)? = nil
    var onCopyAsCodeBlock: (() -> Void)? = nil
    var onOpenLink: (() -> Void)? = nil

    var body: some View {
        if let payload {
            VStack(alignment: .leading, spacing: 10) {
                if item.kind == .image {
                    if let image = thumbnailImage ?? thumbnailData.flatMap(NSImage.init(data:)) {
                        Image(nsImage: image).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 260)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .accessibilityLabel(String(localized: "Bounded captured image preview", bundle: L10n.bundle))
                    } else if thumbnailFinished {
                        Label(String(localized: "Image preview unavailable", bundle: L10n.bundle), systemImage: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                    } else {
                        ProgressView(String(localized: "Preparing bounded image preview…", bundle: L10n.bundle))
                    }
                } else if item.kind == .files {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(payload.fileReferences.enumerated()), id: \.offset) { _, file in
                            HStack(alignment: .top, spacing: 10) {
                                Image(nsImage: LocalIconCache.shared.fileIcon(displayName: file.displayName))
                                    .resizable().interpolation(.high).scaledToFit().frame(width: 28, height: 28).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(WinnelStyle.displayText(file.displayName)).font(.system(size: 13 * textScale, weight: .semibold))
                                    Text(WinnelStyle.displayText(file.urlString)).font(.system(size: 11 * textScale)).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    Text(file.availability.label).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Text(String(localized: "File references only. Winnel does not copy the file contents.", bundle: L10n.bundle)).font(.caption).foregroundStyle(.secondary)
                    }
                } else if item.kind == .url {
                    let excerpt = payload.boundedURLText()
                    let displayRaw = excerpt?.text ?? item.textPreview
                    let isTruncated = excerpt?.isTruncated == true
                    let info = LocalLinkInfo(rawString: displayRaw)
                    VStack(alignment: .leading, spacing: 10) {
                        if let info {
                            HStack(spacing: 10) {
                                Text(info.monogram).font(.system(size: 14 * textScale, weight: .bold)).foregroundStyle(.white)
                                    .frame(width: 32, height: 32)
                                    .background(WinnelStyle.linkTint(index: info.tintIndex), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(info.displayHost).font(.system(size: 14 * textScale, weight: .semibold))
                                    Text(info.scheme.uppercased()).font(.system(size: 10 * textScale, weight: .semibold)).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Text(WinnelStyle.displayText(displayRaw)).font(.system(size: 12 * textScale, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        if isTruncated {
                            Text(String(localized: "Showing a bounded URL excerpt. Copy and Open use the complete captured URL.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                        }
                        if let linkAction, let onOpenLink {
                            Button { onOpenLink() } label: {
                                Label(linkAction == .mail ? String(localized: "Open in Mail", bundle: L10n.bundle) : String(localized: "Open in Browser", bundle: L10n.bundle), systemImage: "arrow.up.right")
                            }.controlSize(.small)
                        }
                    }
                } else {
                    let excerpt = payload.boundedPlainText()
                    if let text = excerpt?.text, excerpt?.isTruncated == false, let literal = ColorLiteral(hexLiteral: text) {
                        VStack(alignment: .leading, spacing: 10) {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(.sRGB, red: literal.red, green: literal.green, blue: literal.blue, opacity: literal.alpha))
                                .frame(maxWidth: .infinity).frame(height: 76)
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.secondary.opacity(0.3), lineWidth: 0.5))
                                .accessibilityLabel(String(localized: "Color swatch for \(literal.hexString)", bundle: L10n.bundle))
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(ColorFormat.allCases, id: \.self) { format in
                                    let value = literal.formatted(format)
                                    HStack(spacing: 8) {
                                        Text(format.label).font(.system(size: 10.5 * textScale, weight: .semibold)).foregroundStyle(.secondary).frame(width: 38, alignment: .leading)
                                        Text(value).font(.system(size: 11.5 * textScale, design: .monospaced)).textSelection(.enabled).lineLimit(1)
                                        Spacer(minLength: 4)
                                        if let onCopyColorFormat {
                                            Button { onCopyColorFormat(format) } label: {
                                                Image(systemName: "doc.on.doc").font(.system(size: 11))
                                            }
                                            .buttonStyle(.borderless)
                                            .help(String(localized: "Copy \(format.label)", bundle: L10n.bundle))
                                            .accessibilityLabel(String(localized: "Copy \(format.label) \(value)", bundle: L10n.bundle))
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        let rawText = excerpt?.text ?? item.textPreview
                        if let htmlResult = precomputedSafeHTML, htmlResult.isHTML {
                            SafeHTMLPreviewView(
                                rendered: htmlResult,
                                precomputedSourceHighlight: precomputedCodeHighlight,
                                textScale: textScale,
                                sourceTruncated: excerpt?.isTruncated == true,
                                onCopyAsCodeBlock: onCopyAsCodeBlock
                            )
                            .id(item.id)
                        } else if precomputedSafeHTML == nil && precomputedCodeHighlight == nil && rawText.utf8.count <= 4_096 && SafeHTMLPreview.looksLikeHTML(rawText) {
                            SafeHTMLPreviewView(
                                rendered: SafeHTMLPreview.render(rawText),
                                precomputedSourceHighlight: nil,
                                textScale: textScale,
                                sourceTruncated: excerpt?.isTruncated == true,
                                onCopyAsCodeBlock: onCopyAsCodeBlock
                            )
                            .id(item.id)
                        } else if let highlighted = precomputedCodeHighlight ?? (rawText.utf8.count <= 4_096 ? CodeHighlighter.highlight(rawText) : nil),
                                  highlighted.isLikelyCode {
                            CodeHighlightedTextView(
                                result: highlighted,
                                textScale: textScale,
                                sourceTruncated: excerpt?.isTruncated == true,
                                onCopyAsCodeBlock: onCopyAsCodeBlock
                            )
                        } else {
                            // Enforce the 32 KiB post-escape display ceiling on plain-text previews without heavy body tokenization.
                            let bounded = precomputedCodeHighlight.map { ($0.displayText, $0.isTruncated) }
                                ?? {
                                    let res = DisplayTextSanitizer.boundedEscaped(rawText, maxUTF8Bytes: CodeHighlighter.maxDisplayUTF8Bytes)
                                    return (res.text, res.isTruncated)
                                }()
                            Text(bounded.0).font(.system(size: 13 * textScale)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            if bounded.1 || excerpt?.isTruncated == true {
                                Text(String(localized: "Showing a bounded text excerpt. Copy and Export still use the complete captured content.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if item.canRunOCR {
                    ocrControlsSection
                }
            }
        } else { ProgressView(String(localized: "Loading preview…", bundle: L10n.bundle)) }
    }

    @ViewBuilder private var ocrControlsSection: some View {
        if onExtractOCR != nil || onCopyOCRText != nil || (recognizedOCRText?.isEmpty == false) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if let onExtractOCR {
                        Button { onExtractOCR() } label: {
                            Label(
                                isExtractingOCR
                                    ? String(localized: "Extracting Text…", bundle: L10n.bundle)
                                    : String(localized: "Extract Text", bundle: L10n.bundle),
                                systemImage: "text.viewfinder"
                            )
                        }
                        .controlSize(.small)
                        .disabled(isExtractingOCR)
                    }
                    if let onCopyOCRText {
                        Button { onCopyOCRText() } label: {
                            Label(String(localized: "Copy Text from Image", bundle: L10n.bundle), systemImage: "doc.on.doc")
                        }
                        .controlSize(.small)
                        .disabled(isExtractingOCR)
                    }
                    if let ocr = recognizedOCRText, !ocr.isEmpty, let onSaveOCRAsClip {
                        Button { onSaveOCRAsClip(ocr) } label: {
                            Label(String(localized: "Save as Clip", bundle: L10n.bundle), systemImage: "plus.rectangle.on.rectangle")
                        }
                        .controlSize(.small)
                        .disabled(isExtractingOCR)
                    }
                }
                if let ocr = recognizedOCRText, !ocr.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "Recognized text (on-device)", bundle: L10n.bundle))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(WinnelStyle.displayText(ocr))
                            .font(.system(size: 12 * textScale))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(WinnelStyle.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
        }
    }
}

/// Safe zero-WebKit lexical syntax-highlighted text view using O(N) AttributedString segment appending.
struct CodeHighlightedTextView: View {
    let result: CodeHighlightResult
    var textScale: CGFloat = 1.0
    var sourceTruncated: Bool = false
    var onCopyAsCodeBlock: (() -> Void)? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(result.language.displayName, systemImage: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 10.5 * textScale, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let onCopyAsCodeBlock {
                    Button(action: onCopyAsCodeBlock) {
                        Label(String(localized: "Copy as Code Block", bundle: L10n.bundle), systemImage: "curlybraces")
                    }
                    .controlSize(.small)
                }
            }
            Text(attributedCode())
                .font(.system(size: 12 * textScale, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(WinnelStyle.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            if result.isTruncated || sourceTruncated {
                Text(String(localized: "Showing a bounded 32 KiB highlighted preview. Copy and Copy as Code Block use the complete captured content.", bundle: L10n.bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Appends each token segment once in O(N) time — avoiding quadratic AttributedString range lookups.
    private func attributedCode() -> AttributedString {
        var out = AttributedString()
        let text = result.displayText
        for token in result.tokens {
            var segment = AttributedString(String(text[token.range]))
            segment.foregroundColor = color(for: token.kind)
            if token.kind == .keyword {
                segment.font = .system(size: 12 * textScale, weight: .semibold, design: .monospaced)
            }
            out.append(segment)
        }
        return out
    }

    private func color(for kind: CodeTokenKind) -> Color {
        let dark = scheme == .dark
        switch kind {
        case .plain, .punctuation: return .primary
        case .keyword: return dark ? Color(red: 0.99, green: 0.45, blue: 0.65) : Color(red: 0.68, green: 0.14, blue: 0.45)
        case .string: return dark ? Color(red: 0.99, green: 0.55, blue: 0.42) : Color(red: 0.77, green: 0.18, blue: 0.10)
        case .number: return dark ? Color(red: 0.82, green: 0.75, blue: 0.42) : Color(red: 0.11, green: 0.00, blue: 0.81)
        case .comment: return .secondary
        case .typeName: return dark ? Color(red: 0.42, green: 0.82, blue: 0.96) : Color(red: 0.16, green: 0.45, blue: 0.56)
        case .property, .attribute: return dark ? Color(red: 0.62, green: 0.78, blue: 0.99) : Color(red: 0.25, green: 0.42, blue: 0.62)
        case .tag: return dark ? Color(red: 0.45, green: 0.85, blue: 0.68) : Color(red: 0.13, green: 0.48, blue: 0.34)
        }
    }
}

/// Safe zero-WebKit, zero-JavaScript HTML preview defaulting to highlighted HTML Source so raw
/// plain-text clips (including comments, scripts, styles, or JSX) are always shown honestly as
/// Copy and Paste will deliver them, with an explicit opt-in toggle to inert Safe Text.
struct SafeHTMLPreviewView: View {
    let rendered: SafeHTMLPreviewResult
    var precomputedSourceHighlight: CodeHighlightResult? = nil
    var textScale: CGFloat = 1.0
    var sourceTruncated: Bool = false
    var onCopyAsCodeBlock: (() -> Void)? = nil
    @State private var showSource = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("", selection: $showSource) {
                    Text(String(localized: "HTML Source", bundle: L10n.bundle)).tag(true)
                    Text(String(localized: "Safe Text", bundle: L10n.bundle)).tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel(String(localized: "HTML preview mode", bundle: L10n.bundle))
                .frame(maxWidth: 190)
                Spacer()
                if let onCopyAsCodeBlock {
                    Button(action: onCopyAsCodeBlock) {
                        Label(String(localized: "Copy as Code Block", bundle: L10n.bundle), systemImage: "curlybraces")
                    }
                    .controlSize(.small)
                }
            }
            if showSource {
                CodeHighlightedTextView(
                    result: precomputedSourceHighlight ?? CodeHighlighter.highlight(rendered.sourceSnippet, language: .html),
                    textScale: textScale,
                    sourceTruncated: sourceTruncated || rendered.isTruncated,
                    onCopyAsCodeBlock: nil
                )
            } else {
                Text(rendered.plainText.isEmpty
                     ? String(localized: "No visible text in this HTML snippet.", bundle: L10n.bundle)
                     : rendered.plainText)
                    .font(.system(size: 13 * textScale))
                    .foregroundStyle(rendered.plainText.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(WinnelStyle.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(
                    rendered.droppedHiddenContent
                        ? String(localized: "Some content (tags, comments, scripts or styles) is hidden in Safe Text view. Copy and Paste use the complete raw text.", bundle: L10n.bundle)
                        : String(localized: "HTML tags are hidden in Safe Text view. Copy and Paste use the complete raw text.", bundle: L10n.bundle)
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                if rendered.isTruncated || sourceTruncated {
                    Text(String(localized: "Showing a bounded HTML text preview. Copy and Export still use the complete captured content.", bundle: L10n.bundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(String(localized: "Inert offline HTML preview. Scripts, styles and remote content are never executed or loaded.", bundle: L10n.bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
