import SwiftUI
import WinnelCore

struct ExportOptionsSheet: View {
    @ObservedObject var model: AppModel
    var stackID: UUID? = nil
    @State private var format: ExportFormat = .markdown
    @State private var includeImages = false
    @State private var includeAnnotations = true
    @Environment(\.dismiss) private var dismiss
    /// A stack export always shows and writes that stack's members, never another window's selection.
    /// If a stack-targeted export sheet's stack disappears, it stays empty rather than falling back.
    private var items: [ClipboardItem] {
        if let stackID {
            guard let stack = model.state.stacks.first(where: { $0.id == stackID }) else { return [] }
            return stack.memberships.compactMap { membership in model.state.items.first { $0.id == membership.itemID } }
        }
        return model.selectedItems
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            WinnelSectionHeader(title: String(localized: "Export selected items", bundle: L10n.bundle), subtitle: String(localized: "Selected items: \(items.count) · Review before writing", bundle: L10n.bundle), symbol: "square.and.arrow.up")

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    WinnelCard {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(String(localized: "Export options", bundle: L10n.bundle)).font(.headline)
                            Picker(String(localized: "Format", bundle: L10n.bundle), selection: $format) {
                                Text(String(localized: "Markdown", bundle: L10n.bundle)).tag(ExportFormat.markdown)
                                Text(String(localized: "Versioned JSON", bundle: L10n.bundle)).tag(ExportFormat.json)
                            }
                            .pickerStyle(.radioGroup)
                            Text(format == .markdown ? String(localized: "A readable document for notes and sharing.", bundle: L10n.bundle) : String(localized: "Structured, versioned data for reuse outside Winnel.", bundle: L10n.bundle))
                                .font(.callout).foregroundStyle(.secondary)
                            Divider()
                            Toggle(String(localized: "Include captured images as separate assets", bundle: L10n.bundle), isOn: $includeImages)
                            Toggle(String(localized: "Include item titles, notes and tags", bundle: L10n.bundle), isOn: $includeAnnotations)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(localized: "Selected content", bundle: L10n.bundle)).font(.headline)
                        List(items) { item in ItemRow(item: item) }
                            .frame(height: 150)
                            .scrollContentBackground(.hidden)
                            .background(WinnelStyle.surface, in: RoundedRectangle(cornerRadius: 12))
                    }

                    WinnelCard {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(String(localized: "Choose a destination, then review", bundle: L10n.bundle), systemImage: "folder").font(.headline)
                            Text(String(localized: "Next, choose a new destination folder and review the exact included content and assets before writing.", bundle: L10n.bundle))
                            let annotatedCount = items.filter(\.hasAnnotations).count
                            if includeAnnotations {
                                Text(annotatedCount > 0
                                     ? String(localized: "Items with titles, notes or tags (\(annotatedCount) in this selection) include those annotations in both Markdown and JSON exports.", bundle: L10n.bundle)
                                     : String(localized: "Items with titles, notes or tags include those annotations in both Markdown and JSON exports.", bundle: L10n.bundle))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(String(localized: "Item titles, notes and tags are omitted from this export.", bundle: L10n.bundle))
                                    .foregroundStyle(.secondary)
                            }
                            Text(String(localized: "File entries include metadata and references only. Original file contents are never copied. Missing or relative references remain labeled. Exports are plaintext and are not uploaded or opened automatically.", bundle: L10n.bundle))
                                .foregroundStyle(.secondary)
                        }.font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            HStack {
                Spacer()
                Button(String(localized: "Cancel", bundle: L10n.bundle)) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Choose destination…", bundle: L10n.bundle)) {
                    model.exportSelection(format: format, includeImages: includeImages, includeAnnotations: includeAnnotations, stackID: stackID)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(items.isEmpty)
            }
        }
        .padding(24)
        .frame(minWidth: 500, idealWidth: 540, minHeight: 380, idealHeight: 600)
        .background(WinnelStyle.canvas)
        .tint(WinnelStyle.accent)
    }
}
