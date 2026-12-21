import SwiftUI
import WinnelCore

/// Supaste-inspired, type-tailored visual card for both the Quick Palette grid and the Full Library.
/// Renders edge-to-edge image thumbnails, full-bleed color cards with WCAG-composited contrast,
/// styled local-only link cards, Finder UTType file cards, and clean multi-line text cards.
struct ClipCardView: View {
    let item: ClipboardItem
    var query = ""
    let isSelected: Bool
    var isRecentlyCopied = false
    var selectionOrder: Int? = nil
    var stackPosition: Int? = nil
    var shortcutNumber: Int? = nil
    var hasAssociatedLink = false
    var allowsMultiSelection = true
    var canLoadThumbnail = true
    var textScale: CGFloat = 1.0
    var plainTextByDefault = false
    var thumbnail: NSImage? = nil
    var height: CGFloat = 132
    var onRequestThumbnail: (() -> Void)? = nil
    var onSelect: (_ extendSelection: Bool) -> Void
    var onActivate: () -> Void
    var onCopy: (() -> Void)? = nil
    var onPreview: () -> Void
    var onTogglePin: () -> Void
    var onDelete: () -> Void
    var onCopyPlainText: (() -> Void)? = nil
    var onCopyOriginalFormat: (() -> Void)? = nil
    var onCopyTransform: ((TextTransform) -> Void)? = nil
    var transformChains: [SavedTransformChain] = []
    var onCopyTransformChain: ((UUID) -> Void)? = nil
    var matchedInOCR = false
    var onExtractOCR: (() -> Void)? = nil
    var onCopyOCRText: (() -> Void)? = nil
    var onCopyAndPin: (() -> Void)? = nil
    var onCopyAndDelete: (() -> Void)? = nil
    var onCopyAsCodeBlock: (() -> Void)? = nil
    var onAddToDropShelf: (() -> Void)? = nil
    var onEditAnnotations: (() -> Void)? = nil
    var stacks: [SavedStack] = []
    var onAddToStack: ((UUID) -> Void)? = nil

    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var colorLiteral: ColorLiteral? {
        guard [.text, .richText].contains(item.kind) else { return nil }
        return ColorLiteral(hexLiteral: item.textPreview)
    }
    private var linkInfo: LocalLinkInfo? {
        guard item.kind == .url, let url = item.explicitURL else { return nil }
        return LocalLinkInfo(rawString: url)
    }

    private var autoCopiesAsPlainText: Bool {
        guard plainTextByDefault else { return false }
        switch item.kind {
        case .text, .richText: return item.hasEmbeddedImage != true
        case .url: return item.hasEmbeddedImage == false
        case .image, .files: return false
        }
    }

    var body: some View {
        ZStack {
            cardBackground
            cardContent
            topOverlays
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isSelected ? WinnelStyle.accent : (contrast == .increased ? Color.primary.opacity(0.45) : WinnelStyle.cardBorder(for: scheme)),
                    lineWidth: isSelected ? (contrast == .increased ? 2.5 : 2) : (contrast == .increased ? 1.25 : 0.75)
                )
        )
        .shadow(color: Color.black.opacity(scheme == .dark ? (isSelected ? 0.35 : 0.22) : (isSelected ? 0.12 : 0.05)), radius: isSelected ? 6 : 2, y: 1)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) { onActivate() }
        .onTapGesture(count: 1) {
            let extend = NSEvent.modifierFlags.contains(.command)
            onSelect(extend)
        }
        .onAppear {
            if item.kind == .image && canLoadThumbnail { onRequestThumbnail?() }
        }
        .onChange(of: canLoadThumbnail) { _, allowed in
            if allowed && item.kind == .image && thumbnail == nil { onRequestThumbnail?() }
        }
        .onChange(of: isHovered) { _, hovered in
            if hovered && item.kind == .image && canLoadThumbnail { onRequestThumbnail?() }
        }
        .onChange(of: isSelected) { _, selected in
            if selected && item.kind == .image && canLoadThumbnail { onRequestThumbnail?() }
        }
        .contextMenu { contextMenuItems }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint(allowsMultiSelection ? String(localized: "Double-click or press Return to copy. Use actions to preview, pin, add to selection or delete.", bundle: L10n.bundle) : String(localized: "Click to inspect or double-click to copy. Use actions to preview, pin or delete.", bundle: L10n.bundle))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityActions {
            Button(autoCopiesAsPlainText ? String(localized: "Copy as Plain Text", bundle: L10n.bundle) : String(localized: "Copy", bundle: L10n.bundle)) { (onCopy ?? onActivate)() }
            if autoCopiesAsPlainText, let onCopyOriginalFormat {
                Button(String(localized: "Copy Original Format", bundle: L10n.bundle)) { onCopyOriginalFormat() }
            }
            if let onCopyAndPin {
                Button(String(localized: "Copy & Pin", bundle: L10n.bundle)) { onCopyAndPin() }
            }
            if let onCopyAndDelete {
                Button(String(localized: "Copy & Delete", bundle: L10n.bundle)) { onCopyAndDelete() }
            }
            if !autoCopiesAsPlainText, let onCopyPlainText, [.text, .richText, .url].contains(item.kind) {
                Button(String(localized: "Copy as Plain Text", bundle: L10n.bundle)) { onCopyPlainText() }
            }
            if let onEditAnnotations {
                Button(String(localized: "Edit Note & Tags…", bundle: L10n.bundle)) { onEditAnnotations() }
            }
            Button(String(localized: "Preview", bundle: L10n.bundle)) { onPreview() }
            if allowsMultiSelection {
                Button(isSelected ? String(localized: "Remove from Selection", bundle: L10n.bundle) : String(localized: "Add to Selection", bundle: L10n.bundle)) { onSelect(true) }
            }
            Button(item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle)) { onTogglePin() }
            Button(String(localized: "Delete Everywhere…", bundle: L10n.bundle)) { onDelete() }
        }
    }

    // MARK: Card Background

    @ViewBuilder private var cardBackground: some View {
        if let literal = colorLiteral {
            ZStack {
                WinnelStyle.cardSurface(for: scheme)
                Color(.sRGB, red: literal.red, green: literal.green, blue: literal.blue, opacity: literal.alpha)
            }
        } else if item.kind == .image, let thumbnail {
            ZStack {
                Color.black
                GeometryReader { geo in
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            }
        } else if let info = linkInfo {
            let tint = WinnelStyle.linkTint(index: info.tintIndex)
            ZStack {
                WinnelStyle.cardSurface(for: scheme)
                LinearGradient(colors: [tint.opacity(scheme == .dark ? 0.16 : 0.10), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        } else {
            WinnelStyle.cardSurface(for: scheme)
        }
    }

    // MARK: Type-Specific Content

    @ViewBuilder private var cardContent: some View {
        if let literal = colorLiteral {
            colorCardContent(literal)
        } else if item.kind == .image {
            imageCardContent
        } else if let info = linkInfo {
            linkCardContent(info)
        } else if item.kind == .files {
            fileCardContent
        } else {
            textCardContent
        }
    }

    private func colorCardContent(_ literal: ColorLiteral) -> some View {
        let bgR = scheme == .dark ? 0.118 : 1.0
        let bgG = scheme == .dark ? 0.118 : 1.0
        let bgB = scheme == .dark ? 0.133 : 1.0
        let darkText = literal.prefersDarkForeground(overRed: bgR, green: bgG, blue: bgB)
        let labelColor: Color = darkText ? Color(red: 0.07, green: 0.07, blue: 0.09) : .white
        return VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 8)
            VStack(alignment: .leading, spacing: 4) {
                if let title = item.title, !title.isEmpty {
                    Text(WinnelStyle.highlighted(WinnelStyle.displayText(title), query: query, font: .system(size: 12.5, weight: .semibold)))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(labelColor)
                        .lineLimit(1)
                }
                Text(literal.hexString)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(labelColor)
                    .lineLimit(1)
                if item.hasAnnotations {
                    ItemAnnotationChipsView(item: item, overDarkScrim: !darkText, maxTags: 2)
                }
                cardFooter(overDarkScrim: !darkText, secondaryTint: labelColor.opacity(0.75))
            }
            .padding(.horizontal, 11).padding(.bottom, 10).padding(.top, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                LinearGradient(
                    colors: [.clear, (darkText ? Color.white : Color.black).opacity(0.24)],
                    startPoint: .top, endPoint: .bottom
                )
            )
        }
    }

    private var imageCardContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if thumbnail == nil {
                Spacer(minLength: 6)
                VStack(spacing: 5) {
                    Image(systemName: "photo").font(.system(size: 22, weight: .light)).foregroundStyle(.secondary)
                    if let title = item.title, !title.isEmpty {
                        Text(WinnelStyle.highlighted(WinnelStyle.displayText(title), query: query, font: .system(size: 11.5, weight: .semibold)))
                            .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                    }
                    Text(WinnelStyle.displayText(item.textPreview)).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                Spacer(minLength: 4)
                cardFooter(overDarkScrim: false, trailingDetail: WinnelStyle.bytes(item.payloadByteCount))
                    .padding(.horizontal, 11).padding(.bottom, 9)
            } else {
                Spacer(minLength: 8)
                VStack(alignment: .leading, spacing: 3) {
                    Text(WinnelStyle.displayText(item.title?.isEmpty == false ? item.title! : item.textPreview))
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white).lineLimit(1)
                    if item.hasAnnotations {
                        ItemAnnotationChipsView(item: item, overDarkScrim: true, maxTags: 2)
                    }
                    cardFooter(overDarkScrim: true, trailingDetail: WinnelStyle.bytes(item.payloadByteCount))
                }
                .padding(.horizontal, 10).padding(.bottom, 9).padding(.top, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    LinearGradient(colors: [.clear, Color.black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
                )
            }
        }
    }

    private func linkCardContent(_ info: LocalLinkInfo) -> some View {
        let tint = WinnelStyle.linkTint(index: info.tintIndex)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(info.monogram)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    if let title = item.title, !title.isEmpty {
                        Text(WinnelStyle.highlighted(WinnelStyle.displayText(title), query: query, font: .system(size: 12.5, weight: .semibold)))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    Text(info.displayHost)
                        .font(.system(size: item.title?.isEmpty == false ? 11.5 : 13.5, weight: item.title?.isEmpty == false ? .medium : .semibold))
                        .foregroundStyle(item.title?.isEmpty == false ? .secondary : .primary)
                        .lineLimit(1)
                }
            }
            Text(WinnelStyle.highlighted(WinnelStyle.displayText(info.displayPath.isEmpty ? (item.explicitURL ?? item.textPreview) : info.displayPath), query: query, font: .system(size: 11.5)))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(item.hasAnnotations ? 1 : 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if item.hasAnnotations {
                ItemAnnotationChipsView(item: item, maxTags: 2)
            }
            cardFooter(overDarkScrim: false)
        }
        .padding(.horizontal, 12).padding(.top, topContentInset).padding(.bottom, 9)
    }

    private var fileCardContent: some View {
        let displayName = WinnelStyle.displayText(item.textPreview.isEmpty ? item.kind.label : item.textPreview)
        let firstFilename = displayName.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? displayName
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 9) {
                Image(nsImage: LocalIconCache.shared.fileIcon(displayName: firstFilename))
                    .resizable().interpolation(.high).scaledToFit()
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    if let title = item.title, !title.isEmpty {
                        Text(WinnelStyle.highlighted(WinnelStyle.displayText(title), query: query, font: .system(size: 12.5, weight: .semibold)))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    Text(WinnelStyle.highlighted(displayName, query: query, font: .system(size: item.title?.isEmpty == false ? 11.5 : 12.5, weight: item.title?.isEmpty == false ? .regular : .semibold)))
                        .font(.system(size: item.title?.isEmpty == false ? 11.5 : 12.5, weight: item.title?.isEmpty == false ? .regular : .semibold))
                        .foregroundStyle(item.title?.isEmpty == false ? .secondary : .primary)
                        .lineLimit(item.title?.isEmpty == false ? 1 : 2)
                    Text(String(localized: "File reference", bundle: L10n.bundle))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if item.hasAnnotations {
                ItemAnnotationChipsView(item: item, maxTags: 2)
            }
            cardFooter(overDarkScrim: false, trailingDetail: WinnelStyle.bytes(item.payloadByteCount))
        }
        .padding(.horizontal, 12).padding(.top, topContentInset).padding(.bottom, 9)
    }

    private var textCardContent: some View {
        let hasTitle = item.title?.isEmpty == false
        return VStack(alignment: .leading, spacing: hasTitle ? 4 : 6) {
            if let title = item.title, !title.isEmpty {
                Text(WinnelStyle.highlighted(WinnelStyle.displayText(title), query: query, font: .system(size: 12.5 * textScale, weight: .semibold)))
                    .font(.system(size: 12.5 * textScale, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            Text(WinnelStyle.highlighted(WinnelStyle.displayText(item.textPreview.isEmpty ? item.kind.label : item.textPreview), query: query, font: .system(size: (hasTitle ? 11.5 : 12.5) * textScale)))
                .font(.system(size: (hasTitle ? 11.5 : 12.5) * textScale))
                .foregroundStyle(hasTitle ? .secondary : .primary)
                .lineSpacing(2)
                .lineLimit(hasTitle ? (item.hasAnnotations ? 2 : 3) : (item.hasAnnotations ? (height > 140 ? 3 : 2) : (height > 140 ? 4 : 3)))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if item.hasAnnotations {
                ItemAnnotationChipsView(item: item, maxTags: 2)
            }
            cardFooter(overDarkScrim: false, trailingDetail: item.kind == .richText ? String(localized: "Rich", bundle: L10n.bundle) : nil)
        }
        .padding(.horizontal, 12).padding(.top, topContentInset).padding(.bottom, 9)
    }

    private var topContentInset: CGFloat {
        (stackPosition != nil || selectionOrder != nil || isRecentlyCopied) ? 28 : 12
    }

    private func cardFooter(overDarkScrim: Bool, secondaryTint: Color? = nil, trailingDetail: String? = nil) -> some View {
        let fg = secondaryTint ?? (overDarkScrim ? Color.white.opacity(0.82) : Color.secondary)
        return HStack(spacing: 5) {
            SourceAppIconView(source: item.source, size: 14)
            TimelineView(.everyMinute) { context in
                Text(WinnelStyle.age(item.copiedAt, now: context.date))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(fg)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if hasAssociatedLink {
                Image(systemName: "link").font(.system(size: 10)).foregroundStyle(fg)
            }
            if let shortcutNumber, (1...9).contains(shortcutNumber) {
                Text(verbatim: "⌘\(shortcutNumber)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(overDarkScrim ? .white : .secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background((overDarkScrim ? Color.black.opacity(0.5) : Color.primary.opacity(0.08)), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else if let trailingDetail {
                Text(trailingDetail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(fg)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
    }

    // MARK: Top Badges & Hover Actions

    private var topOverlays: some View {
        VStack {
            HStack(spacing: 5) {
                if isRecentlyCopied {
                    Label(String(localized: "Copied", bundle: L10n.bundle), systemImage: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.black.opacity(0.76), in: Capsule())
                } else if matchedInOCR {
                    Label(String(localized: "Matched in image text", bundle: L10n.bundle), systemImage: "text.viewfinder")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.black.opacity(0.76), in: Capsule())
                } else if let selectionOrder {
                    Text(verbatim: "\(selectionOrder)")
                        .font(.system(size: 10.5, weight: .bold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .frame(minWidth: 20, minHeight: 20)
                        .background(WinnelStyle.accent, in: Circle())
                } else if let stackPosition {
                    Text(verbatim: "\(stackPosition)")
                        .font(.system(size: 10.5, weight: .bold)).monospacedDigit()
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .frame(minWidth: 19, minHeight: 19).padding(.horizontal, 2)
                        .background(isSelected ? AnyShapeStyle(WinnelStyle.accent) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
                }
                Spacer(minLength: 4)
                if isHovered {
                    HStack(spacing: 4) {
                        cardMiniButton(symbol: "eye", label: String(localized: "Preview", bundle: L10n.bundle), action: onPreview)
                        cardMiniButton(symbol: item.isPinned ? "pin.fill" : "pin", label: item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle), active: item.isPinned, action: onTogglePin)
                        cardMiniButton(symbol: "trash", label: String(localized: "Delete Everywhere…", bundle: L10n.bundle), action: onDelete)
                    }
                } else if item.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(item.kind == .image && thumbnail != nil ? .white : .secondary)
                        .padding(5)
                        .background((item.kind == .image && thumbnail != nil ? Color.black.opacity(0.45) : Color.clear), in: Circle())
                }
            }
            .padding(8)
            Spacer()
        }
    }

    private func cardMiniButton(symbol: String, label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(active ? WinnelStyle.accent : .white)
                .frame(width: 22, height: 22)
                .background(Color.black.opacity(0.68), in: Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    // MARK: Context Menu & Accessibility

    @ViewBuilder private var contextMenuItems: some View {
        Button(autoCopiesAsPlainText ? String(localized: "Copy as Plain Text", bundle: L10n.bundle) : String(localized: "Copy", bundle: L10n.bundle)) { (onCopy ?? onActivate)() }
        if autoCopiesAsPlainText, let onCopyOriginalFormat {
            Button(String(localized: "Copy Original Format", bundle: L10n.bundle)) { onCopyOriginalFormat() }
        }
        if let onCopyAndPin {
            Button(String(localized: "Copy & Pin", bundle: L10n.bundle)) { onCopyAndPin() }
        }
        if let onCopyAndDelete {
            Button(String(localized: "Copy & Delete", bundle: L10n.bundle)) { onCopyAndDelete() }
        }
        if !autoCopiesAsPlainText, let onCopyPlainText, [.text, .richText, .url].contains(item.kind) {
            Button(String(localized: "Copy as Plain Text", bundle: L10n.bundle)) { onCopyPlainText() }
        }
        if let onCopyAsCodeBlock {
            Button(String(localized: "Copy as Code Block", bundle: L10n.bundle)) { onCopyAsCodeBlock() }
        }
        if let onCopyTransform, [.text, .richText, .url].contains(item.kind) {
            Menu(String(localized: "Copy Transformed", bundle: L10n.bundle)) {
                GroupedTransformMenuItems(onSelect: onCopyTransform)
                let runnableChains = transformChains.filter { $0.resolvedSteps != nil }
                if let onCopyTransformChain, !runnableChains.isEmpty {
                    Divider()
                    Section(String(localized: "Saved Chains", bundle: L10n.bundle)) {
                        ForEach(runnableChains) { chain in
                            Button(chain.name) { onCopyTransformChain(chain.id) }
                        }
                    }
                }
            }
        }
        if item.canRunOCR {
            if let onExtractOCR {
                Button(String(localized: "Extract Text", bundle: L10n.bundle)) { onExtractOCR() }
            }
            if let onCopyOCRText {
                Button(String(localized: "Copy Text from Image", bundle: L10n.bundle)) { onCopyOCRText() }
            }
        }
        Button(String(localized: "Preview", bundle: L10n.bundle)) { onPreview() }
        Divider()
        if let onEditAnnotations {
            Button(String(localized: "Edit Note & Tags…", bundle: L10n.bundle)) { onEditAnnotations() }
        }
        Button(item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle)) { onTogglePin() }
        if let onAddToStack, !stacks.isEmpty {
            Menu(String(localized: "Add to Stack", bundle: L10n.bundle)) {
                ForEach(stacks) { stack in
                    Button(stack.name) { onAddToStack(stack.id) }
                }
            }
        }
        if let onAddToDropShelf {
            Button(String(localized: "Add to Drop Shelf", bundle: L10n.bundle)) { onAddToDropShelf() }
        }
        Divider()
        Button(String(localized: "Delete Everywhere…", bundle: L10n.bundle), role: .destructive) { onDelete() }
    }

    private var accessibilityLabelText: String {
        let sourceName = item.source.name ?? String(localized: "Unknown source", bundle: L10n.bundle)
        let source = item.source.confidence == .inferred ? String(localized: "\(sourceName) (inferred)", bundle: L10n.bundle) : sourceName
        let prefix = stackPosition.map { String(localized: "Item \($0), ", bundle: L10n.bundle) } ?? ""
        let pinned = item.isPinned ? String(localized: ", Pinned", bundle: L10n.bundle) : ""
        let titlePart = item.title.flatMap { $0.isEmpty ? nil : "\(WinnelStyle.displayText($0)), " } ?? ""
        let notePart = item.note.flatMap { $0.isEmpty ? nil : String(localized: ", Note: \(WinnelStyle.displayText(String($0.prefix(120))))", bundle: L10n.bundle) } ?? ""
        let tagsPart = item.effectiveTags.isEmpty ? "" : String(localized: ", Tags: \(item.effectiveTags.map { "#\($0)" }.joined(separator: ", "))", bundle: L10n.bundle)
        let ocrMatchPart = matchedInOCR ? String(localized: ", Matched in image text", bundle: L10n.bundle) : ""
        let preview = WinnelStyle.displayText(item.textPreview.isEmpty ? item.kind.label : item.textPreview)
        return "\(prefix)\(titlePart)\(item.kind.label): \(preview). \(source), \(WinnelStyle.age(item.copiedAt))\(pinned)\(notePart)\(tagsPart)\(ocrMatchPart)"
    }
}
