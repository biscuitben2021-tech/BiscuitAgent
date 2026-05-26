// ProjectEditorSheet.swift — Modal for creating or editing a Project.
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct ProjectEditorSheet: View {
    let request: ProjectEditorRequest
    @ObservedObject var projectStore: ProjectStore
    var onClose: () -> Void
    /// Called after a brand-new project is created so the hub can seed
    /// the project's brain + handoff docs. Optional so legacy callers without
    /// a project context store still work — they simply never seed.
    var onProjectCreated: ((UUID) -> Void)? = nil

    @State private var name: String = ""
    @State private var folderPath: String = ""
    @State private var summary: String = ""
    @State private var requireApprovalForFileEdits: Bool = true
    @State private var requireApprovalForTerminal: Bool = true
    @State private var allowAutoRunReadOnly: Bool = true

    private var isEdit: Bool {
        if case .edit = request { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(isEdit ? "Edit Project" : "New Project")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    field("Name") {
                        TextField("e.g. Personal website", text: $name)
                            .textFieldStyle(.roundedBorder)
                    }
                    field("Folder (optional)") {
                        TextField("e.g. Documents/Projects/website", text: $folderPath)
                            .textFieldStyle(.roundedBorder)
                        Text("Workspace-relative subfolder this project's work lives under. Leave blank to create a unique Projects/<name> folder.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    field("Summary") {
                        TextField("One line about this project", text: $summary)
                            .textFieldStyle(.roundedBorder)
                    }
                    Divider()
                    Text("Approval profile")
                        .font(.subheadline.weight(.semibold))
                    Toggle("File edits require approval (scheduled runs)", isOn: $requireApprovalForFileEdits)
                    Toggle("Terminal commands require approval (scheduled runs)", isOn: $requireApprovalForTerminal)
                    Toggle("Allow read-only routines to auto-run", isOn: $allowAutoRunReadOnly)
                    Text("External sends (email, network, place_order, …) and credential access ALWAYS require approval. This is a constant — there is no toggle for those.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", action: onClose)
                Button(isEdit ? "Save changes" : "Create Project") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmedBiscuitsValue.isEmpty)
            }
            .padding()
        }
        .onAppear {
            if case .edit(let project) = request {
                name = project.name
                folderPath = project.folderPath
                summary = project.summary
                requireApprovalForFileEdits = project.approvalProfile.requireApprovalForFileEdits
                requireApprovalForTerminal = project.approvalProfile.requireApprovalForTerminal
                allowAutoRunReadOnly = project.approvalProfile.allowAutoRunReadOnly
            }
        }
    }

    @ViewBuilder
    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.subheadline.weight(.semibold))
            content()
        }
    }

    private func save() {
        let profile = ProjectApprovalProfile(
            requireApprovalForFileEdits: requireApprovalForFileEdits,
            requireApprovalForTerminal: requireApprovalForTerminal,
            alwaysRequireApprovalForExternalSend: true,
            allowAutoRunReadOnly: allowAutoRunReadOnly
        )
        switch request {
        case .create:
            guard let created = projectStore.create(
                name: name.trimmedBiscuitsValue,
                folderPath: folderPath.trimmedBiscuitsValue,
                summary: summary.trimmedBiscuitsValue
            ) else { return }
            var updated = created
            updated.approvalProfile = profile
            _ = projectStore.update(updated)
            projectStore.selectProject(id: updated.id)
            // Seed project context docs so the user sees starter templates
            // the first time they open Brain or Handoff. The hub passes this
            // callback via its sheet construction.
            onProjectCreated?(updated.id)
        case .edit(let original):
            var updated = original
            updated.name = name.trimmedBiscuitsValue
            updated.folderPath = folderPath.trimmedBiscuitsValue
            updated.summary = summary.trimmedBiscuitsValue
            updated.approvalProfile = profile
            _ = projectStore.update(updated)
        }
        onClose()
    }
}
