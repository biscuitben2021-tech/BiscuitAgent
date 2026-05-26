import SwiftUI

struct NotesAppView: View {
    @EnvironmentObject var notesApp: VMNotesApp

    var body: some View {
        VStack(spacing: 0) {
            if let path = notesApp.openDocPath {
                // Header
                HStack {
                    Image(systemName: "doc.text.fill")
                        .foregroundColor(Color(hex: "#EF9F27"))
                    Text(path)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    if notesApp.isDirty {
                        Circle()
                            .fill(Color(hex: "#EF9F27"))
                            .frame(width: 6, height: 6)
                    }
                    Spacer()
                    Button("Save") {
                        Task {
                            let call = ToolCall(name: "notes_save", arguments: [:])
                            _ = await notesApp.execute(call)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!notesApp.isDirty)
                }
                .padding(8)
                .background(Color(.controlBackgroundColor))

                Divider()

                // Editor
                TextEditor(text: Binding(
                    get: { notesApp.openDocContent },
                    set: { newValue in
                        notesApp.openDocContent = newValue
                        notesApp.isDirty = true
                    }
                ))
                .font(.system(.body))
                .scrollContentBackground(.hidden)
            } else {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "doc.text")
                        .font(.system(size: 36))
                        .foregroundColor(.secondary.opacity(0.3))
                    Text("No document open")
                        .foregroundColor(.secondary)
                    Text("The AI assistant can create and open documents here")
                        .font(.caption)
                        .foregroundColor(.secondary.opacity(0.6))
                    Spacer()
                }
                // BUG FIX (the project guardrails UI anti-pattern #7): empty state needs
                // explicit maxHeight so the Spacers can vertically center the
                // glyph + label instead of clustering at the top of an
                // unbounded VStack inside the parent.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
