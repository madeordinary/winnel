import SwiftUI
import WinnelCore

struct ItemSheetTarget: Identifiable, Equatable {
    let id: UUID
}

enum SnippetSheetTarget: Identifiable, Equatable {
    case create
    case edit(UUID)

    var id: String {
        switch self {
        case .create: return "create"
        case .edit(let uuid): return uuid.uuidString
        }
    }
}

/// Reusable grouped submenu items for deterministic Wave 1 plain-text transforms.
struct GroupedTransformMenuItems: View {
    let onSelect: (TextTransform) -> Void

    var body: some View {
        ForEach(TextTransformGroup.allCases, id: \.self) { group in
            Menu(group.label) {
                ForEach(TextTransform.transforms(in: group), id: \.self) { transform in
                    Button(transform.label) { onSelect(transform) }
                }
            }
        }
    }
}

/// Compact read-only indicator strip for item notes and tags on cards and rows.
struct ItemAnnotationChipsView: View {
    let item: ClipboardItem
    var overDarkScrim = false
    var maxTags = 2

    var body: some View {
        if item.hasAnnotations {
            HStack(spacing: 4) {
                if let note = item.note, !note.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "note.text")
                            .font(.system(size: 9, weight: .semibold))
                            .accessibilityHidden(true)
                        Text(WinnelStyle.displayText(note))
                            .lineLimit(1)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(overDarkScrim ? Color.white.opacity(0.92) : Color.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(
                        overDarkScrim ? Color.black.opacity(0.42) : Color.primary.opacity(0.065),
                        in: Capsule()
                    )
                    .frame(maxWidth: 110, alignment: .leading)
                }
                let tags = item.effectiveTags
                ForEach(Array(tags.prefix(maxTags)), id: \.self) { tag in
                    Text(verbatim: "#\(tag)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(overDarkScrim ? Color.white : WinnelStyle.accent)
                        .lineLimit(1)
                        .padding(.horizontal, 5.5).padding(.vertical, 1.5)
                        .background(
                            overDarkScrim ? Color.black.opacity(0.45) : WinnelStyle.accent.opacity(0.13),
                            in: Capsule()
                        )
                }
                if tags.count > maxTags {
                    Text(verbatim: "+\(tags.count - maxTags)")
                        .font(.system(size: 9.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(overDarkScrim ? Color.white.opacity(0.85) : Color.secondary)
                }
            }
        }
    }
}

/// Explicit-Save editor for an item's encrypted custom title, note, and tags.
/// Snapshots the opening baseline on appear, rejects stale concurrent overwrites,
/// preserves retention semantics without silently pinning, and dismisses on lock/reset/shutdown.
struct AnnotationEditorSheet: View {
    @ObservedObject var model: AppModel
    let itemID: UUID
    @Environment(\.dismiss) private var dismiss

    @State private var titleText = ""
    @State private var noteText = ""
    @State private var tagInput = ""
    @State private var openingTitle: String? = nil
    @State private var openingNote: String? = nil
    @State private var openingTags: [String]? = nil
    @State private var initialized = false
    @State private var saving = false
    @State private var errorMessage: String? = nil
    @FocusState private var titleFocused: Bool

    private var liveItem: ClipboardItem? {
        model.indexCache.itemsByID[itemID] ?? model.state.items.first { $0.id == itemID }
    }
    private var titleByteCount: Int {
        titleText.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
    }
    private var titleIsValid: Bool {
        (try? ClipboardAnnotationPolicy.normalizeTitle(titleText)) != nil || titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var noteByteCount: Int {
        noteText.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
    }
    private var parsedTagPreview: Result<[String], Error> {
        do {
            let parsed = try ClipboardAnnotationPolicy.parseTagInput(tagInput) ?? []
            return .success(parsed)
        } catch {
            return .failure(error)
        }
    }
    private var canSave: Bool {
        guard liveItem != nil, !saving, !model.editsLocked else { return false }
        guard titleIsValid, titleByteCount <= ClipboardAnnotationPolicy.maxItemTitleUTF8Bytes else { return false }
        guard noteByteCount <= ClipboardAnnotationPolicy.maxNoteUTF8Bytes else { return false }
        if case .failure = parsedTagPreview { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WinnelSectionHeader(
                title: String(localized: "Edit Title, Note & Tags", bundle: L10n.bundle),
                subtitle: String(localized: "Titles, notes and tags stay encrypted locally and are searchable with text or #tag.", bundle: L10n.bundle),
                symbol: "tag"
            )

            if let item = liveItem {
                if !model.state.isSaved(item.id) {
                    HStack(spacing: 10) {
                        Image(systemName: "clock")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(String(localized: "This recent item expires under your retention rules. Adding a title, note or tag does not pin it automatically.", bundle: L10n.bundle))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button(String(localized: "Pin Item", bundle: L10n.bundle)) {
                            model.pinItem(item.id)
                        }
                        .controlSize(.small)
                        .disabled(saving)
                    }
                    .padding(10)
                    .background(WinnelStyle.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(String(localized: "Title (optional)", bundle: L10n.bundle)).font(.headline)
                        Spacer()
                        Text(String(localized: "\(titleByteCount) / \(ClipboardAnnotationPolicy.maxItemTitleUTF8Bytes) bytes", bundle: L10n.bundle))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(titleByteCount > ClipboardAnnotationPolicy.maxItemTitleUTF8Bytes || !titleIsValid ? .red : .secondary)
                    }
                    TextField(
                        text: $titleText,
                        prompt: Text(String(localized: "Short custom label for quick search", bundle: L10n.bundle))
                    ) {
                        Text(String(localized: "Item title", bundle: L10n.bundle))
                    }
                    .textFieldStyle(.roundedBorder)
                    .focused($titleFocused)
                    .disabled(saving)
                    .accessibilityLabel(String(localized: "Item title", bundle: L10n.bundle))
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(String(localized: "Note", bundle: L10n.bundle)).font(.headline)
                        Spacer()
                        Text(String(localized: "\(noteByteCount) / \(ClipboardAnnotationPolicy.maxNoteUTF8Bytes) bytes", bundle: L10n.bundle))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(noteByteCount > ClipboardAnnotationPolicy.maxNoteUTF8Bytes ? .red : .secondary)
                    }
                    TextEditor(text: $noteText)
                        .font(.body)
                        .disabled(saving)
                        .frame(minHeight: 86, maxHeight: 130)
                        .padding(6)
                        .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WinnelStyle.paperEdge, lineWidth: 0.75))
                        .accessibilityLabel(String(localized: "Item note", bundle: L10n.bundle))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "Tags", bundle: L10n.bundle)).font(.headline)
                    TextField(
                        text: $tagInput,
                        prompt: Text(String(localized: "work, swift, release-notes", bundle: L10n.bundle))
                    ) {
                        Text(String(localized: "Tags", bundle: L10n.bundle))
                    }
                    .textFieldStyle(.roundedBorder)
                    .disabled(saving)
                    .accessibilityLabel(String(localized: "Item tags, comma separated", bundle: L10n.bundle))
                    Text(String(localized: "Separate tags with commas. Up to 16 tags, 48 bytes each. Spaces become hyphens.", bundle: L10n.bundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    switch parsedTagPreview {
                    case .success(let tags) where !tags.isEmpty:
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(tags, id: \.self) { tag in
                                    Text(verbatim: "#\(tag)")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(WinnelStyle.accent)
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .background(WinnelStyle.accent.opacity(0.14), in: Capsule())
                                }
                            }
                        }
                    case .failure:
                        Text(String(localized: "Tags must be 48 bytes or less, up to 16 total, without # inside a tag name.", bundle: L10n.bundle))
                            .font(.caption)
                            .foregroundStyle(.red)
                    default:
                        EmptyView()
                    }
                }
            } else {
                Label(
                    String(localized: "This item expired or was deleted before changes were saved.", bundle: L10n.bundle),
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.secondary)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if liveItem?.hasAnnotations == true {
                    Button(String(localized: "Clear Details", bundle: L10n.bundle)) {
                        titleText = ""
                        noteText = ""
                        tagInput = ""
                    }
                    .disabled(saving)
                }
                Spacer()
                Button(String(localized: "Cancel", bundle: L10n.bundle)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button(String(localized: "Save", bundle: L10n.bundle)) { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
        .padding(24)
        .frame(minWidth: 460, idealWidth: 490)
        .background(WinnelStyle.canvas)
        .tint(WinnelStyle.accent)
        .interactiveDismissDisabled(saving)
        .onAppear {
            guard !initialized else { return }
            initialized = true
            if let item = liveItem {
                openingTitle = item.title
                openingNote = item.note
                openingTags = item.tags
                titleText = item.title ?? ""
                noteText = item.note ?? ""
                tagInput = item.effectiveTags.joined(separator: ", ")
            }
            titleFocused = true
        }
        .onChange(of: model.editorInvalidationGeneration) { _, _ in
            dismiss()
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        errorMessage = nil
        model.updateItemAnnotations(
            itemID: itemID,
            title: titleText,
            updateTitle: true,
            note: noteText,
            rawTagInput: tagInput,
            expectedTitle: openingTitle,
            expectedNote: openingNote,
            expectedTags: openingTags
        ) { result in
            saving = false
            switch result {
            case .success:
                dismiss()
            case .failure:
                errorMessage = model.status
            }
        }
    }
}

/// Explicit-Save sheet for creating or editing a local quick snippet/template.
struct SnippetEditorSheet: View {
    @ObservedObject var model: AppModel
    let target: SnippetSheetTarget
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var folderText = ""
    @State private var bodyText = ""
    @State private var openingUpdatedAt: Date? = nil
    @State private var initialized = false
    @State private var saving = false
    @State private var errorMessage: String? = nil
    @FocusState private var titleFocused: Bool

    private var editingID: UUID? {
        if case .edit(let id) = target { return id }
        return nil
    }
    private var existingSnippet: SavedSnippet? {
        guard let editingID else { return nil }
        return model.state.effectiveSnippets.first { $0.id == editingID }
    }
    private var titleBytes: Int {
        title.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
    }
    private var folderBytes: Int {
        folderText.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
    }
    private var folderIsValid: Bool {
        folderText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (try? ClipboardAnnotationPolicy.normalizeSnippetFolder(folderText)) != nil
    }
    private var bodyBytes: Int {
        bodyText.utf8.count
    }
    private var canSave: Bool {
        guard !saving, !model.editsLocked else { return false }
        if editingID != nil && existingSnippet == nil { return false }
        return titleBytes > 0
            && titleBytes <= ClipboardAnnotationPolicy.maxSnippetTitleUTF8Bytes
            && folderIsValid
            && folderBytes <= ClipboardAnnotationPolicy.maxSnippetFolderUTF8Bytes
            && !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && bodyBytes <= ClipboardAnnotationPolicy.maxSnippetBodyUTF8Bytes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WinnelSectionHeader(
                title: editingID == nil ? String(localized: "New Snippet", bundle: L10n.bundle) : String(localized: "Edit Snippet", bundle: L10n.bundle),
                subtitle: String(localized: "Reusable local templates that expand only when you explicitly copy them from Winnel.", bundle: L10n.bundle),
                symbol: "doc.text"
            )

            if editingID != nil && existingSnippet == nil {
                Label(
                    String(localized: "This snippet was deleted before changes were saved.", bundle: L10n.bundle),
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(String(localized: "Title", bundle: L10n.bundle)).font(.headline)
                        Spacer()
                        Text(String(localized: "\(titleBytes) / \(ClipboardAnnotationPolicy.maxSnippetTitleUTF8Bytes) bytes", bundle: L10n.bundle))
                            .font(.caption).monospacedDigit()
                            .foregroundStyle(titleBytes > ClipboardAnnotationPolicy.maxSnippetTitleUTF8Bytes ? .red : .secondary)
                    }
                    TextField(
                        text: $title,
                        prompt: Text(String(localized: "e.g. Daily Standup Note", bundle: L10n.bundle))
                    ) {
                        Text(String(localized: "Snippet title", bundle: L10n.bundle))
                    }
                    .textFieldStyle(.roundedBorder)
                    .focused($titleFocused)
                    .disabled(saving)
                    .accessibilityLabel(String(localized: "Snippet title", bundle: L10n.bundle))
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(String(localized: "Folder (optional)", bundle: L10n.bundle)).font(.headline)
                        Spacer()
                        Text(String(localized: "\(folderBytes) / \(ClipboardAnnotationPolicy.maxSnippetFolderUTF8Bytes) bytes", bundle: L10n.bundle))
                            .font(.caption).monospacedDigit()
                            .foregroundStyle(folderBytes > ClipboardAnnotationPolicy.maxSnippetFolderUTF8Bytes || !folderIsValid ? .red : .secondary)
                    }
                    TextField(
                        text: $folderText,
                        prompt: Text(String(localized: "e.g. Work, Support, Release", bundle: L10n.bundle))
                    ) {
                        Text(String(localized: "Snippet folder", bundle: L10n.bundle))
                    }
                    .textFieldStyle(.roundedBorder)
                    .disabled(saving)
                    .accessibilityLabel(String(localized: "Snippet folder", bundle: L10n.bundle))
                    let existingFolders = model.availableSnippetFolders
                    if !existingFolders.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(existingFolders, id: \.self) { folder in
                                    Button(folder) { folderText = folder }
                                        .controlSize(.small)
                                        .disabled(saving)
                                }
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(String(localized: "Template Body", bundle: L10n.bundle)).font(.headline)
                        Spacer()
                        Text(String(localized: "\(bodyBytes) / \(ClipboardAnnotationPolicy.maxSnippetBodyUTF8Bytes) bytes", bundle: L10n.bundle))
                            .font(.caption).monospacedDigit()
                            .foregroundStyle(bodyBytes > ClipboardAnnotationPolicy.maxSnippetBodyUTF8Bytes ? .red : .secondary)
                    }
                    TextEditor(text: $bodyText)
                        .font(.system(.body, design: .monospaced))
                        .disabled(saving)
                        .frame(minHeight: 130, maxHeight: 200)
                        .padding(6)
                        .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WinnelStyle.paperEdge, lineWidth: 0.75))
                        .accessibilityLabel(String(localized: "Snippet template body", bundle: L10n.bundle))

                    HStack(spacing: 6) {
                        Text(String(localized: "Insert:", bundle: L10n.bundle))
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(["{{date}}", "{{time}}", "{{datetime}}", "{{clipboard}}", "{{prompt:Name}}"], id: \.self) { token in
                            Button(token) { bodyText += token }
                                .controlSize(.small)
                                .font(.system(size: 11, design: .monospaced))
                                .disabled(saving)
                        }
                    }

                    Text(String(localized: "No background keystroke expansion. Use {{prompt:Name}} to fill in arguments before copying. {{clipboard}} inserts plain text only, skips private copies, and requires verified capture whenever app exclusions are active.", bundle: L10n.bundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(String(localized: "Cancel", bundle: L10n.bundle)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button(editingID == nil ? String(localized: "Save Snippet", bundle: L10n.bundle) : String(localized: "Update Snippet", bundle: L10n.bundle)) { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
        .padding(24)
        .frame(minWidth: 500, idealWidth: 540)
        .background(WinnelStyle.canvas)
        .tint(WinnelStyle.accent)
        .interactiveDismissDisabled(saving)
        .onAppear {
            guard !initialized else { return }
            initialized = true
            if let existing = existingSnippet {
                title = existing.title
                folderText = existing.folder ?? ""
                bodyText = existing.body
                openingUpdatedAt = existing.updatedAt
            }
            titleFocused = true
        }
        .onChange(of: model.editorInvalidationGeneration) { _, _ in
            dismiss()
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        errorMessage = nil
        if let editingID {
            model.updateSnippet(id: editingID, title: title, body: bodyText, folder: folderText, updateFolder: true, expectedUpdatedAt: openingUpdatedAt) { result in
                saving = false
                switch result {
                case .success: dismiss()
                case .failure: errorMessage = model.status
                }
            }
        } else {
            model.createSnippet(title: title, body: bodyText, folder: folderText) { result in
                saving = false
                switch result {
                case .success: dismiss()
                case .failure: errorMessage = model.status
                }
            }
        }
    }
}

/// Modal fill-in sheet for snippets containing `{{prompt:Name}}` placeholders.
/// Renders single-pass preview locally without reading NSPasteboard until Copy Snippet is pressed.
struct SnippetPromptSheet: View {
    @ObservedObject var model: AppModel
    let request: SnippetPromptRequest
    @Environment(\.dismiss) private var dismiss

    @State private var values: [String: String] = [:]
    @FocusState private var focusedField: String?

    private var usesClipboard: Bool {
        SnippetRenderer.containsClipboardPlaceholder(request.snippet.body)
    }

    private var previewText: String? {
        guard !usesClipboard else { return nil }
        var filled: [String: String] = [:]
        for name in request.promptNames {
            filled[name] = values[name] ?? ""
        }
        return try? SnippetRenderer.render(
            request.snippet.body,
            context: SnippetRenderContext(promptValues: filled)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WinnelSectionHeader(
                title: WinnelStyle.displayText(request.snippet.title),
                subtitle: String(localized: "Fill in the arguments below, then copy the rendered snippet.", bundle: L10n.bundle),
                symbol: "text.insert"
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(request.promptNames, id: \.self) { name in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name).font(.headline)
                            TextField(
                                text: Binding(
                                    get: { values[name] ?? "" },
                                    set: { values[name] = $0 }
                                ),
                                prompt: Text(String(localized: "Enter \(name)", bundle: L10n.bundle))
                            ) {
                                Text(name)
                            }
                            .textFieldStyle(.roundedBorder)
                            .focused($focusedField, equals: name)
                            .onSubmit {
                                if name == request.promptNames.last { submit() }
                                else if let idx = request.promptNames.firstIndex(of: name),
                                        request.promptNames.indices.contains(idx + 1) {
                                    focusedField = request.promptNames[idx + 1]
                                }
                            }
                            .accessibilityLabel(name)
                        }
                    }

                    if let previewText {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(localized: "Preview", bundle: L10n.bundle))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(WinnelStyle.displayText(previewText))
                                .font(.system(.callout, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WinnelStyle.paperEdge, lineWidth: 0.75))
                        }
                    } else if usesClipboard {
                        Text(String(localized: "{{clipboard}} will be read and verified only when you click Copy Snippet.", bundle: L10n.bundle))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxHeight: 280)

            HStack {
                Spacer()
                Button(String(localized: "Cancel", bundle: L10n.bundle)) {
                    model.cancelSnippetPrompt(requestID: request.id)
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(String(localized: "Copy Snippet", bundle: L10n.bundle)) {
                    submit()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(minWidth: 460, idealWidth: 500)
        .background(WinnelStyle.canvas)
        .tint(WinnelStyle.accent)
        .onAppear {
            for name in request.promptNames where values[name] == nil {
                values[name] = ""
            }
            focusedField = request.promptNames.first
        }
        .onChange(of: model.editorInvalidationGeneration) { _, _ in
            model.cancelSnippetPrompt(requestID: request.id)
            dismiss()
        }
        .onDisappear {
            model.cancelSnippetPrompt(requestID: request.id)
        }
    }

    private func submit() {
        var filled: [String: String] = [:]
        for name in request.promptNames {
            filled[name] = values[name] ?? ""
        }
        let submitted = model.submitSnippetPrompt(requestID: request.id, values: filled)
        if !submitted { model.cancelSnippetPrompt(requestID: request.id) }
        dismiss()
    }
}

/// Visual card for a local SavedSnippet in both Palette and Library views.
struct SnippetCardView: View {
    let snippet: SavedSnippet
    var query = ""
    let isSelected: Bool
    var isRecentlyCopied = false
    var shortcutNumber: Int? = nil
    var textScale: CGFloat = 1.0
    var height: CGFloat = 132
    var onSelect: () -> Void
    var onCopy: () -> Void
    var onEdit: () -> Void
    var onDelete: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var usesClipboard: Bool {
        SnippetRenderer.containsClipboardPlaceholder(snippet.body)
    }
    private var hasPrompts: Bool {
        !SnippetRenderer.promptNames(in: snippet.body).isEmpty
    }

    var body: some View {
        ZStack {
            WinnelStyle.cardSurface(for: scheme)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WinnelStyle.accent)
                        .accessibilityHidden(true)
                    Text(WinnelStyle.highlighted(WinnelStyle.displayText(snippet.title), query: query, font: .system(size: 12.5 * textScale, weight: .semibold)))
                        .font(.system(size: 12.5 * textScale, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                Text(WinnelStyle.highlighted(WinnelStyle.displayText(snippet.body), query: query, font: .system(size: 11.5 * textScale, design: .monospaced)))
                    .font(.system(size: 11.5 * textScale, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(height > 140 ? 4 : 3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                HStack(spacing: 5) {
                    if let folder = snippet.folder, !folder.isEmpty {
                        Label(folder, systemImage: "folder")
                            .font(.system(size: 10 * textScale, weight: .medium))
                            .foregroundStyle(WinnelStyle.accent)
                            .lineLimit(1)
                            .padding(.horizontal, 5.5).padding(.vertical, 1.5)
                            .background(WinnelStyle.accent.opacity(0.12), in: Capsule())
                    }
                    if hasPrompts {
                        Label(String(localized: "Prompts", bundle: L10n.bundle), systemImage: "text.insert")
                            .font(.system(size: 10 * textScale, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if usesClipboard {
                        Label(String(localized: "Uses clipboard", bundle: L10n.bundle), systemImage: "clipboard")
                            .font(.system(size: 10 * textScale, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if !hasPrompts && !usesClipboard && snippet.folder == nil {
                        Text(String(localized: "Template", bundle: L10n.bundle))
                            .font(.system(size: 10.5 * textScale, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if let shortcutNumber, (1...9).contains(shortcutNumber) {
                        Text(verbatim: "⌘\(shortcutNumber)")
                            .font(.system(size: 10 * textScale, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, isRecentlyCopied ? 28 : 11)
            .padding(.bottom, 9)

            VStack {
                HStack {
                    if isRecentlyCopied {
                        Label(String(localized: "Copied", bundle: L10n.bundle), systemImage: "checkmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.black.opacity(0.76), in: Capsule())
                    }
                    Spacer()
                    if isHovered {
                        HStack(spacing: 4) {
                            miniButton(symbol: "pencil", label: String(localized: "Edit Snippet…", bundle: L10n.bundle), action: onEdit)
                            miniButton(symbol: "trash", label: String(localized: "Delete Snippet…", bundle: L10n.bundle), action: onDelete)
                        }
                    }
                }
                .padding(8)
                Spacer()
            }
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
        .onTapGesture(count: 2) { onCopy() }
        .onTapGesture(count: 1) { onSelect() }
        .contextMenu {
            Button(String(localized: "Copy Snippet", bundle: L10n.bundle)) { onCopy() }
            Button(String(localized: "Edit Snippet…", bundle: L10n.bundle)) { onEdit() }
            Divider()
            Button(String(localized: "Delete Snippet…", bundle: L10n.bundle), role: .destructive) { onDelete() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(snippetAccessibilityLabel)
        .accessibilityHint(String(localized: "Double-click or press Return to render and copy this snippet.", bundle: L10n.bundle))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityActions {
            Button(String(localized: "Copy Snippet", bundle: L10n.bundle)) { onCopy() }
            Button(String(localized: "Edit Snippet…", bundle: L10n.bundle)) { onEdit() }
            Button(String(localized: "Delete Snippet…", bundle: L10n.bundle)) { onDelete() }
        }
    }

    private var snippetAccessibilityLabel: String {
        var parts = [String(localized: "Snippet: \(WinnelStyle.displayText(snippet.title))", bundle: L10n.bundle)]
        if let folder = snippet.folder, !folder.isEmpty {
            parts.append(String(localized: "Folder \(folder)", bundle: L10n.bundle))
        }
        if hasPrompts {
            parts.append(String(localized: "Has interactive prompts", bundle: L10n.bundle))
        }
        if usesClipboard {
            parts.append(String(localized: "Uses clipboard", bundle: L10n.bundle))
        }
        parts.append(WinnelStyle.displayText(String(snippet.body.prefix(160))))
        return parts.joined(separator: ". ")
    }

    private func miniButton(symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.black.opacity(0.68), in: Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Sheet for creating a read-only Smart Collection backed by a Search v2 query.
struct SmartCollectionSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var query = ""

    private var atCollectionLimit: Bool {
        model.state.effectiveSmartCollections.count >= ClipboardAnnotationPolicy.maxSmartCollections
    }

    private var canSave: Bool {
        !atCollectionLimit && (try? ClipboardAnnotationPolicy.normalizeSmartCollection(name: name, query: query)) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            WinnelSectionHeader(
                title: String(localized: "New Smart Collection", bundle: L10n.bundle),
                subtitle: String(localized: "A dynamic read-only view over titles, excerpts, notes, tags, stacks, source apps, and recognized image text. Smart Collections never extend retention.", bundle: L10n.bundle),
                symbol: "line.3.horizontal.decrease.circle"
            )
            TextField(String(localized: "Collection name (e.g. Work Links)", bundle: L10n.bundle), text: $name)
            TextField(String(localized: "Search query (e.g. type:url #work has:note)", bundle: L10n.bundle), text: $query)
                .font(.system(.body, design: .monospaced))
            Text(String(localized: "Supports app:, type:, tag:, stack:, has:note, has:tag, has:title, has:ocr, is:pinned, before:YYYY-MM-DD, after:YYYY-MM-DD.", bundle: L10n.bundle))
                .font(.caption)
                .foregroundStyle(.secondary)
            if atCollectionLimit {
                Text(String(localized: "You have reached the maximum of \(ClipboardAnnotationPolicy.maxSmartCollections) Smart Collections. Delete an existing collection to add another.", bundle: L10n.bundle))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel", bundle: L10n.bundle)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save Collection", bundle: L10n.bundle)) {
                    model.saveSmartCollection(name: name, query: query)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(minWidth: 440, idealWidth: 480)
        .background(WinnelStyle.canvas)
        .tint(WinnelStyle.accent)
        .onChange(of: model.editorInvalidationGeneration) { _, _ in dismiss() }
    }
}

/// Interactive builder for composable 1–8 step deterministic Transform Chains with bounded async before/after preview.
struct TransformChainSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var steps: [TextTransform] = [.trimWhitespace, .deduplicateLines]
    @State private var nextStep: TextTransform = .sortLines
    @State private var sampleInput = "  hello world  \n  hello world  \n  apple  "
    @State private var previewOutput = ""

    private static let maxPreviewInputUTF8Bytes = 16_384
    private static let maxPreviewOutputUTF8Bytes = 4_096

    private struct PreviewKey: Equatable {
        let input: String
        let steps: [TextTransform]
    }

    private var previewKey: PreviewKey {
        PreviewKey(input: sampleInput, steps: steps)
    }

    private var atChainLimit: Bool {
        model.state.effectiveTransformChains.count >= ClipboardAnnotationPolicy.maxTransformChains
    }

    private var canSave: Bool {
        !atChainLimit && (try? ClipboardAnnotationPolicy.normalizeTransformChain(name: name, stepIDs: steps.map(\.rawValue))) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            WinnelSectionHeader(
                title: String(localized: "Transform Chains", bundle: L10n.bundle),
                subtitle: String(localized: "Chain up to 8 deterministic local transforms. Stored originals are never modified.", bundle: L10n.bundle),
                symbol: "wand.and.stars"
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !model.state.effectiveTransformChains.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(String(localized: "Saved Chains", bundle: L10n.bundle)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(model.state.effectiveTransformChains) { chain in
                                HStack {
                                    Text(chain.name).font(.callout.weight(.medium))
                                    Text(chain.stepIDs.map { id in
                                        TextTransform(rawValue: id)?.label ?? String(localized: "Unsupported (\(id))", bundle: L10n.bundle)
                                    }.joined(separator: " → "))
                                        .font(.caption).foregroundStyle(chain.resolvedSteps == nil ? Color.orange : Color.secondary).lineLimit(1)
                                    Spacer()
                                    Button { model.deleteTransformChain(chain.id) } label: { Image(systemName: "trash") }
                                        .buttonStyle(.borderless)
                                        .accessibilityLabel(String(localized: "Delete transform chain \(chain.name)", bundle: L10n.bundle))
                                }
                            }
                        }
                        Divider()
                    }
                    TextField(String(localized: "Chain name (e.g. Clean & Sort Lines)", bundle: L10n.bundle), text: $name)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "Steps (\(steps.count) of \(ClipboardAnnotationPolicy.maxTransformChainSteps))", bundle: L10n.bundle))
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(Array(steps.enumerated()), id: \.offset) { idx, step in
                            HStack {
                                Text("\(idx + 1). \(step.label)").font(.callout)
                                Spacer()
                                Button {
                                    steps.remove(at: idx)
                                } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .disabled(steps.count <= 1)
                            }
                        }
                        HStack {
                            Picker(String(localized: "Add step", bundle: L10n.bundle), selection: $nextStep) {
                                ForEach(TextTransform.allCases, id: \.self) { t in
                                    Text(t.label).tag(t)
                                }
                            }
                            .labelsHidden()
                            Button(String(localized: "Add Step", bundle: L10n.bundle)) {
                                if steps.count < ClipboardAnnotationPolicy.maxTransformChainSteps {
                                    steps.append(nextStep)
                                }
                            }
                            .disabled(steps.count >= ClipboardAnnotationPolicy.maxTransformChainSteps)
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "Live preview", bundle: L10n.bundle)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        TextField(String(localized: "Sample input", bundle: L10n.bundle), text: $sampleInput)
                            .font(.caption.monospaced())
                        Text(previewOutput)
                            .font(.caption.monospaced())
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(.trailing, 4)
            }
            .frame(maxHeight: 380)
            if atChainLimit {
                Text(String(localized: "You have reached the maximum of \(ClipboardAnnotationPolicy.maxTransformChains) transform chains. Delete an existing chain to add another.", bundle: L10n.bundle))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(String(localized: "Close", bundle: L10n.bundle)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save Chain", bundle: L10n.bundle)) {
                    model.saveTransformChain(name: name, steps: steps)
                    name = ""
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(minWidth: 480, idealWidth: 520)
        .background(WinnelStyle.canvas)
        .tint(WinnelStyle.accent)
        .onChange(of: model.editorInvalidationGeneration) { _, _ in dismiss() }
        .task(id: previewKey) {
            let inputSnapshot = sampleInput
            let stepsSnapshot = steps
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let boundedInput = ClipboardItem.boundedUTF8(
                inputSnapshot,
                maxUTF8Bytes: Self.maxPreviewInputUTF8Bytes,
                maxCharacters: Self.maxPreviewInputUTF8Bytes
            ).text
            let maxOutputBytes = Self.maxPreviewOutputUTF8Bytes
            let rendered: String = await Task.detached(priority: .utility) {
                let previewChain = SavedTransformChain(name: "Preview", steps: stepsSnapshot, createdAt: Date())
                do {
                    let result = try previewChain.applyStrict(boundedInput)
                    let bounded = ClipboardItem.boundedUTF8(
                        result,
                        maxUTF8Bytes: maxOutputBytes,
                        maxCharacters: maxOutputBytes
                    )
                    return bounded.truncated ? bounded.text + "…" : bounded.text
                } catch {
                    return String(localized: "Preview unavailable for this input.", bundle: L10n.bundle)
                }
            }.value
            guard !Task.isCancelled else { return }
            previewOutput = rendered
        }
    }
}
