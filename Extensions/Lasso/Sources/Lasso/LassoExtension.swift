import AVFoundation
import AppKit
import LassoCore
import LassoOutput
import LassoOverlay
import LassoRender
import LassoVoice
import SwiftUI
import XNotchKit

@objc(LassoPrincipal)
public final class LassoPrincipal: NSObject, XNotchExtensionPrincipal {
    public override init() { super.init() }
    @MainActor public func makeExtension() -> AnyObject { LassoExtension() }
}

/// The XNotch side of Lasso: the key, the notch page of recent captures,
/// Settings and permissions. The session itself (overlay, voice, export)
/// lives in `LassoController`.
@MainActor
final class LassoExtension: XNotchExtension, NotchPageProviding, SettingsPaneProviding, PermissionRequesting,
    NotchAlertResponding {
    static let id: ExtensionID = "lasso"
    static let pageID = "captures"

    private var host: ExtensionHost?
    private var model: LassoModel?
    private var controller: LassoController?
    private var hotKey: LassoHotKey?
    private var holdKey: HoldKeyMonitor?
    private var shortcutSetting: Watch<LassoShortcut?>?
    private var holdKeySetting: Watch<HoldKey?>?
    /// The keys-taken alert, so a click on it opens Settings.
    private var keysTakenAlert: NotchAlert?
    /// Whether the last capture was pasted into the app, as the controller
    /// reported just before `didFinish`.
    private var lastDelivery: Bool?
    private var isGuiding = false

    func activate(host: ExtensionHost) throws {
        self.host = host
        let settings = LassoSettings(defaults: host.storage.defaults)
        let history = LassoHistory(directory: host.storage.directory.appendingPathComponent("History", isDirectory: true))
        let model = LassoModel(settings: settings, history: history)
        model.tick = { [weak host] in host?.feedback.tick() }
        model.reveal = { [weak host] urls in host?.workspace.reveal(urls) }
        model.openSettings = { [weak host] in host?.notch.openSettings() }
        model.fixScreenRecording = { [weak self] in
            Task { @MainActor in _ = await self?.guideScreenRecording() }
        }
        model.guideAccessibility = { [weak self] in await self?.guideAccessibility() ?? false }
        model.chooseFolder = { [weak host] in
            host?.workspace.chooseFolders(prompt: "Choose", allowsMultiple: false).first
        }
        model.pauseHotKey = { [weak self] paused in self?.setHotKeyPaused(paused) }
        self.model = model

        let hooks = LassoHooks(
            didFinish: { [weak self] export, entry in self?.finished(export, entry) },
            problem: { [weak self] message, needsScreenRecording in self?.report(message, needsScreenRecording) },
            tick: { [weak host] in host?.feedback.tick() },
            delivered: { [weak self] pasted, _ in self?.lastDelivery = pasted })
        controller = LassoController(settings: settings, history: history, hooks: hooks)
        // Shaders compile in the background now, so the first lasso opens without a hitch.
        LassoMetalView.warmUp()

        // Each key's release only ends a hold that key began.
        let key = LassoHotKey(onPress: { [weak self] time in self?.controller?.hotKeyPressed(viaHoldKey: false, at: time) },
                              onRelease: { [weak self] time in self?.controller?.hotKeyReleased(viaHoldKey: false, at: time) })
        hotKey = key
        var firstRegistration = true
        shortcutSetting = Watch({ [weak settings] in settings?.shortcut }) { [weak self, weak key] shortcut in
            guard let self, let key else { return }
            let taken = !key.register(shortcut)
            if self.model?.shortcutTaken != taken { self.model?.shortcutTaken = taken }
            self.model?.shortcutText = shortcut?.display
            if taken, firstRegistration, let shortcut {
                // At launch nobody is looking at Settings: say so in the notch once.
                host.log.info("Lasso keys \(shortcut.display, privacy: .public) are taken by another app")
                let alert = NotchAlert(symbol: "keyboard", tint: "#FF9F0A", title: "Lasso", value: "keys taken",
                                       page: Self.pageID)
                self.keysTakenAlert = alert
                host.notch.showAlert(alert)
            }
            firstRegistration = false
        }

        // fn, right ⌥ or right ⌘ held alone: the same press and release as the keys.
        // Each key owner notices its own missed releases.
        let hold = HoldKeyMonitor(onPress: { [weak self] time in self?.controller?.hotKeyPressed(viaHoldKey: true, at: time) },
                                  onRelease: { [weak self] time in self?.controller?.hotKeyReleased(viaHoldKey: true, at: time) })
        holdKey = hold
        holdKeySetting = Watch({ [weak settings] in settings?.holdKey }) { [weak hold] key in hold?.set(key) }
    }

    func deactivate() {
        controller?.cancel()
        controller = nil
        shortcutSetting?.cancel()
        shortcutSetting = nil
        holdKeySetting?.cancel()
        holdKeySetting = nil
        hotKey?.unregister()
        hotKey = nil
        holdKey?.stop()
        holdKey = nil
        model?.cancelTasks()
        model = nil
        keysTakenAlert = nil
        host = nil
    }

    // MARK: Hot key

    /// Off while Settings records new keys, so pressing the current ones (or
    /// holding the hold key on the way to a combination) records them
    /// instead of starting a lasso.
    private func setHotKeyPaused(_ paused: Bool) {
        guard let hotKey, let model else { return }
        if paused {
            hotKey.unregister()
            holdKey?.set(nil)
        } else {
            let taken = !hotKey.register(model.settings.shortcut)
            if model.shortcutTaken != taken { model.shortcutTaken = taken }
            holdKey?.set(model.settings.holdKey)
        }
    }

    // MARK: Hooks

    private func finished(_ export: LassoExport, _ entry: LassoHistory.Entry) {
        guard let host, let model else { return }
        if model.problem != nil { model.problem = nil }
        let pasted = lastDelivery ?? false
        lastDelivery = nil
        host.notch.showAlert(NotchAlert(symbol: LassoStyle.symbol, tint: LassoStyle.tintHex,
                                        title: pasted ? "Pasted" : "Copied",
                                        value: Self.alertValue(markCount: export.markCount), page: Self.pageID))
        if model.settings.addToTray, !export.imageURLs.isEmpty {
            host.shelf.add(export.imageURLs)
        }
    }

    /// The right wing holds about ten characters: "Copied · 12 marks" would
    /// shrink and then cut off, so "Copied" or "Pasted" is the title beside
    /// the lasso and the count stands alone. Only spoken notes, no marks: "note".
    static func alertValue(markCount: Int) -> String {
        switch markCount {
        case 0: "note"
        case 1: "1 mark"
        default: "\(markCount) marks"
        }
    }

    private func report(_ message: String, _ needsScreenRecording: Bool) {
        guard let host, let model else { return }
        host.log.info("Lasso problem: \(message, privacy: .public)")
        model.problem = LassoProblem(message: message, needsScreenRecording: needsScreenRecording)
        host.notch.showAlert(NotchAlert(symbol: needsScreenRecording ? "rectangle.dashed.badge.record" : "exclamationmark.triangle.fill",
                                        tint: "#FF9F0A", title: "Lasso",
                                        value: needsScreenRecording ? "needs access" : "didn't work", page: Self.pageID))
        if needsScreenRecording {
            Task { _ = await guideScreenRecording() }
        }
    }

    func didOpen(_ alert: NotchAlert) {
        guard let keysTakenAlert, alert == keysTakenAlert else { return }
        self.keysTakenAlert = nil
        host?.notch.openSettings()
    }

    // MARK: Page

    var pages: [NotchPageDescriptor] {
        guard model != nil else { return [] }
        return [NotchPageDescriptor(id: Self.pageID, title: "Lasso", symbol: LassoStyle.symbol,
                                    contentHeight: CapturesPage.contentHeight)]
    }

    func makePageView(for page: NotchPageDescriptor, context: NotchPageContext) -> AnyView {
        guard let model else { return AnyView(EmptyView()) }
        return AnyView(CapturesPage(model: model, isActive: context.isActive, size: context.size))
    }

    // MARK: Settings

    func makeSettingsPane() -> AnyView {
        guard let model else { return AnyView(EmptyView()) }
        return AnyView(LassoSettingsPane(model: model))
    }

    // MARK: Permissions

    var pendingPermissions: [ExtensionPermission] {
        guard let model else { return [] }
        var missing: [ExtensionPermission] = []
        if !CGPreflightScreenCaptureAccess() {
            missing.append(ExtensionPermission(
                id: "screen", title: "Freezing the screen", detail: "Screen Recording",
                reason: "Lasso takes a picture of your screen when you press its key, so you can circle things on it. Nothing is captured otherwise.",
                symbol: "rectangle.dashed.badge.record", tint: LassoStyle.tintHex))
        }
        if model.settings.identifyElements || model.settings.autoPaste, !AXIsProcessTrusted() {
            missing.append(ExtensionPermission(
                id: "accessibility", title: "Naming what you circle", detail: "Accessibility",
                reason: "Lasso tells the agent which button or link you circled, with its text and the page's address, and pastes the capture into the app you were in. It never presses Return.",
                symbol: "hand.point.up.left.fill", tint: LassoStyle.tintHex))
        }
        if model.settings.listenWhileHolding, !VoicePermissions.micAuthorized,
           AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            missing.append(ExtensionPermission(
                id: "mic", title: "Saying what to change", detail: "Microphone",
                reason: "Lasso listens only while you hold its key, and turns what you say into notes on your marks.",
                symbol: "mic.fill", tint: LassoStyle.tintHex))
        }
        return missing
    }

    func requestPermission(_ id: String) async -> Bool {
        switch id {
        case "screen":
            return await guideScreenRecording()
        case "accessibility":
            return await guideAccessibility()
        case "mic":
            if VoicePermissions.micAuthorized { return true }
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else {
                LassoSettingsPane.openPrivacy("Privacy_Microphone")
                return false
            }
            let granted = await VoicePermissions.requestMic()
            if granted, model?.settings.liveCaptions == true || model?.settings.transcription == .onDevice {
                _ = await VoicePermissions.requestSpeech()
            }
            return granted
        default:
            return false
        }
    }

    /// XNotch's guide: System Settings opens at the list, with XNotch to drag in.
    @discardableResult
    private func guideScreenRecording() async -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        guard let guide = host as? PermissionGuiding else { return CGRequestScreenCaptureAccess() }
        guard !isGuiding else { return false }
        isGuiding = true
        defer { isGuiding = false }
        let granted = await guide.guide(.screenRecording, for: Bundle.main.bundleURL) { CGPreflightScreenCaptureAccess() }
        if granted, model?.problem?.needsScreenRecording == true { model?.problem = nil }
        return granted
    }

    private func guideAccessibility() async -> Bool {
        if AXIsProcessTrusted() { return true }
        guard let guide = host as? PermissionGuiding else {
            return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        guard !isGuiding else { return false }
        isGuiding = true
        defer { isGuiding = false }
        return await guide.guide(.accessibility, for: Bundle.main.bundleURL) { AXIsProcessTrusted() }
    }
}
