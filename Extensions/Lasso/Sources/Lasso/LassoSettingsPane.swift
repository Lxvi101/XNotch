import AVFoundation
import AppKit
import LassoCore
import LassoVoice
import SwiftUI

/// Lasso in Settings, in the order you meet it: the keys, your voice, what
/// the agent is told, what happens after a capture, how it looks.
struct LassoSettingsPane: View {
    let model: LassoModel
    @Bindable var settings: LassoSettings

    // Read when the pane appears or something changes, never in `body`.
    @State private var screenGranted = true
    @State private var micStatus = AVAuthorizationStatus.authorized
    @State private var axTrusted = true
    @State private var status: TranscriptionStatus?
    @State private var keyDraft = ""
    @State private var hasSavedKey = false
    @State private var keyRevision = 0
    @State private var keySaveFailed = false

    init(model: LassoModel) {
        self.model = model
        settings = model.settings
    }

    /// What decides which service writes speech down.
    private struct StatusInputs: Hashable {
        var source: TranscriptionSource
        var language: String?
        var liveCaptions: Bool
        var keyRevision: Int
    }

    var body: some View {
        Form {
            if !screenGranted || needsAccessibility {
                Section {
                    if !screenGranted {
                        permissionRow(symbol: "rectangle.dashed.badge.record", title: "Lasso needs Screen Recording",
                                      text: "It takes a picture of your screen when you press the key, so you can circle things on it. Nothing is captured otherwise.",
                                      allow: model.fixScreenRecording)
                    }
                    if needsAccessibility {
                        permissionRow(symbol: "hand.point.up.left.fill", title: "Allow Accessibility for the rest",
                                      text: "Lasso uses it to name the buttons and links you circle and to paste into the app you were in. Without it, captures still go on your clipboard.",
                                      allow: askForAccessibility)
                    }
                }
            }

            Section {
                LabeledContent {
                    LassoShortcutRecorder(shortcut: $settings.shortcut, onRecording: model.pauseHotKey)
                } label: {
                    Text("Lasso keys")
                    Text("Hold them to talk and draw. Tap them to draw quietly.")
                }
                Picker(selection: $settings.holdKey) {
                    Text("Off").tag(HoldKey?.none)
                    ForEach(HoldKey.allCases, id: \.self) { key in
                        Text(key.display).tag(Optional(key))
                    }
                } label: {
                    Text("Or hold one key")
                    Text("On its own. Shortcuts that use it, like ⌘C, still work.")
                }
                .pickerStyle(.segmented)
                if settings.holdKey == .fn {
                    HStack(alignment: .firstTextBaseline) {
                        Text("If fn also starts Dictation or opens emoji, set “Press 🌐 key to” to “Do Nothing” in Keyboard settings.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Keyboard Settings…") { Self.openKeyboardSettings() }
                    }
                }
            } header: {
                Text("Keys")
            } footer: {
                footer {
                    if model.shortcutTaken {
                        Text("Another app already uses these keys. Choose different ones.").foregroundStyle(.red)
                    } else {
                        Text("Holding freezes the screen and listens while you circle things. Let go and it's on your clipboard. After a tap, press Return when you're done or Escape to cancel.")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Toggle("Listen while I hold the key", isOn: $settings.listenWhileHolding)
                    .onChange(of: settings.listenWhileHolding) { _, on in
                        guard on, micStatus == .notDetermined else { return }
                        Task {
                            _ = await VoicePermissions.requestMic()
                            refreshGrants()
                        }
                    }
                if settings.listenWhileHolding, micStatus == .denied || micStatus == .restricted {
                    HStack {
                        Label("Lasso can't use the microphone.", systemImage: "mic.slash.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Open System Settings…") { Self.openPrivacy("Privacy_Microphone") }
                    }
                }
                Toggle("Show my words as I speak (on this Mac)", isOn: $settings.liveCaptions)
                    .disabled(!settings.listenWhileHolding)
                    .onChange(of: settings.liveCaptions) { _, on in
                        if on { Task { _ = await VoicePermissions.requestSpeech() } }
                    }
                Picker("Transcription", selection: $settings.transcription) {
                    Text("Automatic").tag(TranscriptionSource.automatic)
                    Text("ChatGPT").tag(TranscriptionSource.chatGPT)
                    Text("OpenAI API key").tag(TranscriptionSource.openAIKey)
                    Text("This Mac only").tag(TranscriptionSource.onDevice)
                }
                // "This Mac only" writes notes with the Mac's recognizer, captions or not.
                .onChange(of: settings.transcription) { _, source in
                    if source == .onDevice { Task { _ = await VoicePermissions.requestSpeech() } }
                }
                .disabled(!settings.listenWhileHolding)
                statusRow
                if showsKeyField { keyField }
                Picker("Language", selection: $settings.language) {
                    Text("Automatic").tag(String?.none)
                    Divider()
                    ForEach(Self.languages, id: \.code) { language in
                        Text(language.name).tag(Optional(language.code))
                    }
                }
                .disabled(!settings.listenWhileHolding)
            } header: {
                Text("Voice")
            } footer: {
                footer {
                    Text("What you say while drawing a circle becomes its note. What you say before the first circle is about the whole screen.")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle(isOn: $settings.identifyElements) {
                    Text("Name the buttons and links I circle")
                    Text("Uses Accessibility to tell the agent the element, its text and the page's address")
                }
                .onChange(of: settings.identifyElements) { _, on in
                    if on, !AXIsProcessTrusted() { askForAccessibility() }
                }
                Toggle("Mention the app and window title", isOn: $settings.includeAppContext)
            } header: {
                Text("What the Agent Gets")
            }

            Section {
                Toggle(isOn: $settings.autoPaste) {
                    Text("Paste into the app I was in")
                    Text("Terminals get the text with image paths; other apps get the text, then the picture. Never presses Return.")
                }
                .onChange(of: settings.autoPaste) { _, on in
                    if on, !AXIsProcessTrusted() { askForAccessibility() }
                }
                Toggle("Also put it in the tray", isOn: $settings.addToTray)
                LabeledContent {
                    HStack(spacing: 8) {
                        Button("Choose…") { chooseFolder() }
                        Button("Show in Finder") { showFolder() }
                    }
                } label: {
                    Text("Save pictures to")
                    Text((settings.saveFolder.path as NSString).abbreviatingWithTildeInPath)
                        .truncationMode(.middle)
                }
                if settings.saveFolderPath != nil {
                    Button("Use ~/Pictures/Lasso") { settings.saveFolderPath = nil }
                        .buttonStyle(.link)
                }
            } header: {
                Text("After a Capture")
            } footer: {
                footer {
                    Text("Every capture also stays on your clipboard: the picture for a chat, the written brief with the picture's path for a terminal.")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("Effects", selection: $settings.effects) {
                    Text("Full").tag(EffectLevel.full)
                    Text("Subtle").tag(EffectLevel.subtle)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Look")
            } footer: {
                footer {
                    Text("Subtle keeps the glowing lines and leaves out ripples and sparkles. Lasso switches to it by itself when Reduce Motion is on.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshGrants()
            hasSavedKey = OpenAIKeyStore.read() != nil
        }
        // Back from System Settings with a permission granted: drop the warnings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshGrants()
        }
        .task(id: StatusInputs(source: settings.transcription, language: settings.language,
                               liveCaptions: settings.liveCaptions, keyRevision: keyRevision)) {
            let config = TranscriptionConfig(source: settings.transcription, language: settings.language,
                                             liveCaptions: settings.liveCaptions)
            let next = await TranscriptionService(config: config).status()
            guard !Task.isCancelled else { return }
            status = next
        }
    }

    // MARK: Rows

    /// Accessibility does two jobs; ask when either is on.
    private var needsAccessibility: Bool {
        (settings.identifyElements || settings.autoPaste) && !axTrusted
    }

    private func permissionRow(symbol: String, title: String, text: String, allow: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.orange)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(text)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Allow…", action: allow)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusRow: some View {
        if settings.listenWhileHolding {
            HStack(spacing: 8) {
                if let status {
                    Image(systemName: status.isReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(status.isReady ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(status.isReady ? "Uses \(status.title)" : "\(status.title) isn't ready")
                        if !status.detail.isEmpty {
                            Text(status.detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                    Text("Checking…").foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Asked for when the key is the choice, or when Automatic has nothing
    /// better to use than one.
    private var showsKeyField: Bool {
        guard settings.listenWhileHolding else { return false }
        switch settings.transcription {
        case .openAIKey: return true
        case .automatic: return hasSavedKey || (status.map { $0.source != .chatGPT } ?? false)
        case .chatGPT, .onDevice: return false
        }
    }

    @ViewBuilder
    private var keyField: some View {
        LabeledContent {
            HStack(spacing: 8) {
                SecureField("OpenAI API key", text: $keyDraft, prompt: Text(hasSavedKey ? "Saved in your Keychain" : "sk-…"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                    .onSubmit(saveKey)
                if !keyDraft.isEmpty {
                    Button("Save", action: saveKey)
                } else if hasSavedKey {
                    Button("Remove") {
                        OpenAIKeyStore.delete()
                        hasSavedKey = false
                        keyRevision += 1
                    }
                }
            }
        } label: {
            Text("OpenAI API key")
            if keySaveFailed {
                Text("Couldn't save it in the Keychain.").foregroundStyle(.red)
            } else {
                Text(settings.transcription == .automatic ? "Used when ChatGPT isn't connected." : "Kept in your Keychain.")
            }
        }
    }

    private func footer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Actions

    private func saveKey() {
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        keySaveFailed = !OpenAIKeyStore.save(key)
        if !keySaveFailed {
            keyDraft = ""
            hasSavedKey = true
            keyRevision += 1
        }
    }

    private func askForAccessibility() {
        Task {
            _ = await model.guideAccessibility()
            refreshGrants()
        }
    }

    private func refreshGrants() {
        screenGranted = CGPreflightScreenCaptureAccess()
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        axTrusted = AXIsProcessTrusted()
    }

    private func chooseFolder() {
        guard let url = model.chooseFolder() else { return }
        let standard = LassoSettings.defaultSaveFolder.standardizedFileURL.path
        settings.saveFolderPath = url.standardizedFileURL.path == standard ? nil : url.path
    }

    private func showFolder() {
        let folder = settings.saveFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    static func openKeyboardSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    static func openPrivacy(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Languages people most often dictate in; Automatic covers the rest.
    static let languages: [(code: String, name: String)] = [
        ("en", "English"), ("de", "German"), ("fr", "French"), ("es", "Spanish"), ("it", "Italian"),
        ("pt", "Portuguese"), ("nl", "Dutch"), ("pl", "Polish"), ("sv", "Swedish"), ("tr", "Turkish"),
        ("uk", "Ukrainian"), ("ja", "Japanese"), ("ko", "Korean"), ("zh", "Chinese")
    ]
}
