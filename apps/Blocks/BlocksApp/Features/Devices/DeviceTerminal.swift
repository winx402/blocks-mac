import AppKit
import BlocksCore
import SwiftUI

/// Use the bundled CLI even when the optional command-line symlink has not been installed.
enum DeviceTerminal {
    static func command(tool: URL, entry: UUID) -> String {
        let escaped = tool.path.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)' device ssh \(entry.uuidString)"
    }

    static func launch(_ entry: UUID) async throws {
        guard let resources = Bundle.main.resourceURL,
              let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw DeviceSSHAccess.Failure.unavailable
        }
        let tool = resources.appendingPathComponent("CLI/blocks")
        guard FileManager.default.isExecutableFile(atPath: tool.path) else { throw DeviceSSHAccess.Failure.unavailable }
        // Terminal gets only a UUID and trusted executable path. No login material
        // is written to the launcher; Terminal removes it before starting SSH.
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("Blocks-\(UUID().uuidString).command")
        let content = "#!/bin/zsh -f\n/bin/rm -f -- \"$0\"\nexec \(command(tool: tool, entry: entry))\n"
        try DeviceSSHLogin.createFile(file, content: content, permissions: 0o700)
        do {
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}

struct DeviceTerminalButton: View {
    let entry: DeviceServiceEntry
    @State private var launching = false
    @State private var failed = false

    var body: some View {
        Button {
            guard !launching else { return }
            failed = false
            launching = true
            Task { @MainActor in
                defer { launching = false }
                do { try await DeviceTerminal.launch(entry.id) }
                catch { failed = true }
            }
        } label: {
            Label(L10n.string("devices.ssh.terminal"), systemImage: "terminal")
        }
        .buttonStyle(.borderedProminent)
        .disabled(launching)
        .accessibilityIdentifier("devices.ssh.terminal")
        if failed {
            Text(L10n.string("devices.ssh.terminalFailed")).foregroundStyle(.secondary)
        }
        Text("\(BlocksRuntimeIdentity.isLocalDevelopment ? "blocks-dev" : "blocks") device ssh \(entry.id.uuidString)")
            .font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
    }
}
