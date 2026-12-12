import AppKit
import Combine
import XNotchKit
import SwiftUI

enum NotchSurface {
    case closed, dropZone, open
}

/// The shell's transient deformation, apart from the model so that tracking
/// the pointer only re-renders the silhouette, not every page inside it.
@MainActor
final class NotchDeformationState: ObservableObject {
    /// Pointer-driven: proximity pull, hover, lean toward the pointer.
    @Published var attraction = NotchDeformation()
    /// Event-driven: press squash and drop impact.
    @Published var impact = NotchDeformation()
}

/// Owns every visual state change of the shell. Transitions only change state
/// and then call `render`, which derives geometry and every reveal value in one
/// `withAnimation`, so they all ride the same spring and stay in lockstep when
/// interrupted.
@MainActor
final class NotchViewModel: ObservableObject {
    @Published private(set) var surface: NotchSurface = .closed
    @Published private(set) var page: OpenPage = .shelf
    @Published private(set) var geometry: NotchShellGeometry
    let deformation = NotchDeformationState()

    @Published private(set) var dropReveal: CGFloat = 0
    @Published private(set) var openReveal: CGFloat = 0
    @Published private(set) var shelfReveal: CGFloat = 0
    @Published private(set) var mediaOpenReveal: CGFloat = 0
    @Published private(set) var trayWingsReveal: CGFloat = 0
    @Published private(set) var headphonesReveal: CGFloat = 0
    @Published private(set) var alertReveal: CGFloat = 0
    /// The extension alert in the wings, or the one waiting for the notch to close.
    @Published private(set) var alert: ExtensionAlert?
    @Published private(set) var activityReveal: CGFloat = 0
    /// The extension activity in the wings; kept a moment after it ends, while they fold away.
    @Published private(set) var shownActivity: ExtensionAlert?
    @Published private(set) var mediaWingsReveal: CGFloat = 0
    /// 0 = shared media elements sit in the wings, 1 = in the open layout.
    @Published private(set) var mediaPlacement: CGFloat = 0
    @Published private(set) var mediaHover: CGFloat = 0
    @Published private(set) var pillsReveal: CGFloat = 0
    @Published private(set) var highlightedPill: OpenPage?
    /// Reveal progress per extension page, keyed by `OpenPage.id`.
    @Published private(set) var extensionReveal: [String: CGFloat] = [:]
    @Published private(set) var eyesReveal: CGFloat = 0
    /// The onboarding draws its own notch over this one and owns the pointer.
    @Published private(set) var isPresentingOnboarding = false
    /// False while the window can't be seen: a fullscreen space, the Lock
    /// Screen, displays asleep. Timelines inside pause.
    @Published var isOnScreen = true

    @Published private(set) var hoveredDropTarget: DropTarget?
    /// Extensions' faces in the drop zone, read when a drag reaches the notch.
    @Published private(set) var dropFaces: [FaceDropTarget] = []
    @Published private(set) var notchSize: CGSize

    @Published private(set) var canvasSize: CGSize
    private(set) var pageLimit: CGFloat

    let services: NotchServices
    let shelf: ShelfStore
    let media: NowPlayingService
    let extensions: ExtensionManager
    let headphones: HeadphonesMonitor
    let preferences = Preferences.shared
    let eyes = NotchEyes()
    /// Tile frames in canvas coordinates, reported by the shelf layout.
    var tileFrames: [UUID: CGRect] = [:]
    /// Asks the controller to re-read the pointer after AppKit swallowed events (drag sessions).
    var onPointerSyncNeeded: (() -> Void)?
    var onOpenSettings: ((SettingsPane?) -> Void)?

    private(set) var isPointerInside = false
    private var isPressed = false
    private var isDraggingOut = false
    private var showsTrayWings = false
    private var showsHeadphones = false
    private var showsAlert = false
    /// Extensions' work under way, oldest first; the newest shows.
    private var activities: [ExtensionAlert] = []
    /// Who wants the eyes up: the onboarding, a permission guide, an extension.
    private var eyesReasons: Set<EyesReason> = []
    /// Extensions' eyes on their way out, after a farewell.
    private var watchEndWork: [ExtensionID: DispatchWorkItem] = [:]
    /// Media wings stay up while playing and for a moment after pausing.
    private(set) var mediaActive = false
    private var pendingWingsToast = false
    private var pillsWanted = false
    /// Whether this display last fed the shared extension pointer.
    private var publishesPointer = false
    private var collapseWork: DispatchWorkItem?
    /// Extensions waiting on an answer the user asked for; the notch stays open for them.
    private var holds: Set<ExtensionID> = []
    private var trayWingsWork: DispatchWorkItem?
    private var headphonesWork: DispatchWorkItem?
    private var alertWork: DispatchWorkItem?
    private var mediaIdleWork: DispatchWorkItem?
    private var mediaGoneWork: DispatchWorkItem?
    private var pillsWork: DispatchWorkItem?
    private var cancellables: Set<AnyCancellable> = []

    private let mediaIdleDelay: TimeInterval = 6

    init(notchSize: CGSize, availableHeight: CGFloat, services: NotchServices) {
        self.notchSize = notchSize
        pageLimit = NotchMetrics.pageLimit(notch: notchSize, availableHeight: availableHeight)
        canvasSize = NotchMetrics.canvasSize(notch: notchSize, tallestPage: 0)
        self.services = services
        shelf = services.shelf
        media = services.media
        extensions = services.extensions
        headphones = services.headphones
        geometry = NotchMetrics.closed(notchSize)
        if services.isStarted {
            extensionPages = Self.pages(of: extensions)
            canvasSize = requiredCanvas
        }
        // A paused track can add a destination without changing the wings.
        media.$track.map { $0 != nil }.removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, pillsActive else { return }
                render(Motion.reduceMotion ? nil : Self.pillsSpring)
            }
            .store(in: &cancellables)
        media.$track
            .sink { [weak self] track in self?.mediaChanged(track) }
            .store(in: &cancellables)

        extensions.$pagesRevision
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.extensionPagesChanged() }
            .store(in: &cancellables)
        preferences.$showsMediaInNotch
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.mediaPreferenceChanged() }
            .store(in: &cancellables)
        preferences.$showsHeadphonesInNotch
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.headphonesPreferenceChanged() }
            .store(in: &cancellables)
        // Synchronous, so a dropped icon lands in the same transaction it was let go in.
        preferences.$pageOrder
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        preferences.$musicWingIndicator
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        preferences.$hiddenPages
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.hiddenPagesChanged() }
            .store(in: &cancellables)
        preferences.$pillsIconOnlyChoice
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.previewPills()
            }
            .store(in: &cancellables)
    }

    private var servicesStarted: Bool { services.isStarted }

    func servicesDidStart() {
        extensionPagesChanged()
    }

    func setPresentingOnboarding(_ presenting: Bool) {
        guard presenting != isPresentingOnboarding else { return }
        if presenting { close() }
        isPresentingOnboarding = presenting
        onPointerSyncNeeded?()
    }

    var pillsIconOnly: Bool { PillLabels.iconOnly(preferences, extensions) }
    var musicWingIndicator: MusicWingIndicator { preferences.musicWingIndicator }

    var hasMedia: Bool { media.track != nil && preferences.showsMediaInNotch }
    private var showsMediaActivity: Bool { mediaActive && preferences.showsMediaInNotch }

    var showsEyes: Bool { !eyesReasons.isEmpty }

    var restingGeometry: NotchShellGeometry {
        if showsEyes { return NotchMetrics.eyes(notchSize) }
        if showsHeadphones { return NotchMetrics.headphonesWings(notchSize) }
        if showsAlert {
            if let message = alert?.message { return NotchMetrics.message(notchSize, text: message.text) }
            return NotchMetrics.alertWings(notchSize)
        }
        if showsTrayWings { return NotchMetrics.wings(notchSize) }
        if !activities.isEmpty { return NotchMetrics.alertWings(notchSize) }
        if showsMediaActivity { return NotchMetrics.mediaWings(notchSize) }
        return NotchMetrics.closed(notchSize)
    }

    var destinationGrid: DestinationGrid {
        DestinationGrid(count: destinationInfos.count, resting: restingGeometry, iconOnly: pillsIconOnly)
    }

    var targetGeometry: NotchShellGeometry {
        switch surface {
        case .closed: return pillsWanted ? destinationGrid.geometry : restingGeometry
        case .dropZone: return DropZoneLayout.geometry(faces: dropFaces.count)
        case .open:
            if page == .media { return NotchMetrics.media(notchSize) }
            if let ext = extensionPages.first(where: { $0.page == page }) {
                return NotchMetrics.extensionPage(contentHeight: min(pageLimit, ext.descriptor.contentHeight), notch: notchSize)
            }
            return NotchMetrics.shelf
        }
    }

    /// Whether a click lands on the closed media wings' play/pause glyph.
    var showsMediaWings: Bool {
        surface == .closed && !showsEyes && !showsHeadphones && !showsAlert && !showsTrayWings && activities.isEmpty
            && showsMediaActivity
    }

    /// Whether the closed wings show an extension's activity.
    private var showsActivityWings: Bool {
        surface == .closed && !showsEyes && !showsHeadphones && !showsAlert && !showsTrayWings && !activities.isEmpty
    }

    /// Re-read when an extension reports its pages changed, not per render.
    private(set) var extensionPages: [ExtensionPage] = []

    private static func pages(of extensions: ExtensionManager) -> [ExtensionPage] {
        extensions.pageProviders.flatMap { id, provider in
            provider.pages.map { descriptor in
                var descriptor = descriptor
                let height = descriptor.contentHeight
                descriptor.contentHeight = height.isFinite ? max(0, height) : 0
                return ExtensionPage(page: .extensionPage(id, descriptor.id), extensionID: id,
                                     descriptor: descriptor, provider: provider)
            }
        }
    }

    var destinationInfos: [PageInfo] {
        var infos: [PageInfo] = []
        if hasMedia { infos.append(PageInfo(page: .media, title: "Music", symbol: "music.note", badge: 0)) }
        infos.append(PageInfo(page: .shelf, title: "Tray", symbol: "tray.full.fill", badge: shelf.items.count))
        infos += extensionPages.filter { !preferences.hiddenPages.contains($0.page.id) }.map {
            PageInfo(page: $0.page, title: $0.descriptor.title, symbol: $0.descriptor.symbol, badge: $0.descriptor.badge ?? 0)
        }
        return PageOrder.sorted(infos, by: preferences.pageOrder)
    }

    /// Rearranged by dragging an icon in the header, or in Settings.
    func movePage(_ page: OpenPage, to index: Int) {
        let order = PageOrder.moving(page, to: index, among: destinationInfos, in: preferences.pageOrder)
        guard order != preferences.pageOrder else { return }
        preferences.pageOrder = order
    }

    var destinations: [OpenPage] { destinationInfos.map(\.page) }
    var defaultDestination: OpenPage { hasMedia ? .media : .shelf }
    /// What a click on the notch body opens: the showing alert's page, or the default.
    var bodyDestination: OpenPage {
        if showsAlert, let page = alert?.page, destinations.contains(page) { return page }
        if showsActivityWings, let page = activities.last?.page, destinations.contains(page) { return page }
        return defaultDestination
    }
    /// The pills (or their pending appearance) extend the hover region.
    var pillsActive: Bool { surface == .closed && (pillsWanted || pillsReveal > 0) }

    private static let pillsSpring = Animation.spring(response: 0.38, dampingFraction: 0.78)

    private var requiredCanvas: CGSize {
        let tallest = extensionPages.map { $0.descriptor.contentHeight }.max() ?? 0
        return NotchMetrics.canvasSize(notch: notchSize, tallestPage: min(pageLimit, tallest))
    }

    func updateNotchSize(_ size: CGSize, availableHeight: CGFloat) {
        notchSize = size
        pageLimit = NotchMetrics.pageLimit(notch: size, availableHeight: availableHeight)
        canvasSize = requiredCanvas
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { render(nil) }
    }

    private func render(_ animation: Animation?) {
        let placement: CGFloat = surface == .open ? 1 : 0
        if mediaOpenReveal == 0, mediaWingsReveal == 0, mediaPlacement != placement {
            // Invisible elements jump instead of travelling across the shell.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { mediaPlacement = placement }
        }
        withAnimation(animation) {
            geometry = targetGeometry
            dropReveal = surface == .dropZone ? 1 : 0
            openReveal = surface == .open ? 1 : 0
            shelfReveal = surface == .open && page == .shelf ? 1 : 0
            mediaOpenReveal = surface == .open && page == .media ? 1 : 0
            extensionReveal = Dictionary(uniqueKeysWithValues: extensionPages.map {
                ($0.page.id, surface == .open && page == $0.page ? CGFloat(1) : 0)
            })
            headphonesReveal = surface == .closed && showsHeadphones && !showsEyes ? 1 : 0
            alertReveal = surface == .closed && showsAlert && !showsHeadphones && !showsEyes ? 1 : 0
            trayWingsReveal = surface == .closed && showsTrayWings && !showsAlert && !showsHeadphones && !showsEyes ? 1 : 0
            activityReveal = showsActivityWings ? 1 : 0
            eyesReveal = surface == .closed && showsEyes ? 1 : 0
            mediaWingsReveal = showsMediaWings ? 1 : 0
            // Elements on their way out fade where they are.
            if mediaOpenReveal > 0 || mediaWingsReveal > 0 { mediaPlacement = placement }
            mediaHover = showsMediaWings && isPointerInside ? 1 : 0
            pillsReveal = surface == .closed && pillsWanted ? 1 : 0
        }
    }

    // MARK: Pointer

    /// `pull` is 0...1 proximity, `lean` is -1...1 horizontal pointer side.
    func updatePointer(pull: CGFloat, inside: Bool, lean: CGFloat, isFileDrag: Bool) {
        guard surface == .closed, !Motion.reduceMotion || inside else { return }
        let hover: CGFloat = inside ? 1 : 0
        let target: NotchDeformation
        if isFileDrag {
            target = NotchDeformation(width: 44 * pull, height: 16 * pull,
                                      offsetX: 10 * lean * pull, shadow: 0.7 * pull)
        } else {
            target = NotchDeformation(width: 10 * pull + 14 * hover, height: 2 * pull + 2.5 * hover,
                                      offsetX: 4 * lean * pull, shadow: 0.25 * pull + 0.75 * hover)
        }
        guard !target.isClose(to: deformation.attraction) else { return }
        withAnimation(Motion.track) { deformation.attraction = target }
    }

    func pointerEntered() {
        guard !isPointerInside else { return }
        isPointerInside = true
        cancelCollapse()
        updateMediaHover()
        schedulePills()
    }

    func pointerExited() {
        guard isPointerInside else { return }
        isPointerInside = false
        shelf.hoveredID = nil
        if isPressed {
            isPressed = false
            withAnimation(Motion.press) { deformation.impact = .zero }
        }
        updateMediaHover()
        hidePills()
        if surface == .open && !isDraggingOut { scheduleCollapse() }
    }

    // MARK: Pills

    /// A short dwell keeps the pills from flashing when the pointer only
    /// passes over the notch on its way to the menu bar.
    private func schedulePills() {
        guard surface == .closed, !pillsWanted, preferences.showsDestinationPills else { return }
        pillsWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, isPointerInside, surface == .closed else { return }
            pillsWanted = true
            render(Motion.reduceMotion ? nil : Self.pillsSpring)
            onPointerSyncNeeded?()
        }
        pillsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// Shows the pills for a moment without a hover, so a style change in
    /// Settings can be seen where it applies.
    func previewPills() {
        guard surface == .closed, preferences.showsDestinationPills else { return }
        pillsWork?.cancel()
        pillsWanted = true
        render(Motion.reduceMotion ? nil : Self.pillsSpring)
        let work = DispatchWorkItem { [weak self] in
            guard let self, !isPointerInside else { return }
            hidePills()
        }
        pillsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
    }

    private func hidePills() {
        pillsWork?.cancel()
        pillsWork = nil
        guard pillsWanted else { return }
        pillsWanted = false
        highlightedPill = nil
        render(Motion.reduceMotion ? nil : Motion.close)
    }

    /// `pill` is the pill under the pointer; on the notch body the default
    /// destination lights up, over the play/pause glyph nothing does.
    func updatePillHighlight(pill: OpenPage?, onBody: Bool, onMediaGlyph: Bool) {
        var target: OpenPage?
        if pillsWanted {
            if let pill {
                target = pill
            } else if onBody && !onMediaGlyph {
                target = bodyDestination
            }
        }
        guard target != highlightedPill else { return }
        highlightedPill = target
        if target != nil && pill != nil { Haptics.tap() }
    }

    private func updateMediaHover() {
        let target: CGFloat = showsMediaWings && isPointerInside ? 1 : 0
        guard target != mediaHover else { return }
        withAnimation(Motion.content) { mediaHover = target }
    }

    /// `point` is in canvas coordinates (top-left origin), nil when outside.
    func updateShelfHover(at point: CGPoint?) {
        var hovered: UUID?
        if surface == .open, page == .shelf, !isDraggingOut, let point {
            hovered = tileFrames.first { $0.value.contains(point) }?.key
        }
        // The shelf and the pointer are shared by every display's notch; a
        // closed one leaves them to the display that's open.
        if shelf.hoveredID != hovered, surface == .open { shelf.hoveredID = hovered }
        // Extension pages and shelf accessories hover through the published pointer.
        let publishes = surface == .open && !isDraggingOut && (page == .shelf || extensionPages.contains { $0.page == page })
        if publishes || publishesPointer { extensions.pointer.update(publishes ? point : nil) }
        publishesPointer = publishes
    }

    /// Pressing a pill leaves the shell alone; pressing the notch squashes it.
    func pressBegan(onPill: Bool) {
        guard surface == .closed, isPointerInside else { return }
        isPressed = true
        guard !onPill else { return }
        withAnimation(Motion.press) { deformation.impact = NotchDeformation(width: 6, height: -2.5) }
    }

    /// `onMediaGlyph`: the release landed on the closed media wings' play/pause
    /// glyph. `pill`: it landed on a destination pill.
    func pressEnded(onMediaGlyph: Bool, pill: OpenPage?) {
        guard isPressed else { return }
        isPressed = false
        if isPointerInside && pill == nil && onMediaGlyph && showsMediaWings {
            withAnimation(Motion.press) { deformation.impact = .zero }
            media.togglePlayPause()
        } else if isPointerInside {
            let target = pill ?? bodyDestination
            // Before opening, which clears the alert, so the page opens
            // already showing what the alert was about.
            if showsAlert, let alert, alert.page == target { extensions.alertOpened(alert) }
            else if showsActivityWings, let activity = activities.last, activity.page == target {
                extensions.alertOpened(activity)
            }
            open(page: target)
        } else {
            withAnimation(Motion.press) { deformation.impact = .zero }
        }
    }

    // MARK: Open / close

    var isOpen: Bool { surface == .open }

    func open(page target: OpenPage) {
        guard destinations.contains(target) else { return }
        cancelCollapse()
        guard surface != .open else { return selectPage(target) }
        cancelTrayWingsTimer()
        cancelHeadphonesTimer()
        cancelAlertTimer()
        surface = .open
        page = target
        showsTrayWings = false
        showsHeadphones = false
        headphones.dismiss()
        if showsAlert {
            showsAlert = false
            alert = nil
        }
        pillsWanted = false
        pillsWork?.cancel()
        highlightedPill = nil
        withAnimation(Motion.open) {
            deformation.attraction = NotchDeformation(shadow: 1)
            deformation.impact = .zero
        }
        render(Motion.open)
    }

    func selectPage(_ target: OpenPage) {
        guard surface == .open, target != page, destinations.contains(target) else { return }
        page = target
        shelf.hoveredID = nil
        render(Motion.open)
    }

    func close() {
        cancelCollapse()
        guard surface != .closed else { return }
        hoveredDropTarget = nil
        surface = .closed
        withAnimation(Motion.close) {
            deformation.attraction = .zero
            deformation.impact = .zero
        }
        render(Motion.close)
        shelf.hoveredID = nil
        shelf.selection.removeAll()
        if pendingWingsToast {
            pendingWingsToast = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.showTrayWingsToast() }
        }
        if alert != nil, !showsAlert {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.presentAlert() }
        }
    }

    func setDraggingOut(_ dragging: Bool) {
        isDraggingOut = dragging
        if dragging {
            cancelCollapse()
            shelf.hoveredID = nil
        } else {
            onPointerSyncNeeded?()
            if !isPointerInside && surface == .open { scheduleCollapse() }
        }
    }

    func openSettings() {
        close()
        onOpenSettings?(nil)
    }

    func openMediaApp() {
        guard let bundleID = media.track?.bundleIdentifier, !bundleID.isEmpty,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Media

    private func mediaChanged(_ track: NowPlayingTrack?) {
        guard let track else {
            // The adapter can briefly report an empty session between updates.
            guard mediaGoneWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                mediaGoneWork = nil
                guard media.track == nil else { return }
                mediaIdleWork?.cancel()
                mediaIdleWork = nil
                setMediaActive(false)
                if surface == .open && page == .media {
                    page = .shelf
                    render(Motion.open)
                }
            }
            mediaGoneWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
            return
        }
        mediaGoneWork?.cancel()
        mediaGoneWork = nil
        if track.isPlaying {
            mediaIdleWork?.cancel()
            mediaIdleWork = nil
            setMediaActive(true)
        } else if mediaActive && mediaIdleWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                mediaIdleWork = nil
                if media.track?.isPlaying != true { setMediaActive(false) }
            }
            mediaIdleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + mediaIdleDelay, execute: work)
        }
    }

    private func mediaPreferenceChanged() {
        if surface == .open && page == .media && !hasMedia { page = .shelf }
        render(surface == .closed ? Motion.close : Motion.open)
    }

    /// The shelf and Music can't be hidden, so the shelf is where an open, now hidden page goes.
    private func hiddenPagesChanged() {
        objectWillChange.send()
        if !destinations.contains(page) { page = .shelf }
        render(surface == .closed ? nil : Motion.open)
    }

    // MARK: Extensions

    private func extensionPagesChanged() {
        objectWillChange.send()
        extensionPages = Self.pages(of: extensions)
        if !destinations.contains(page) {
            page = .shelf
        }
        // Grow before the spring starts. Keep the outgoing page's room until
        // the morph finishes, even if a provider removes its tallest page.
        let size = requiredCanvas
        if size.height > canvasSize.height { canvasSize = size }
        var transaction = Transaction()
        if size.height < canvasSize.height {
            transaction.addAnimationCompletion(criteria: .removed) { [weak self] in
                guard let self, requiredCanvas == size else { return }
                canvasSize = size
            }
        }
        withTransaction(transaction) { render(surface == .open ? Motion.open : nil) }
    }

    private func setMediaActive(_ active: Bool) {
        guard active != mediaActive else { return }
        mediaActive = active
        if surface == .closed { render(active ? Motion.open : Motion.close) }
    }

    // MARK: Eyes

    enum EyesReason: Hashable {
        case onboarding, permissionGuide
        case extensionWatch(ExtensionID)
    }

    func setEyesVisible(_ visible: Bool, for reason: EyesReason) {
        let wasShowing = showsEyes
        if visible {
            eyesReasons.insert(reason)
        } else {
            eyesReasons.remove(reason)
        }
        guard showsEyes != wasShowing else { return }
        if showsEyes {
            eyes.pointer = NSEvent.mouseLocation
            eyes.expression = .asleep
        }
        if surface == .closed { render(showsEyes ? Motion.open : Motion.close) }
        onPointerSyncNeeded?()
    }

    /// The eyes follow a permission guide across the screen while it's up.
    func watchPermissionGuide(_ frame: NSRect?) {
        if let frame {
            eyes.focus = CGPoint(x: frame.midX, y: frame.maxY - 40)
            if !isPresentingOnboarding && !eyesReasons.contains(.permissionGuide) {
                setEyesVisible(true, for: .permissionGuide)
                eyes.expression = .attentive
            }
        } else {
            eyes.focus = nil
        }
    }

    func permissionGuideFinished(granted: Bool) {
        guard !isPresentingOnboarding else { return }
        eyes.flash(granted ? .happy : .sleepy, for: 1.4)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard PermissionCenter.shared.activeRequest == nil else { return }
            self?.setEyesVisible(false, for: .permissionGuide)
        }
    }

    /// An extension points the eyes at something on screen, opening them if
    /// they're closed. The onboarding and a permission guide come first.
    func watch(_ point: CGPoint?, mood: NotchEyes.Expression, from id: ExtensionID) {
        watchEndWork.removeValue(forKey: id)?.cancel()
        guard !isPresentingOnboarding else { return }
        let reason = EyesReason.extensionWatch(id)
        if !eyesReasons.contains(reason) { setEyesVisible(true, for: reason) }
        guard !eyesReasons.contains(.permissionGuide) else { return }
        eyes.focus = point
        eyes.expression = mood
    }

    func stopWatching(farewell: NotchEyes.Expression?, from id: ExtensionID) {
        let reason = EyesReason.extensionWatch(id)
        guard eyesReasons.contains(reason), watchEndWork[id] == nil else { return }
        let others = eyesReasons.subtracting([reason])
        guard let farewell, others.isEmpty else {
            setEyesVisible(false, for: reason)
            return
        }
        eyes.focus = nil
        eyes.flash(farewell, for: 1.2, then: farewell)
        let work = DispatchWorkItem { [weak self] in
            self?.watchEndWork[id] = nil
            self?.setEyesVisible(false, for: reason)
        }
        watchEndWork[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    // MARK: Keyboard

    /// Returns whether the key was consumed.
    func handleKey(_ event: NSEvent) -> Bool {
        guard surface == .open else { return false }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "," {
            openSettings()
            return true
        }
        // Control-Tab cycles through the full order, including overflow.
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift] {
            let pages = destinations
            if pages.count > 1, let index = pages.firstIndex(of: page) {
                let step = modifiers.contains(.shift) ? -1 : 1
                selectPage(pages[(index + step + pages.count) % pages.count])
                return true
            }
        }
        if event.keyCode == 53 { // Escape
            if page == .shelf && !shelf.selection.isEmpty {
                withAnimation(Motion.content) { shelf.selection.removeAll() }
            } else {
                close()
            }
            return true
        }
        if let ext = extensionPages.first(where: { $0.page == page }) {
            guard let handler = ext.provider as? NotchKeyHandling else { return false }
            let key = NotchKeyPress(characters: event.charactersIgnoringModifiers ?? "", keyCode: event.keyCode,
                                    modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask))
            return handler.handleKey(key, on: ext.descriptor.id)
        }
        guard page == .shelf else { return false }
        let selected = shelf.items.filter { shelf.selection.contains($0.id) }
        switch event.keyCode {
        case 51, 117: // Delete, Forward Delete
            guard !selected.isEmpty else { return false }
            withAnimation(Motion.content) { shelf.remove(shelf.selection) }
            return true
        case 49: // Space
            guard !selected.isEmpty else { return false }
            ShelfActions.quickLook(selected)
            return true
        default:
            break
        }
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return false }
        switch event.charactersIgnoringModifiers {
        case "a":
            withAnimation(Motion.content) { shelf.selection = Set(shelf.items.map(\.id)) }
            return true
        case "c":
            guard !selected.isEmpty else { return false }
            ShelfActions.copy(selected)
            return true
        default:
            return false
        }
    }

    // MARK: File drag

    func fileDragBegan() {
        hideTrayWings()
        hideHeadphones()
        hideAlert()
    }

    func enterDropZone() {
        guard surface == .closed else { return }
        cancelTrayWingsTimer()
        dropFaces = Array(extensions.dropTargets.prefix(DropZoneLayout.maxFaces))
        surface = .dropZone
        showsTrayWings = false
        withAnimation(Motion.open) {
            deformation.attraction = NotchDeformation(shadow: 1)
            deformation.impact = .zero
        }
        render(Motion.open)
        Haptics.tap()
    }

    func exitDropZone() {
        guard surface == .dropZone else { return }
        hoveredDropTarget = nil
        surface = .closed
        withAnimation(Motion.close) { deformation.attraction = .zero }
        render(Motion.close)
    }

    func setHoveredDropTarget(_ target: DropTarget?) {
        guard surface == .dropZone, target != hoveredDropTarget else { return }
        hoveredDropTarget = target
        if target != nil { Haptics.tap() }
    }

    func fileDragEnded() {
        // A successful drop has already moved on to the shelf.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.exitDropZone()
        }
    }

    func performDrop(_ urls: [URL], on target: DropTarget) {
        hoveredDropTarget = nil
        switch target {
        case .shelf:
            receive(urls)
            land()
            surface = .open
            page = .shelf
            render(Motion.open)
            if !isPointerInside { scheduleCollapse() }
        case .airDrop:
            ShelfActions.airDrop(urls)
            exitDropZone()
        case .face(let face):
            extensions.performDrop(urls, on: face)
            Haptics.tap()
            exitDropZone()
        }
    }

    /// Files resolved after the drop (file promises) land on the shelf as they arrive.
    func receive(_ urls: [URL]) {
        let added = withAnimation(Motion.content) { shelf.add(urls) }
        if !added.isEmpty { pendingWingsToast = true }
    }

    /// Squash on arrival, then a rebound that carries the energy away.
    private func land() {
        Haptics.tap()
        guard !Motion.reduceMotion else { return }
        withAnimation(Motion.impact) { deformation.impact = NotchDeformation(width: 14, height: -10) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            withAnimation(Motion.rebound) { self?.deformation.impact = .zero }
        }
    }

    // MARK: Tray wings

    private func showTrayWingsToast() {
        guard surface == .closed, !shelf.items.isEmpty else { return }
        showsTrayWings = true
        render(Motion.open)
        scheduleTrayWingsHide()
    }

    private func scheduleTrayWingsHide() {
        cancelTrayWingsTimer()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if isPointerInside {
                scheduleTrayWingsHide()
            } else {
                hideTrayWings()
            }
        }
        trayWingsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMetrics.wingsToastDuration, execute: work)
    }

    func hideTrayWings() {
        cancelTrayWingsTimer()
        guard showsTrayWings else { return }
        showsTrayWings = false
        render(Motion.close)
    }

    private func cancelTrayWingsTimer() {
        trayWingsWork?.cancel()
        trayWingsWork = nil
    }

    // MARK: Headphones

    /// Headphones or a speaker connected: their wings show for a moment, longer while hovered.
    func showHeadphonesToast() {
        guard surface == .closed, !isPresentingOnboarding else {
            headphones.dismiss()
            return
        }
        let wasShowing = showsHeadphones
        showsHeadphones = true
        if !wasShowing {
            render(Motion.open)
            Haptics.tap()
        }
        scheduleHeadphonesHide()
        onPointerSyncNeeded?()
    }

    private func scheduleHeadphonesHide() {
        cancelHeadphonesTimer()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if isPointerInside {
                scheduleHeadphonesHide()
            } else {
                hideHeadphones()
            }
        }
        headphonesWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMetrics.headphonesToastDuration, execute: work)
    }

    func hideHeadphones() {
        cancelHeadphonesTimer()
        guard showsHeadphones else { return }
        showsHeadphones = false
        render(Motion.close)
        onPointerSyncNeeded?()
        // Keep the device on screen while the wings fold away.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !showsHeadphones else { return }
            headphones.dismiss()
        }
    }

    private func cancelHeadphonesTimer() {
        headphonesWork?.cancel()
        headphonesWork = nil
    }

    private func headphonesPreferenceChanged() {
        if !preferences.showsHeadphonesInNotch { hideHeadphones() }
    }

    // MARK: Extension alerts

    /// Shown now when the notch is closed and idle, otherwise once it closes.
    /// `reshapes`: a message replaces wings or the other way round, so the
    /// shell changes shape even while an alert already shows.
    private func presentAlert(reshapes: Bool = false) {
        guard alert != nil, surface == .closed, !isPresentingOnboarding else { return }
        let wasShowing = showsAlert
        showsAlert = true
        if !wasShowing || reshapes { render(Motion.open) }
        if !wasShowing { Haptics.tap() }
        scheduleAlertHide()
        onPointerSyncNeeded?()
    }

    private func scheduleAlertHide() {
        cancelAlertTimer()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if isPointerInside {
                scheduleAlertHide()
            } else {
                hideAlert()
            }
        }
        alertWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMetrics.alertDuration, execute: work)
    }

    func hideAlert() {
        cancelAlertTimer()
        guard showsAlert else { return }
        showsAlert = false
        render(Motion.close)
        onPointerSyncNeeded?()
        // Keep the alert on screen while the wings fold away.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !showsAlert else { return }
            alert = nil
        }
    }

    private func cancelAlertTimer() {
        alertWork?.cancel()
        alertWork = nil
    }

    // MARK: Collapse

    func setHold(_ held: Bool, from id: ExtensionID) {
        if held {
            holds.insert(id)
            cancelCollapse()
        } else if holds.remove(id) != nil, holds.isEmpty, surface == .open, !isPointerInside, !isDraggingOut {
            scheduleCollapse()
        }
    }

    private func scheduleCollapse() {
        cancelCollapse()
        guard holds.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !isPointerInside, !isDraggingOut, holds.isEmpty else { return }
            close()
        }
        collapseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMetrics.autoCollapseDelay, execute: work)
    }

    private func cancelCollapse() {
        collapseWork?.cancel()
        collapseWork = nil
    }
}

/// Extensions reach the notch through `NotchDisplays`, which hands each call
/// to the display the user is on.
extension NotchViewModel {
    func openSettings(extension id: ExtensionID) {
        close()
        onOpenSettings?(.extensionPane(id))
    }

    func showAlert(_ alert: NotchAlert, eyes: NotchAlertSeverity?, from id: ExtensionID) {
        guard servicesStarted else { return }
        let reshapes = self.alert?.message != nil
        self.alert = ExtensionAlert(alert: alert, extensionID: id, eyes: eyes)
        presentAlert(reshapes: reshapes)
    }

    /// Stays in the closed wings until ended; a newer call updates it in place.
    func showActivity(_ activity: NotchAlert, from id: ExtensionID) {
        guard servicesStarted else { return }
        let entry = ExtensionAlert(alert: activity, extensionID: id)
        let wasShowing = showsActivityWings
        if let index = activities.firstIndex(where: { $0.extensionID == id }) {
            activities[index] = entry
        } else {
            activities.append(entry)
        }
        if shownActivity != activities.last { shownActivity = activities.last }
        if !wasShowing, showsActivityWings {
            render(Motion.open)
            onPointerSyncNeeded?()
        }
    }

    func endActivity(from id: ExtensionID) {
        guard let index = activities.firstIndex(where: { $0.extensionID == id }) else { return }
        let wasShowing = showsActivityWings
        activities.remove(at: index)
        if let newest = activities.last {
            shownActivity = newest
            return
        }
        guard wasShowing else {
            shownActivity = nil
            return
        }
        render(Motion.close)
        onPointerSyncNeeded?()
        // Keep it on screen while the wings fold away.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, activities.isEmpty else { return }
            shownActivity = nil
        }
    }

    func showMessage(_ message: NotchMessage, from id: ExtensionID) {
        guard servicesStarted else { return }
        let reshapes = self.alert?.message == nil
        let stand = NotchAlert(symbol: message.symbol ?? "message.fill", tint: message.tint, title: message.sender,
                               value: "", page: message.page)
        self.alert = ExtensionAlert(alert: stand, extensionID: id, message: message)
        presentAlert(reshapes: reshapes)
    }

    /// Files an extension brought, say from an iPhone, arrive like a drop.
    func addToShelf(_ urls: [URL]) {
        guard servicesStarted else { return }
        receive(urls)
        guard !isPresentingOnboarding else { return }
        land()
        open(page: .shelf)
        if !isPointerInside { scheduleCollapse() }
    }
}

enum Haptics {
    @MainActor static func tap() {
        guard Preferences.shared.hapticsEnabled else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}
