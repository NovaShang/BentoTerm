import SwiftUI
import BentoFoundationKit
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import UniformTypeIdentifiers
#endif

public enum SSHConfigEditMode: Identifiable, Equatable {
    case add
    case edit(SSHConfigEntry)

    public var id: String {
        switch self {
        case .add:
            return "add"
        case .edit(let entry):
            return "edit-\(entry.alias)"
        }
    }

    public var isEditing: Bool {
        if case .edit = self { return true }
        return false
    }

    public var originalAlias: String? {
        if case .edit(let entry) = self { return entry.alias }
        return nil
    }
}

public struct SSHConfigEditSheet: View {
    public let mode: SSHConfigEditMode
    public let onSave: (SSHConfigEntry, _ replacingAlias: String?) throws -> Void
    public let onDelete: ((String) throws -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var alias: String
    @State private var hostName: String
    @State private var portText: String
    @State private var user: String
    @State private var identityFile: String
    @State private var errorMessage: String?
    @State private var showDeleteConfirmation = false

    public init(
        mode: SSHConfigEditMode,
        onSave: @escaping (SSHConfigEntry, _ replacingAlias: String?) throws -> Void,
        onDelete: ((String) throws -> Void)? = nil
    ) {
        self.mode = mode
        self.onSave = onSave
        self.onDelete = onDelete

        switch mode {
        case .add:
            _alias = State(initialValue: "")
            _hostName = State(initialValue: "")
            _portText = State(initialValue: "22")
            _user = State(initialValue: "")
            _identityFile = State(initialValue: "")
        case .edit(let entry):
            _alias = State(initialValue: entry.alias)
            _hostName = State(initialValue: entry.hostName)
            _portText = State(initialValue: String(entry.port == 0 ? 22 : entry.port))
            _user = State(initialValue: entry.user)
            _identityFile = State(initialValue: entry.identityFile)
        }
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Alias (e.g. prod)", text: $alias)
                        .autocorrectionDisabled()
                    TextField("HostName / IP", text: $hostName)
                        .autocorrectionDisabled()
                    TextField("Port", text: $portText)
                    TextField("User", text: $user)
                        .autocorrectionDisabled()
                    HStack(spacing: 8) {
                        TextField("IdentityFile (optional, e.g. ~/.ssh/id_ed25519)", text: $identityFile)
                            .autocorrectionDisabled()
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
                        Button("Browse…") {
                            browseIdentityFile()
                        }
#endif
                    }
                } header: {
                    Text("SSH Host")
                } footer: {
                    Text("Saved to ~/.ssh/config. Advanced directives like ProxyJump and ForwardAgent are preserved.")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }

                if case .edit(let existing) = mode, let onDelete {
                    Section {
                        Button("Delete Host", role: .destructive) {
                            showDeleteConfirmation = true
                        }
                        .confirmationDialog(
                            "Delete '\(existing.alias)' from ~/.ssh/config?",
                            isPresented: $showDeleteConfirmation,
                            titleVisibility: .visible
                        ) {
                            Button("Delete", role: .destructive) {
                                do {
                                    try onDelete(existing.alias)
                                    dismiss()
                                } catch {
                                    errorMessage = error.localizedDescription
                                }
                            }
                            Button("Cancel", role: .cancel) {}
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(mode.isEditing ? "Edit SSH Host" : "Add SSH Host")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save()
                    }
                    .disabled(!canSubmit)
                }
            }
        }
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 300)
#endif
    }

    private var canSubmit: Bool {
        !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !hostName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save() {
        let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort: UInt16
        if trimmedPort.isEmpty {
            parsedPort = 22
        } else if let value = UInt16(trimmedPort), value > 0 {
            parsedPort = value
        } else {
            errorMessage = "Port must be a number between 1 and 65535."
            return
        }

        let entry = SSHConfigEntry(
            alias: alias.trimmingCharacters(in: .whitespacesAndNewlines),
            hostName: hostName.trimmingCharacters(in: .whitespacesAndNewlines),
            port: parsedPort,
            user: user.trimmingCharacters(in: .whitespacesAndNewlines),
            identityFile: identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        do {
            try onSave(entry, mode.originalAlias)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
    private func browseIdentityFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
        if panel.runModal() == .OK, let picked = panel.url {
            let homePath = FileManager.default.homeDirectoryForCurrentUser.path
            if picked.path.hasPrefix(homePath + "/") {
                identityFile = "~/" + picked.path.dropFirst(homePath.count + 1)
            } else {
                identityFile = picked.path
            }
        }
    }
#endif
}
