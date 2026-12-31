import AppKit
import Combine
import Carbon.HIToolbox
import FritzChatUI
import FritzUpdates
import Observation
import SwiftUI
import UserNotifications

private extension NSEvent {
    // Core Graphics pairs the press and release with the same mouse event number.
    var leftClickNumber: Int? {
        guard type == .leftMouseDown || type == .leftMouseUp else { return nil }
        if let number = cgEvent?.getIntegerValueField(.mouseEventNumber), number != 0 {
            return Int(number)
        }
        return eventNumber
    }
}

enum MemorySettingsPage: String, CaseIterable {
    case general = "General", display = "Display", alerts = "Alerts", advanced = "Advanced"

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .display: "macwindow"
        case .alerts: "bell"
        case .advanced: "slider.horizontal.3"
        }
    }
}

@MainActor @Observable
final class MemoryMenuController: NSObject {
    let preferences: MemoryPreferences
    let notifications = MemoryNotifications()
    let recoveryPreview = RecoveryPreview()
    let workspace: Workspace?
    let updater: AppUpdater
    private let readSystem: () -> SystemMemorySample
    var selectedStatus: LocalModelStatus?
    private var revealingAlert = false
    var showingDetails: Bool {
        get { customizing || revealingAlert || preferences.options.initialTab == .details }
        set {
            revealingAlert = false
            preferences.options.initialTab = newValue ? .details : .overview
        }
    }
    var settings: MemorySettingsPage?
    var customizing = false
    var pickingModel = false
    private var pickedModelID: String?
    var expanded = Set<MemorySource>()
    var recording = false
    var shortcutError: String?
    var dismissedUpdate: String?
    var message: String?
    var eventLog = MemoryEventLog()
    var board: MemoryBoard
    var panelLimit = MemoryPanel.maximumHeight
    var chatPresented = false {
        didSet { if oldValue != chatPresented { schedule() } }
    }
    var chatVisible = false {
        didSet { if !observing && chatVisible { observe() } }
    }
    @ObservationIgnored var openWindow: ((String) -> Void)?
    @ObservationIgnored var openAppSettings: (() -> Void)?

    @ObservationIgnored private(set) var item: NSStatusItem?
    @ObservationIgnored private(set) var panel: MemoryPanel?
    @ObservationIgnored private var shortcut = MemoryShortcut()
    @ObservationIgnored private var ticking: Task<Void, Never>?
    @ObservationIgnored private var toast: Task<Void, Never>?
    @ObservationIgnored private var updateObservation: AnyCancellable?
    @ObservationIgnored private var history = MemoryHistory()
    @ObservationIgnored private var alerts = MemoryAlertTracker()
    @ObservationIgnored private var lastStrip: MemoryStrip?
    @ObservationIgnored private var outsideClick: Any?
    @ObservationIgnored private var localClick: Any?
    @ObservationIgnored private var dismissedEventNumber: Int?
    @ObservationIgnored private var observing = false
    private var started = false
    @ObservationIgnored private var fittingWidth: CGFloat?

    init(workspace: Workspace?, updater: AppUpdater, preferences: MemoryPreferences = MemoryPreferences(),
         readSystem: @escaping () -> SystemMemorySample = SystemMemorySample.read) {
        self.workspace = workspace
        self.updater = updater
        self.preferences = preferences
        self.readSystem = readSystem
        board = MemoryBoard(sample: MemorySample(system: .init(total: ProcessInfo.processInfo.physicalMemory)),
                            options: preferences.options, layout: preferences.layout)
        super.init()
    }

    var updateVersion: String? {
        guard case .available(let version, _) = updater.startupState else { return nil }
        return version
    }

    var modelSelection: String? {
        guard let workspace else { return nil }
        if let pickedModelID, workspace.installed.contains(pickedModelID) { return pickedModelID }
        if let resident = workspace.status { return resident.id }
        return workspace.history.chat.model.flatMap { workspace.installed.contains($0) ? $0 : nil }
    }

    func pickModel(_ model: LocalModel) {
        guard let workspace else { return }
        pickedModelID = model.id
        do { try workspace.recordModelSelection(model.id) }
        catch { workspace.storageError = error.localizedDescription }
        back()
    }

    func start() {
        guard !started else { return }
        started = true
        shortcut.toggle = { [weak self] in self?.toggle() }
        notifications.openUsage = { [weak self] in self?.show(revealingAlert: true) }
        UNUserNotificationCenter.current().delegate = notifications
        updateObservation = updater.$startupState.sink { [weak self] _ in
            Task { @MainActor in self?.drawStrip() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayChanged),
                                                          name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayChanged),
                                                          name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        if !observing { observe() }
    }

    func stop() {
        started = false
        chatVisible = false
        deactivate()
        updateObservation = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if UNUserNotificationCenter.current().delegate === notifications {
            UNUserNotificationCenter.current().delegate = nil
        }
    }

    private func deactivate() {
        dismiss()
        if let localClick { NSEvent.removeMonitor(localClick) }
        localClick = nil
        shortcut.clear()
        ticking?.cancel()
        ticking = nil
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        lastStrip = nil
        fittingWidth = nil
        history = MemoryHistory()
        alerts = MemoryAlertTracker()
        eventLog = MemoryEventLog()
    }

    /// Observe model transitions independently of the VM timer. In particular,
    /// a release under pressure must remove the model from the strip immediately.
    private func observe() {
        observing = started || chatVisible
        guard observing else {
            ticking?.cancel()
            return
        }
        withObservationTracking {
            _ = started
            _ = chatVisible
            _ = preferences.options
            _ = preferences.layout
            if preferences.options.enabled || chatVisible {
                _ = workspace?.status
                _ = workspace?.memoryAttempt
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        // The chat window uses the same samples even with the status item off.
        // Only an installed status item records diagnostics or sends alerts.
        guard started, preferences.options.enabled else {
            if item != nil { deactivate() }
            if chatVisible { refresh() } else { ticking?.cancel() }
            return
        }
        if item == nil {
            let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            status.autosaveName = "HanchoMemory"
            status.button?.target = self
            status.button?.action = #selector(clicked(_:))
            // Act on the press. At the display edge AppKit can track the
            // release outside the button, even though the press hit our item.
            status.button?.sendAction(on: [.leftMouseDown, .rightMouseUp])
            item = status
            localClick = NSEvent.addLocalMonitorForEvents(matching: Self.mouseDownEvents) { [weak self] event in
                guard let self else { return event }
                return self.handleLocalMouseDown(event)
            }
        }
        if !shortcut.install(preferences.options.shortcut) { shortcutError = "This shortcut is in use. Choose another." }
        refresh()
    }

    func refresh() {
        var sample = MemorySample(system: readSystem(), model: workspace?.status, attempt: workspace?.memoryAttempt)
        history.update(&sample)
        var options = preferences.options
        if options.maskScreenSharing,
           let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           session["CGSSessionScreenIsShared"] as? Bool == true {
            options.privacy = true
        }
        let previous = board
        // Follow a new resident model, but keep an explicit choice while the
        // current model is still loaded and the user hasn't pressed Load.
        if let id = sample.model?.id, id != previous.sample.model?.id { pickedModelID = id }
        board = MemoryBoard(sample: sample, options: options, layout: preferences.layout)
        schedule()
        guard started, item != nil else { return }
        eventLog.record(board, after: previous, level: preferences.logLevel)
        let changes = alerts.changes(board)
        if !options.privacy { notifications.deliver(changes) }
        drawStrip()
    }

    func resetHistory() {
        history = MemoryHistory()
        refresh()
    }

    private func schedule() {
        ticking?.cancel()
        guard chatVisible || (started && item != nil) else { return }
        let interval = panel != nil || chatPresented || preferences.options.maskScreenSharing
            ? 1 : (item == nil ? 2 : preferences.options.refreshSeconds)
        ticking = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval), tolerance: .milliseconds(150)) }
            catch { return }
            self?.refresh()
        }
    }

    @objc private func displayChanged() {
        fittingWidth = nil
        drawStrip()
        if let panel { resize(panel, to: panel.frame.height) }
    }

    private func drawStrip() {
        guard let button = item?.button else { return }
        let screen = button.window?.screen ?? NSScreen.main
        let rect = screen?.auxiliaryTopRightArea ?? screen?.frame ?? .zero
        let edge = button.window?.frame.maxX ?? rect.maxX
        let space = rect.width > 0 && edge > rect.minX ? edge - rect.minX - 20 : 220
        let width = min(380, max(24, space), fittingWidth ?? .infinity)
        let strip = MemoryStrip(board, width: width, update: updateVersion != nil)
        guard strip != lastStrip else { return }
        if lastStrip?.groups != strip.groups || lastStrip?.warning != strip.warning ||
            lastStrip?.update != strip.update || lastStrip?.labeled != strip.labeled {
            button.image = strip.image()
        }
        lastStrip = strip
        button.toolTip = strip.spoken
        button.setAccessibilityLabel("Hancho memory")
        button.setAccessibilityValue(strip.spoken)
        // The active application's menus can also displace an otherwise
        // fitting item. Recover one column at a time without losing pins.
        guard !strip.groups.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak button] in
            guard let self, let button, let window = button.window, self.lastStrip == strip,
                  let screen = window.screen, window.frame.intersects(screen.frame),
                  !window.occlusionState.contains(.visible),
                  window.isVisible, window.frame.width > 28 else { return }
            self.fittingWidth = min(width - 18, window.frame.width - 18)
            self.drawStrip()
        }
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        handleStatusClick(sender, event: NSApp.currentEvent)
    }

    func handleStatusClick(_ sender: NSStatusBarButton, event: NSEvent?) {
        if let event, event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            dismiss()
            let menu = NSMenu()
            func add(_ title: String, _ action: Selector, _ key: String = "") {
                menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
            }
            add("Open Hancho", #selector(openHancho))
            add("Local Models…", #selector(openModels))
            menu.addItem(.separator())
            add("Memory Settings…", #selector(openPreferences), ",")
            add("Privacy Mode", #selector(togglePrivacy))
            menu.items.last?.state = preferences.options.privacy ? .on : .off
            menu.addItem(.separator())
            add("Quit Hancho", #selector(quit), "q")
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 3), in: sender)
        } else {
            // The menu bar may forward a click even when its global press
            // missed our reported button frame. That press already closed us.
            if let number = event?.leftClickNumber, number == dismissedEventNumber {
                dismissedEventNumber = nil
                return
            }
            toggle()
        }
    }

    func toggle() {
        if panel == nil { show() } else { dismiss() }
    }

    @objc func openPreferences() { show(page: .general) }

    // Only one dashboard is visible at a time. Both presentations use the
    // same preferences, readings and actions, and start with fresh navigation.
    private func resetDashboard(revealingAlert: Bool = false, page: MemorySettingsPage? = nil) {
        self.revealingAlert = revealingAlert
        pickingModel = false
        settings = page
        customizing = false
        expanded.removeAll()
        recording = false
    }

    func toggleChatPopover() {
        if chatPresented { dismiss(); return }
        dismiss()
        refresh()
        resetDashboard()
        panelLimit = MemoryPanel.maximumHeight
        chatPresented = true
    }

    func show(revealingAlert: Bool = false, page: MemorySettingsPage? = nil) {
        if !preferences.options.enabled { preferences.options.enabled = true }
        if item == nil, started {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.item != nil else { return }
                self.show(revealingAlert: revealingAlert, page: page)
            }
            return
        }
        guard let button = item?.button else { return }
        dismissedEventNumber = nil
        chatPresented = false
        resetDashboard(revealingAlert: revealingAlert, page: page)
        if panel == nil {
            let panel = MemoryPanel(menu: self)
            self.panel = panel
            outsideClick = NSEvent.addGlobalMonitorForEvents(matching: Self.mouseDownEvents) { [weak self] event in
                self?.handleMouseDown(event)
            }
        }
        refresh()
        guard let panel else { return }
        resize(panel, to: 500)
        panel.makeKeyAndOrderFront(nil)
        panel.level = .statusBar
        button.highlight(true)
    }

    private var statusButtonFrame: NSRect {
        guard let button = item?.button, let window = button.window else { return .zero }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    func resize(_ panel: MemoryPanel, to height: CGFloat) {
        guard panel === self.panel, let button = item?.button,
              let screen = button.window?.screen ?? NSScreen.main else { return }
        let frame = screen.visibleFrame.insetBy(dx: 6, dy: 6)
        // AppKit can report an empty or offscreen button while attaching
        // the status item. A shortcut can also open it while it is hidden.
        let anchor = statusButtonFrame
        let attached = anchor.intersects(screen.frame) && anchor.maxY >= frame.maxY
        let top = attached ? min(frame.maxY, anchor.minY - 5) : frame.maxY
        panelLimit = min(MemoryPanel.maximumHeight, top - frame.minY)
        let size = CGSize(width: MemoryPanel.width, height: min(panelLimit, ceil(height)))
        let center = attached ? anchor.midX : frame.maxX
        let x = min(max(frame.minX, center - size.width / 2), frame.maxX - size.width)
        panel.setFrame(CGRect(origin: CGPoint(x: x.rounded(), y: top - size.height), size: size), display: true)
        panel.invalidateShadow()
    }

    private static let mouseDownEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

    // CGRect.contains excludes maxY. The system menu bar extends each
    // item's target through the top pixel, including any inset above it.
    private func isAboveStatusButton(_ point: NSPoint) -> Bool {
        let button = statusButtonFrame
        guard let screen = item?.button?.window?.screen, button.intersects(screen.frame) else { return false }
        return point.x >= button.minX && point.x < button.maxX &&
            point.y >= button.maxY && point.y <= screen.frame.maxY
    }

    private func handleLocalMouseDown(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window else { return event }
        if let button = item?.button, window == button.window, event.type == .leftMouseDown,
           event.modifierFlags.intersection([.command, .control]).isEmpty,
           isAboveStatusButton(window.convertPoint(toScreen: event.locationInWindow)) {
            // The press reached our status window but would miss the view
            // during hit testing. Consume it so it can only toggle once.
            handleStatusClick(button, event: event)
            return nil
        }
        handleMouseDown(event)
        return event
    }

    func handleMouseDown(_ event: NSEvent) {
        guard let panel else { return }
        let point = event.locationInWindow
        let screenPoint: NSPoint
        if let window = event.window {
            guard window != panel, window != item?.button?.window, window.parent != panel,
                  window.level < .popUpMenu else { return }
            screenPoint = window.convertPoint(toScreen: point)
        } else {
            screenPoint = point
        }
        // A global copy can arrive before the press in our status window.
        guard !statusButtonFrame.contains(screenPoint), !isAboveStatusButton(screenPoint) else { return }
        dismiss(pressNumber: event.leftClickNumber)
    }

    func dismiss(pressNumber: Int? = nil) {
        chatPresented = false
        dismissedEventNumber = pressNumber
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        outsideClick = nil
        toast?.cancel()
        message = nil
        recording = false
        panel?.orderOut(nil)
        panel?.contentViewController = nil
        panel = nil
        item?.button?.highlight(false)
        schedule()
    }

    func announce(_ text: String) {
        message = text
        toast?.cancel()
        toast = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.message = nil
        }
    }

    func back() {
        if pickingModel { pickingModel = false }
        else if recording { recording = false }
        else if settings != nil { settings = nil }
        else if customizing { customizing = false }
        else { dismiss() }
    }

    func keyDown(_ event: NSEvent) -> Bool {
        if pickingModel {
            if event.keyCode == kVK_Escape { back(); return true }
            return false
        }
        if recording {
            if event.keyCode == kVK_Escape { recording = false }
            else if event.keyCode == kVK_Delete { clearShortcut() }
            else if let combo = MenuShortcut(event: event) {
                if shortcut.install(combo) {
                    preferences.options.shortcut = combo
                    shortcutError = nil
                    recording = false
                } else { shortcutError = "This shortcut is in use. Choose another." }
            } else { shortcutError = "Use ⌘, ⌃ or ⌥ with a letter, number or Space." }
            return true
        }
        let modifiers = event.modifierFlags.intersection([.shift, .command, .control, .option])
        if modifiers == .command {
            switch event.charactersIgnoringModifiers {
            case ",": settings = settings == nil ? .general : nil
            case "r": refresh(); announce("Updated now")
            case "z": preferences.undo()
            default: return false
            }
        } else if modifiers.isEmpty && event.keyCode == kVK_Escape {
            back()
        } else if modifiers.isEmpty && event.keyCode == kVK_Return {
            if settings != nil || customizing { back() } else { openModels() }
        } else { return false }
        return true
    }

    func clearShortcut() {
        shortcut.clear()
        recording = false
        preferences.options.shortcut = nil
        shortcutError = nil
    }

    @objc func openHancho() { dismiss(); NSApp.activate(); openWindow?("main") }
    func openRecovery() { dismiss(); NSApp.activate(); openWindow?("memory-recovery") }
    @objc func openModels() { dismiss(); NSApp.activate(); openWindow?("local-models") }
    @objc func togglePrivacy() { preferences.options.privacy.toggle() }
    @objc func quit() { dismiss(); NSApp.terminate(nil) }

    func checkUpdates() { dismiss(); NSApp.activate(); updater.checkForUpdates() }
}

final class MemoryPanel: NSPanel {
    static let width: CGFloat = 356
    static let maximumHeight: CGFloat = 580
    private weak var menuController: MemoryMenuController?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(menu: MemoryMenuController) {
        menuController = menu
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 500),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        level = .statusBar
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let content = MemoryMenuView(menu: menu)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { [weak self] height in
                // setFrame lays out synchronously. Finish this layout pass first
                // and only resize the panel that requested it.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.menuController?.resize(self, to: height)
                }
            }
        let host = NSHostingController(rootView: content)
        host.sizingOptions = []
        contentViewController = host
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, menuController?.keyDown(event) == true { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, menuController?.keyDown(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}
