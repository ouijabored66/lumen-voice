import SwiftUI

/// First launch: API key, or the desktop server. The key is never shown again after it is saved.
struct OnboardingView: View {
    @EnvironmentObject var model: LumenModel
    var onDone: () -> Void

    @State private var choice: Choice?
    @State private var providerDraft = ""
    @State private var urls: [ServerID: String] = [:]
    @State private var drafts: [ServerID: String] = [:]
    @State private var busy = false
    @State private var assistantInboxDraft = ""

    private enum Choice { case provider, server, custom, assistant }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("How should Lumen think?")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("Speech stays on this iPhone. One key is enough, or you can run the small server on your computer.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        choiceButton("Use your API key", "Grok, Claude, Gemini, Groq, or OpenRouter. The key stays in the iPhone Keychain.", .provider)
                        choiceButton("Run your own server", "A URL and token from python3 desktop/server.py. The provider key stays on that computer.", .server)
                        choiceButton("Cloud / custom provider", "A local or cloud chat address. Auto tries the local URL first.", .custom)
                        choiceButton("Connect an agent", "Grok Bot, or any webhook that speaks the same JSON. A reply inbox is optional.", .assistant)
                        ServerOSIndicators(os: model.litServerOS)
                        if choice == .provider { providerForm }
                        if choice == .server { serverForm }
                        if choice == .custom { customForm }
                        if choice == .assistant { assistantForm }
                    }
                    .padding(22)
                }
            }
            .navigationTitle("Lumen Voice")
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(Theme.accent)
        .onAppear {
            for s in ServerID.allCases { urls[s] = model.url(s) }
        }
    }

    private func choiceButton(_ title: String, _ detail: String, _ value: Choice) -> some View {
        Button {
            choice = value
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(choice == value ? .black : .white)
                Text(detail).font(.footnote).foregroundStyle(choice == value ? .black.opacity(0.75) : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(choice == value ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.card),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.stroke))
        }
        .buttonStyle(.plain)
    }

    private var providerForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            SecretEntry(title: "API Key", saved: model.providerKeySaved, suffix: model.providerKeySuffix,
                        draft: $providerDraft) { model.clearProviderKey() }
            if GrokModelUI.shown(kind: model.providerKind, draft: providerDraft) {
                Picker("Model", selection: GrokModelUI.selection(model)) {
                    ForEach(GrokModelUI.choices(model.grokModel), id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                TextField("Model id", text: $model.grokModel, prompt: Text(AIProvider.defaultGrokModel))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            statusBlock
            Button {
                let typed = providerDraft
                busy = true
                Task {
                    model.setLinkMode(provider: true)
                    await model.saveProviderKey(typed)
                    if model.providerStatus != .unrecognized { providerDraft = "" }
                    busy = false
                    if case .connected = model.providerStatus { onDone() }
                }
            } label: {
                HStack { Text("Save and connect"); Spacer(); if busy { ProgressView() } }
            }
            .disabled(busy)
        }
    }

    private var serverForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(ServerID.allCases) { s in
                Text(s.label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                TextField("https://…", text: urlBinding(s))
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .padding(10)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                SecretEntry(title: "Server token", saved: model.serverSaved[s.rawValue] == true,
                            suffix: model.serverSuffix[s.rawValue] ?? "", draft: draftBinding(s)) {
                    model.clearServerToken(s)
                }
                serverStatus(s)
            }
            Button {
                busy = true
                Task {
                    model.setLinkMode(provider: false)
                    for s in ServerID.allCases {
                        let u = (urls[s] ?? "").trimmingCharacters(in: .whitespaces)
                        model.serverURL = u
                        let typed = (drafts[s] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !typed.isEmpty {
                            model.setServerToken(typed, for: s)
                            drafts[s] = ""
                        }
                        if model.serverSaved[s.rawValue] == true && !u.isEmpty {
                            await model.verifyServer(s)
                        }
                    }
                    busy = false
                    if ServerID.allCases.contains(where: { if case .some(.connected) = model.serverLink[$0.rawValue] { return true }; return false }) {
                        onDone()
                    }
                }
            } label: {
                HStack { Text("Save and connect"); Spacer(); if busy { ProgressView() } }
            }
            .disabled(busy)
        }
    }

    private var assistantForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Agent", selection: $model.agentPreset) {
                Text("Grok Bot").tag("grok")
                Text("Custom").tag("custom")
            }
            Text(model.usesGrokAgent
                 ? "Grok Bot uses the webhook and sender key. The reply inbox is optional. No model API key is required for this choice."
                 : "Custom posts the same JSON to your webhook. If the POST body contains reply, Lumen speaks it and the inbox can stay empty.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if !model.usesGrokAgent {
                TextField("Display name", text: $model.agentDisplayName)
                    .padding(10)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                TextField("Webhook URL", text: $model.customWebhook)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(10)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            TextField("Reply inbox URL", text: $assistantInboxDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(10)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if !model.assistantInboxNote.isEmpty {
                Text(model.assistantInboxNote)
                    .font(.footnote)
                    .foregroundStyle(model.assistantInboxNote == "Inbox is reachable." ? Theme.accent : Color.red)
            }
            Button {
                let typed = assistantInboxDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                busy = true
                Task {
                    if model.usesGrokAgent { model.assistantInboxURL = typed }
                    else { model.customInbox = typed }
                    model.setAssistantChat(true)
                    if typed.isEmpty {
                        model.noteInboxURL()
                    } else {
                        await model.testInbox()
                    }
                    busy = false
                    onDone()
                }
            } label: {
                HStack { Text("Continue"); Spacer(); if busy { ProgressView() } }
            }
            .disabled(busy)
        }
        .onAppear { assistantInboxDraft = model.activeInbox }
    }

    private var customForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            CustomProviderSettings()
            if model.customConnectedName != nil {
                Button("Continue") {
                    model.setConnectionMode("custom")
                    onDone()
                }
            }
        }
        .onAppear { model.setConnectionMode("custom") }
    }

    @ViewBuilder private var statusBlock: some View {
        switch model.providerStatus {
        case .idle: EmptyView()
        case .checking: ProgressView()
        case .connected(let name): ConnectedLine(name: name)
        case .rejected: Text("That API key was rejected.").font(.footnote).foregroundStyle(.red)
        case .unrecognized:
            UseCustomKeyOffer(draft: providerDraft) {
                providerDraft = ""
                choice = .custom
            }
        case .unreachable: Text("Can't reach the provider. Check your connection and try again.").font(.footnote).foregroundStyle(.red)
        case .missing: Text("Enter an API key, then tap Save and connect.").font(.footnote).foregroundStyle(.red)
        case .unknownModel: Text("That model was not found. Check the model name in Settings.").font(.footnote).foregroundStyle(.red)
        }
    }

    @ViewBuilder private func serverStatus(_ s: ServerID) -> some View {
        switch model.serverLink[s.rawValue] ?? .idle {
        case .idle: EmptyView()
        case .checking: ProgressView()
        case .connected(let name): ConnectedLine(name: name)
        case .rejected: Text("That token was rejected.").font(.footnote).foregroundStyle(.red)
        case .unreachable: Text("Can't reach \(s.label). Check the URL and that the computer is on.").font(.footnote).foregroundStyle(.red)
        }
    }

    private func urlBinding(_ s: ServerID) -> Binding<String> {
        Binding(get: { urls[s] ?? "" }, set: { urls[s] = $0 })
    }

    private func draftBinding(_ s: ServerID) -> Binding<String> {
        Binding(get: { drafts[s] ?? "" }, set: { drafts[s] = $0 })
    }
}

struct UseCustomKeyOffer: View {
    @EnvironmentObject var model: LumenModel
    let draft: String
    var onUsed: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("This key doesn't match Grok, Claude, Gemini, Groq, or OpenRouter.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("Use as custom provider") {
                model.useKeyAsCustom(draft)
                onUsed()
            }
            .font(.footnote)
        }
    }
}

struct SecretEntry: View {
    let title: String
    let saved: Bool
    let suffix: String
    @Binding var draft: String
    var onClear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField(title, text: $draft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(nil)
                .privacySensitive()
                .padding(10)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if saved {
                HStack {
                    Text(suffix.isEmpty ? "Saved" : "Saved · ••••\(suffix)")
                        .font(.footnote).foregroundStyle(.secondary)
                        .privacySensitive()
                    Spacer()
                    Button("Clear", role: .destructive, action: onClear).font(.footnote)
                }
            }
        }
    }
}

struct ConnectedLine: View {
    let name: String
    var body: some View {
        Label("Connected to \(name)", systemImage: "checkmark.circle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.accent)
            .accessibilityLabel("Connected to \(name)")
    }
}
