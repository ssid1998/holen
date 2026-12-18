import SwiftUI
import HolenOrganizer

/// Editor for one custom sorting rule. Used for manual creation, for the
/// plain-English draft preview, and for editing existing rules.
struct RuleEditorSheet: View {
    @State private var draft: ClassificationRule
    private let isNew: Bool
    private let onSave: (ClassificationRule) -> Void
    @Environment(\.dismiss) private var dismiss

    init(rule: ClassificationRule, isNew: Bool, onSave: @escaping (ClassificationRule) -> Void) {
        _draft = State(initialValue: rule)
        self.isNew = isNew
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Rule") {
                    TextField("Name", text: $draft.name)
                    TextField("Move to folder", text: $draft.destinationFolder)
                    Toggle("Enabled", isOn: $draft.isEnabled)
                }
                Section("Match when everything below applies") {
                    Picker("File kind", selection: $draft.fileKind) {
                        ForEach(RuleFileKind.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    TextField("From domain (optional), e.g. stripe.com", text: optionalBinding(\.sourceDomain))
                    TextField("Filename contains (optional)", text: optionalBinding(\.filenameContains))
                    TextField("Filename pattern (optional)", text: optionalBinding(\.filenamePattern))
                    TextField("Extension (optional), e.g. pdf", text: optionalBinding(\.fileExtension))
                }
                Section("Content") {
                    Picker("Content should", selection: $draft.contentMatch) {
                        ForEach(RuleContentMatch.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                Section("Size (optional)") {
                    TextField("Minimum size in MB", text: megabyteBinding(\.minimumFileSizeBytes))
                    TextField("Maximum size in MB", text: megabyteBinding(\.maximumFileSizeBytes))
                }
                Section("On move") {
                    TextField("Add Finder tags (comma-separated)", text: tagsBinding)
                    Picker("Filename", selection: $draft.renameStyle) {
                        ForEach(RuleRenameStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Text("Date and smart-title renames only apply to generic names like IMG_2041.jpg.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(isNew ? "Add Rule" : "Save Rule") {
                    onSave(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.name.isEmpty || draft.destinationFolder.isEmpty)
            }
            .padding(14)
        }
        .frame(width: 460, height: 640)
    }

    private func optionalBinding(_ keyPath: WritableKeyPath<ClassificationRule, String?>) -> Binding<String> {
        Binding(
            get: { draft[keyPath: keyPath] ?? "" },
            set: { draft[keyPath: keyPath] = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        )
    }

    private var tagsBinding: Binding<String> {
        Binding(
            get: { draft.tagsToApply.joined(separator: ", ") },
            set: { draft.tagsToApply = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        )
    }

    private func megabyteBinding(_ keyPath: WritableKeyPath<ClassificationRule, Int64?>) -> Binding<String> {
        Binding(
            get: { Self.megabyteLabel(draft[keyPath: keyPath]) },
            set: { draft[keyPath: keyPath] = Self.parseMegabytes($0) }
        )
    }

    private static func megabyteLabel(_ bytes: Int64?) -> String {
        guard let bytes else { return "" }
        let megabytes = Double(bytes) / 1_048_576
        if megabytes.truncatingRemainder(dividingBy: 1) == 0 { return String(Int(megabytes)) }
        return String(format: "%.2f", megabytes)
    }

    private static func parseMegabytes(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let value = Double(trimmed), value > 0 else { return nil }
        return Int64(value * 1_048_576)
    }
}
