import SettingsUI
import SwiftUI

struct LocalAPISettings: View {
    let workspace: Workspace
    @Environment(\.openWindow) private var openWindow
    @State private var port = ""
    @State private var creating = false
    @State private var revoking: LocalAPI.Client?
    private var api: LocalAPI { workspace.api }

    private var validPort: UInt16? {
        guard let value = UInt16(port), value >= 1024 else { return nil }
        return value
    }

    private var enabled: Binding<Bool> {
        Binding(get: { api.running }, set: { on in
            if on, let value = validPort {
                api.setPort(value)
                Task { await api.enable() }
            } else if !on {
                api.stop()
            }
        })
    }

    var body: some View {
        SettingsForm {
            Section {
                SettingsToggle("Enable on this Mac", subtitle: api.running
                               ? "Listening on port \(String(api.port)) until you turn it off or quit."
                               : "Give local apps access to the loaded model.", isOn: enabled)
                    .disabled(api.changing || (!api.running && validPort == nil))
                if api.running {
                    LabeledContent {
                        if let client = api.active, let ticket = api.activeTicket {
                            Text(client.label).lineLimit(1)
                            Button("Stop") { workspace.stopAPIRequest(ticket) }
                        } else {
                            Text(workspace.busy ? "Waiting for model" : "Idle").foregroundStyle(.secondary)
                        }
                    } label: {
                        Text("Requests · \(api.queued) queued")
                    }
                } else {
                    LabeledContent("Port") {
                        if validPort == nil {
                            Text("Use 1024–65535").font(.footnote).foregroundStyle(.red)
                        }
                        TextField("11437", text: $port)
                            .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                            .frame(width: 86).accessibilityLabel("Local API port")
                            .disabled(api.changing)
                            .onChange(of: port) { applyPort() }
                            .onSubmit(applyPort)
                    }
                }
            } header: {
                Text("Local API")
            } footer: {
                if let error = api.error {
                    Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("API conversations stay out of chat history. Turning off the API stops all client requests.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            codexSection
            Section {
                CopySetting(title: "OpenAI base URL", value: api.baseURL)
                CopySetting(title: "Ollama host", value: api.host)
                if let id = api.modelID, let status = workspace.status, let memory = status.memory {
                    VStack(alignment: .leading, spacing: 4) {
                        CopySetting(title: "Model ID", value: id)
                        Text("\(status.name) · \(memory.contextTokens.formatted()) tokens")
                            .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        Text(api.toolCalling
                             ? "Tool calling available. The connected app runs the tools."
                             : "This model has no supported tool template.")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    LabeledContent(workspace.status?.title ?? "No model loaded") {
                        loadModel
                    }
                }
            } header: {
                Text("Connection")
            }
            Section {
                ForEach(api.clients.filter { $0.codex == nil }) { client in
                    LabeledContent {
                        Button("Revoke…", role: .destructive) { revoking = client }
                            .disabled(api.changing)
                    } label: {
                        Label(client.label, systemImage: "key").lineLimit(1)
                    }
                }
                HStack {
                    Text("Use a separate key for each app.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Button("Create Key…") { creating = true }.disabled(api.changing)
                }
            } header: {
                Text("Client Keys")
            } footer: {
                Text("Clients must send a Hancho key as a bearer token. Keep this port private to your Mac.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task {
            port = String(api.port)
            await api.refreshKeys()
        }
        .onDisappear(perform: applyPort)
        .sheet(isPresented: $creating) { CreateKey(api: api) }
        .alert(revoking?.codex == nil ? "Revoke Client Key?" : "Disconnect Codex?", isPresented: Binding(
            get: { revoking != nil }, set: { if !$0 { revoking = nil } }
        ), presenting: revoking) { client in
            Button(client.codex == nil ? "Revoke" : "Disconnect", role: .destructive) { Task { await api.revoke(client) } }
            Button("Cancel", role: .cancel) {}
        } message: { client in
            if client.codex != nil {
                Text("Hancho will revoke the Codex key and stop its requests. Your Codex settings and CLI profile will stay in place. If Hancho is your default, switch providers in Codex.")
            } else {
                Text("“\(client.label)” will lose access immediately. Its running and queued requests will stop.")
            }
        }
    }

    private var codexSection: some View {
        Section {
            if let client = api.codexClient, let link = client.codex {
                HStack {
                    if api.codexConfigured && api.running {
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .labelStyle(.titleAndIcon).foregroundStyle(.green)
                    } else if api.running {
                        Label("Needs repair", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    } else {
                        Label("Paused", systemImage: "pause.circle")
                    }
                    Spacer()
                    if !api.running {
                        Button("Resume") {
                            applyPort()
                            Task { await api.enable() }
                        }
                        .disabled(validPort == nil)
                    } else if api.codexConfigured {
                        Button("Test Connection") { Task { await api.testCodex() } }
                    } else {
                        Button("Repair") { Task { await api.repairCodex() } }
                    }
                    Button("Disconnect…", role: .destructive) { revoking = client }
                }
                .disabled(api.changing)
                if api.codexConfigured { CopySetting(title: "CLI", value: link.cliCommand) }
            } else {
                HStack {
                    Label("Desktop and CLI", systemImage: "terminal")
                    Spacer()
                    Button("Connect to Codex") {
                        applyPort()
                        Task { await api.connectCodex() }
                    }
                    .accessibilityIdentifier("connectToCodex")
                    .disabled(api.changing || (!api.running && validPort == nil))
                }
            }
        } header: {
            Text("Codex")
        } footer: {
            Text(codexHelp).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var codexHelp: String {
        guard let link = api.codexClient?.codex else {
            return "Adds a provider and CLI profile, enables the Local API and saves a key in Keychain. Codex keeps control of your defaults and preferences."
        }
        if !api.running { return "Resume to make Hancho available to Codex again." }
        if !api.codexConfigured { return "Repair restores missing entries or updates Hancho’s port and app path. Your Codex preferences stay in place." }
        if !api.toolCalling { return api.codexCheck ?? "Load a model with tool calling to use it in Codex." }
        let status = api.codexCheck.map { "\($0) " } ?? ""
        return status + "In Codex desktop, choose \(api.codexProviderName ?? link.name) under Model Providers and start a new chat. Reopen Codex if needed."
    }

    private func applyPort() {
        if let value = validPort { api.setPort(value) }
    }

    @ViewBuilder private var loadModel: some View {
        let installed = workspace.models.filter { workspace.installed.contains($0.id) }
        if installed.isEmpty {
            Button("Load Model…") { openWindow(id: "local-models") }
        } else {
            Menu("Load Model…") {
                ForEach(installed) { model in
                    Button(model.displayName) { workspace.toggle(model.id) }
                }
                Divider()
                Button("Browse Local Models…") { openWindow(id: "local-models") }
            }
            .fixedSize()
            .disabled(workspace.busy)
        }
    }
}

private struct CopySetting: View {
    let title: String
    let value: String
    @State private var copied = false

    var body: some View {
        let field = Text(value).font(.system(.subheadline, design: .monospaced)).textSelection(.enabled)
        HStack(spacing: 8) {
            // The standard Settings label reserves half the row. Keep addresses
            // and IDs readable even with the sidebar at its widest.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    Text(title).fixedSize()
                    Spacer(minLength: 10)
                    field.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    field.fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(value, forType: .string)
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 16)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Copy \(title)").help(copied ? "Copied" : "Copy \(title)")
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        }
    }
}

private struct CreateKey: View {
    let api: LocalAPI
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var secret: String?
    @State private var error: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let secret {
                Text("Key for \(name)").font(.headline).lineLimit(2)
                Text("Copy this key into your client now. You can’t view it again after closing this window.")
                    .fixedSize(horizontal: false, vertical: true)
                Text(secret).font(.system(.body, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10).background(.primary.opacity(0.05), in: .rect(cornerRadius: 6))
                    .privacySensitive()
                HStack {
                    Button(copied ? "Copied" : "Copy Key") {
                        let board = NSPasteboard.general
                        board.prepareForNewContents(with: .currentHostOnly)
                        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
                        copied = board.setString(secret, forType: .string)
                    }
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text("Create Client Key").font(.headline)
                TextField("Client name", text: $name).textFieldStyle(.roundedBorder)
                if let error { Text(error).foregroundStyle(.red).font(.footnote) }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Create Key") {
                        Task {
                            do { secret = try await api.createKey(label: name) }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .disabled(api.changing)
            }
        }
        .padding(22)
        .frame(width: 410)
        .interactiveDismissDisabled(api.changing)
    }
}
