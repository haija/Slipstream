import AppKit
import ApplicationServices
import Darwin

// Adapters let Slipstream and the isolated lab compile the same tested engine.
var labAcceptsGesture = false
var labTapFault: ((String) -> Void)?
var labTapRecoverableFault: ((String) -> Void)?
func syncKeyboardAuxiliaryTaps() {}
final class SwoopMenu { func recordSwitch() { gSwitchCount += 1 } }
final class LabLog {
    static let shared = LabLog()
    private let queue = DispatchQueue(label: "Slipstream.spaces-log", qos: .utility)
    private let isSelfTest = CommandLine.arguments.contains("--self-test")
    func write(_ message: String) {
        guard !isSelfTest else { return }
        queue.async { log("SPACES \(message)") }
    }
}

// Bounded automatic recovery schedule for transient input-tap timeouts or
// wake-time layout races. Resets automatically after sustained healthy runtime.
struct SpacesRecoveryBackoff {
    static let delays: [TimeInterval] = [0.25, 1.0, 3.0, 10.0]
    static let healthyResetWindow: TimeInterval = 10.0
    private(set) var attempts = 0

    mutating func nextDelay() -> TimeInterval? {
        guard attempts < Self.delays.count else { return nil }
        let delay = Self.delays[attempts]
        attempts += 1
        return delay
    }

    mutating func reset() {
        attempts = 0
    }

    mutating func resetIfHealthy(since startedAt: TimeInterval, at now: TimeInterval) {
        if attempts > 0, now - startedAt >= Self.healthyResetWindow {
            attempts = 0
        }
    }
}

enum SpacesSpeed: Int, CaseIterable {
    case instant, ms100, ms200, ms300, ms400, ms450, ms500, ms600, matched, native

    var duration: TimeInterval? {
        switch self {
        case .instant: return 0
        case .ms100: return 0.1
        case .ms200: return 0.2
        case .ms300: return 0.3
        case .ms400: return 0.4
        case .ms450: return 0.45
        case .ms500: return 0.5
        case .ms600: return 0.6
        case .matched, .native: return nil
        }
    }
    var label: String {
        switch self {
        case .instant: return "Instant"
        case .matched: return "Native pace, no bounce"
        case .native: return "Native animation, with bounce"
        default: return "\(Int((duration! * 1000).rounded())) ms"
        }
    }
}

struct SpacesPreferences {
    var enabled = false
    var trackpadEnabled = false
    var nativePace = true
    var nativeAnimation = false
    var duration = 0.30
    init(_ defaults: UserDefaults) {
        enabled = defaults.bool(forKey: "SlipstreamSpacesEnabled")
        trackpadEnabled = defaults.bool(forKey: "SlipstreamTrackpadEnabled")
        nativePace = defaults.object(forKey: "SlipstreamSpacesNativePace") as? Bool ?? true
        nativeAnimation = defaults.bool(forKey: "SlipstreamSpacesNativeAnimation")
        duration = labClampedDuration(milliseconds:
            (defaults.object(forKey: "SlipstreamSpacesDuration") as? Double ?? 0.30) * 1000)
    }
    func save(_ defaults: UserDefaults) {
        defaults.set(enabled, forKey: "SlipstreamSpacesEnabled")
        defaults.set(trackpadEnabled, forKey: "SlipstreamTrackpadEnabled")
        defaults.set(nativePace, forKey: "SlipstreamSpacesNativePace")
        defaults.set(nativeAnimation, forKey: "SlipstreamSpacesNativeAnimation")
        defaults.set(duration, forKey: "SlipstreamSpacesDuration")
    }
    var speed: SpacesSpeed {
        get {
            if nativeAnimation { return .native }
            if nativePace { return .matched }
            return SpacesSpeed.allCases.filter { $0.duration != nil }.min {
                abs($0.duration! - duration) < abs($1.duration! - duration)
            } ?? .ms300
        }
        set {
            nativeAnimation = newValue == .native
            nativePace = newValue == .matched
            if let value = newValue.duration { duration = value }
        }
    }
}

// Patch/minor releases share the encoder profile. A new major still needs an
// ABI review: symbol presence cannot prove that Dock accepts our event stream.
func spacesHostSupported(major: Int) -> Bool { major == 27 }
private func spacesHostBuild() -> String {
    var size = 0
    guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0 else { return "unknown" }
    var bytes = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return "unknown" }
    return String(cString: bytes)
}

func spacesLayoutValid(_ displays: [[String: Any]]) -> Bool {
    !displays.isEmpty && displays.allSatisfy { display in
        guard let identifier = display["Display Identifier"] as? String, !identifier.isEmpty,
              let current = display["Current Space"] as? [String: Any],
              let currentID = current["id64"] as? NSNumber,
              let spaces = display["Spaces"] as? [[String: Any]], !spaces.isEmpty else { return false }
        let ids = spaces.compactMap { ($0["id64"] as? NSNumber)?.uint64Value }
        return ids.count == spaces.count && ids.allSatisfy { $0 > 0 }
            && Set(ids).count == ids.count && ids.contains(currentID.uint64Value)
    }
}

struct SpacesCompatibility {
    let host: String
    let failure: String?
    var available: Bool { failure == nil }
    var diagnostic: String { "COMPATIBILITY host=\(host) profile=macOS27 result=\(failure ?? "ready")" }
}

// Read-only preflight: never posts input or changes preferences. Run on every
// start/reconnect, not once at init, because the display session can change.
func checkSpacesCompatibility() -> SpacesCompatibility {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    let host = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion) (\(spacesHostBuild()))"
    func result(_ failure: String? = nil) -> SpacesCompatibility {
        SpacesCompatibility(host: host, failure: failure)
    }
    guard spacesHostSupported(major: version.majorVersion) else {
        return result("macOS \(version.majorVersion) needs a desktop-switching compatibility update.")
    }
    guard let connection = cgsMainConnection else { return result("Missing CGSMainConnectionID.") }
    guard let displays = cgsCopyDisplaySpaces else { return result("Missing CGSCopyManagedDisplaySpaces.") }
    guard cgsGetActiveSpace != nil else { return result("Missing CGSGetActiveSpace.") }
    let cid = connection()
    guard cid != 0 else { return result("WindowServer connection unavailable; retry after unlocking.") }
    guard let layout = displays(cid, nil)?.takeRetainedValue() as? [[String: Any]],
          spacesLayoutValid(layout) else {
        return result("Desktop layout unavailable or unrecognized; retry after the display settles.")
    }
    let selected = getSpaceList()
    guard selected.ids.indices.contains(selected.currentIdx) else {
        return result("Cannot resolve the current desktop; retry after the display settles.")
    }
    guard labValidateEncoding() else { return result("Desktop gesture encoding check failed.") }
    return result()
}

// The existing Dock guardian restores Dock settings on process exit. This
// watchdog also covers Spaces-only use when Dock intellihide is disabled.
private final class SpacesHeartbeat {
    private let lock = NSLock()
    private var last = 0.0
    private var armed = false
    private var source: DispatchSourceTimer?
    func start() {
        stop()
        lock.lock(); last = ProcessInfo.processInfo.systemUptime; armed = true; lock.unlock()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let expired = self.armed && ProcessInfo.processInfo.systemUptime - self.last > 5
            self.lock.unlock()
            if expired { _exit(70) }
        }
        source = timer; timer.resume()
    }
    func pulse() { lock.lock(); last = ProcessInfo.processInfo.systemUptime; lock.unlock() }
    func stop() {
        lock.lock(); armed = false; lock.unlock()
        source?.cancel(); source = nil
    }
}

final class SpacesController: NSObject {
    private var preferences = SpacesPreferences(.standard)
    private(set) var active = false
    private var lifecycle = DockLifecycleState()
    private var terminated = false
    private var faultReason: String?
    private var keyboardFaultReason: String?
    private var trackpadFaultReason: String?
    private var recoveryBackoff = SpacesRecoveryBackoff()
    private var sessionToken = 0
    private var startedAt: TimeInterval = 0
    private var wantsService: Bool { preferences.enabled || preferences.trackpadEnabled || trackpadTrial }
    private var generation = 0
    private var layout: [String] = []
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var monitor: Timer?
    private let heartbeat = SpacesHeartbeat()
    private var enabledItem: NSMenuItem?
    private var trackpadItem: NSMenuItem?
    private var trackpadControl: NSButton?
    private var trackpadTrial = CommandLine.arguments.contains("--trackpad-trial")
    private var trackpadMessage = "Trackpad: native."
    private var stateItem: NSMenuItem?
    private var window: NSWindow?
    private var enableControl: NSButton?
    private var durationControl: NSSlider?
    private var durationLabel: NSTextField?
    private var modeControl: NSPopUpButton?
    private var speedButtons: [NSButton] = []
    private var timingHelp: NSTextField?
    private var statusLabel: NSTextField?
    private var message = "Off. Native desktop switching."

    func attach(to menu: NSMenu) {
        gEnabled = false; gAutoFollowEnabled = false; gInstantSwitchEnabled = false
        gTrackpadSwipeEnabled = false; gInstantMissionControlEnabled = false
        gCycleShortcutEnabled = false; gCycleShortcut = nil; gSwitchSpeed = 0
        gMenu = SwoopMenu()
        labTapFault = { [weak self] reason in
            let token = self?.sessionToken ?? -1
            DispatchQueue.main.async {
                guard let self, token == self.sessionToken else { return }
                self.failKeyboard(reason)
            }
        }
        labTapRecoverableFault = { [weak self] reason in
            let token = self?.sessionToken ?? -1
            if Thread.isMainThread {
                self?.handleTransientFault(reason, session: token)
            } else {
                DispatchQueue.main.async {
                    self?.handleTransientFault(reason, session: token)
                }
            }
        }
        applyTiming()
        menu.addItem(.separator())
        let enabled = NSMenuItem(title: "Smooth Keyboard Switching", action: #selector(toggle), keyEquivalent: "")
        enabled.target = self; menu.addItem(enabled); enabledItem = enabled
        let trackpad = NSMenuItem(title: "Faster Trackpad Release (Experimental)", action: #selector(toggleTrackpad), keyEquivalent: "")
        trackpad.target = self; menu.addItem(trackpad); trackpadItem = trackpad
        TrackpadCompletion.shared.onFault = { [weak self] reason in
            guard let self else { return }
            self.trackpadTrial = false
            self.trackpadFaultReason = reason
            self.trackpadMessage = "Trackpad paused: \(reason). Selection retained; use Retry. Keyboard unchanged."
            self.refreshUI()
        }
        TrackpadCompletion.shared.onRecoverableFault = { [weak self] reason in
            let token = self?.sessionToken ?? -1
            if Thread.isMainThread {
                self?.handleTransientFault(reason, session: token)
            } else {
                DispatchQueue.main.async {
                    self?.handleTransientFault(reason, session: token)
                }
            }
        }
        let state = NSMenuItem(title: "Spaces: Off", action: nil, keyEquivalent: "")
        state.isEnabled = false; menu.addItem(state); stateItem = state
        let settings = NSMenuItem(title: "Desktop Switching Settings...", action: #selector(showSettings), keyEquivalent: "")
        settings.target = self; menu.addItem(settings)
        let notices = NSMenuItem(title: "Open Source Notices", action: #selector(showNotices), keyEquivalent: "")
        notices.target = self; menu.addItem(notices)

        layout = displayLayout()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observe(workspace, name) { [weak self] in
                guard let self else { return }
                if name == NSWorkspace.willSleepNotification { self.lifecycle.systemAsleep = true }
                else { self.lifecycle.sessionInactive = true }
                self.stop("Paused for sleep or lock.")
            }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observe(workspace, name) { [weak self] in
                guard let self else { return }
                if name == NSWorkspace.didWakeNotification { self.lifecycle.systemAsleep = false }
                else { self.lifecycle.sessionInactive = false }
                self.resumeLater()
            }
        }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { [weak self] in
            self?.lifecycle.displayAsleep = true; self?.stop("Paused: displays asleep.")
        }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { [weak self] in
            self?.lifecycle.displayAsleep = false; self?.resumeLater()
        }
        observe(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            guard let self, self.layout != displayLayout() else { return }
            self.layout = displayLayout()
            self.stop("Display changed. Reconnecting desktop switching.")
            self.resumeLater()
        }
        refreshUI()
        if wantsService { start() }
        if trackpadTrial {
            DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self] in
                guard let self, self.trackpadTrial else { return }
                self.trackpadTrial = false
                self.updateTrackpad()
                if !self.wantsService { self.stop("Off. Native desktop switching.") }
                LabLog.shared.write("TRACKPAD_TRIAL_EXPIRED temporary override cleared; keyboard unchanged")
            }
        }
        // Show the new controls once on upgrade, without silently enabling input interception.
        if !UserDefaults.standard.bool(forKey: "SlipstreamSpacesIntroduced") {
            UserDefaults.standard.set(true, forKey: "SlipstreamSpacesIntroduced")
            showSettings()
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, action: @escaping () -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { _ in action() }))
    }
    private func applyTiming() {
        labMatchNativePace = preferences.nativePace
        labHorizontalDuration = preferences.duration
        labUseNativeAnimation = preferences.nativeAnimation
    }
    private func start() {
        guard !active, wantsService, !lifecycle.blocked, !terminated else { return }
        // Lifecycle notifications must not retry a failed input stream implicitly.
        if let faultReason { stop(faultReason); return }
        guard AXIsProcessTrusted() else { stop("Accessibility permission required. Enable Slipstream, then retry."); return }
        let compatibility = checkSpacesCompatibility()
        LabLog.shared.write(compatibility.diagnostic)
        if let failure = compatibility.failure {
            stop("\(failure) Native switching retained; selection saved.")
            if spacesHostSupported(major: ProcessInfo.processInfo.operatingSystemVersion.majorVersion),
               let delay = recoveryBackoff.nextDelay() {
                scheduleRecovery(after: delay, reason: "compatibility not ready")
            }
            return
        }
        let hadKeyboardFault = keyboardFaultReason != nil
        let hadTrackpadFault = trackpadFaultReason != nil
        let wantsUnfaultedKeyboard = preferences.enabled && !hadKeyboardFault
        let wantsUnfaultedTrackpad = (preferences.trackpadEnabled || trackpadTrial) && !hadTrackpadFault
        guard wantsUnfaultedKeyboard || wantsUnfaultedTrackpad else {
            refreshUI()
            return
        }
        refreshNaturalScrollingCache()
        applyTiming()
        sessionToken &+= 1
        startedAt = ProcessInfo.processInfo.systemUptime
        gSwitchSpeed = 0.50; gEnabled = true; labAcceptsGesture = true
        active = true
        LabFrameDriver.prepareThread()
        updateKeyboard()
        updateTrackpad()
        let missingKeyboard = wantsUnfaultedKeyboard && !KeyboardSwitching.shared.isRunning
        let missingTrackpad = wantsUnfaultedTrackpad && !TrackpadCompletion.shared.isRunning
        if missingKeyboard || missingTrackpad {
            if missingKeyboard { keyboardFaultReason = nil }
            if missingTrackpad { trackpadFaultReason = nil }
            handleTransientFault("unable to create input tap", session: sessionToken)
            return
        }
        heartbeat.start()
        monitor = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.active else { return }
            self.heartbeat.pulse()
            if !AXIsProcessTrusted() { self.fail("Accessibility permission was removed."); return }
            if (KeyboardSwitching.shared.isRunning || TrackpadCompletion.shared.isRunning) && !LabSharedInputTap.shared.isHealthy {
                self.handleTransientFault("input tap became disabled", session: self.sessionToken)
                return
            }
            self.recoveryBackoff.resetIfHealthy(since: self.startedAt, at: ProcessInfo.processInfo.systemUptime)
        }
        RunLoop.main.add(monitor!, forMode: .common)
        refreshUI(); LabLog.shared.write("START keyboard=\(KeyboardSwitching.shared.isRunning) trackpad=\(TrackpadCompletion.shared.isRunning) continuous=true nativePace=\(preferences.nativePace)")
    }

    private func handleTransientFault(_ reason: String, session: Int) {
        guard !terminated, wantsService, !lifecycle.blocked else { return }
        guard active, session == sessionToken else { return }
        guard AXIsProcessTrusted() else { fail("Accessibility permission was removed."); return }
        if let delay = recoveryBackoff.nextDelay() {
            stop("Reconnecting desktop switching after \(reason).")
            scheduleRecovery(after: delay, reason: reason)
        } else {
            fail("Repeated desktop-switching interruptions (\(reason)).")
        }
    }

    private func scheduleRecovery(after delay: TimeInterval, reason: String) {
        generation += 1
        let token = generation
        LabLog.shared.write("RECOVERY_SCHEDULED reason=\(reason) attempt=\(recoveryBackoff.attempts) delayMs=\(Int(delay * 1000))")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == token, !self.terminated, self.wantsService, !self.lifecycle.blocked else { return }
            self.start()
        }
    }

    private func updateKeyboard() {
        if active && preferences.enabled && keyboardFaultReason == nil {
            if !KeyboardSwitching.shared.isRunning && !KeyboardSwitching.shared.start() {
                KeyboardSwitching.shared.stop()
                keyboardFaultReason = "Unable to create the keyboard input tap."
            }
        } else if KeyboardSwitching.shared.isRunning {
            KeyboardSwitching.shared.stop()
            labFinishAnimation()
        }
        if let keyboardFaultReason, preferences.enabled {
            message = "Keyboard paused: \(keyboardFaultReason) Use Retry."
        } else if KeyboardSwitching.shared.isRunning {
            message = preferences.nativeAnimation ? "Keyboard: native animation." : "Keyboard: smooth Control + Left/Right."
        } else { message = "Keyboard: native." }
        refreshUI()
    }

    private func failKeyboard(_ reason: String) {
        keyboardFaultReason = reason
        updateKeyboard()
        LabLog.shared.write("KEYBOARD_PAUSED reason=\(reason); trackpadRunning=\(TrackpadCompletion.shared.isRunning); no automatic retry")
    }
    private func stop(_ reason: String) {
        generation += 1
        TrackpadCompletion.shared.stop()
        trackpadMessage = "Trackpad: native."
        KeyboardSwitching.shared.stop()
        labAcceptsGesture = false; gEnabled = false
        labFinishAnimation()
        gSwitchSpeed = 0
        monitor?.invalidate(); monitor = nil
        heartbeat.stop(); active = false
        message = reason; refreshUI()
        LabLog.shared.write("STOP \(reason)")
    }
    private func fail(_ reason: String) {
        let message = "Paused: \(reason) Selection retained; use Retry in Desktop Switching Settings."
        faultReason = message
        stop(message)
    }
    private func resumeLater() {
        generation += 1; let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.generation == token, !self.terminated, !self.lifecycle.blocked else { return }
            // Reset transient compatibility backoff across wake/display transitions,
            // while keeping hard faults latched until the user explicitly retries.
            self.recoveryBackoff.reset()
            self.start()
        }
    }
    func shutdown() {
        terminated = true; stop("Slipstream quit.")
        observers.forEach { $0.0.removeObserver($0.1) }; observers.removeAll()
        labTapFault = nil
        labTapRecoverableFault = nil
        TrackpadCompletion.shared.onFault = nil
        TrackpadCompletion.shared.onRecoverableFault = nil
    }
    private func updateTrackpad() {
        if active && (preferences.trackpadEnabled || trackpadTrial) && trackpadFaultReason == nil {
            if TrackpadCompletion.shared.start() {
                trackpadMessage = preferences.nativeAnimation ? "Trackpad: native animation."
                    : (trackpadTrial ? "Trackpad: 3-minute finger-following trial." : "Trackpad: faster settling (experimental).")
            } else {
                trackpadTrial = false
                trackpadFaultReason = "Unable to create the trackpad input tap."
                trackpadMessage = "Trackpad unavailable; selection retained. Native gestures active; use Retry."
            }
        } else {
            TrackpadCompletion.shared.stop()
            if let trackpadFaultReason, preferences.trackpadEnabled {
                trackpadMessage = "Trackpad paused: \(trackpadFaultReason). Use Retry."
            } else { trackpadMessage = "Trackpad: native." }
        }
        refreshUI()
    }
    @objc private func toggleTrackpad() {
        let requested = preferences.trackpadEnabled || trackpadTrial
        trackpadTrial = false
        preferences.trackpadEnabled = !requested
        if preferences.trackpadEnabled { trackpadFaultReason = nil; faultReason = nil }
        preferences.save(.standard)
        if !wantsService { stop("Off. Native desktop switching.") }
        else if !active { start() }
        else { updateTrackpad() }
    }
    @objc private func toggle() {
        preferences.enabled = !preferences.enabled
        preferences.save(.standard)
        if preferences.enabled { keyboardFaultReason = nil }
        if !wantsService { stop("Off. Native desktop switching.") }
        else if !active { faultReason = nil; start() }
        else { updateKeyboard() }
    }
    @objc private func changeDuration(_ sender: NSSlider) {
        guard let speed = SpacesSpeed(rawValue: Int(sender.doubleValue.rounded())) else { return }
        selectSpeed(speed)
    }
    @objc private func chooseDuration(_ sender: NSButton) {
        guard let speed = SpacesSpeed(rawValue: sender.tag) else { return }
        selectSpeed(speed)
    }
    @objc private func changeMode(_ sender: NSPopUpButton) {
        switch sender.indexOfSelectedItem {
        case 1: selectSpeed(.matched)
        case 2: selectSpeed(.native)
        default:
            var custom = preferences
            custom.nativePace = false; custom.nativeAnimation = false
            selectSpeed(custom.speed)
        }
    }
    private func selectSpeed(_ speed: SpacesSpeed) {
        preferences.speed = speed
        preferences.save(.standard); applyTiming(); refreshUI()
        if active { updateKeyboard(); updateTrackpad() }
        LabLog.shared.write("SPEED_SETTING \(speed.label); applies to new transitions")
    }
    @objc private func permission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc private func retry() {
        if wantsService {
            faultReason = nil; keyboardFaultReason = nil; trackpadFaultReason = nil
            recoveryBackoff.reset()
            stop("Retrying."); start()
        }
    }

    static func testFaultPersistence(_ defaults: UserDefaults) {
        let controller = SpacesController()
        controller.preferences = SpacesPreferences(defaults)
        let saved = defaults.dictionaryRepresentation()
        controller.fail("Test desktop acknowledgement fault.")
        precondition(controller.preferences.enabled && controller.preferences.trackpadEnabled)
        precondition(!controller.active && !labAcceptsGesture && !gEnabled)
        precondition(controller.faultReason != nil)
        controller.start() // A direct start must not reopen a hard-faulted session.
        precondition(!controller.active && !labAcceptsGesture && !gEnabled)
        precondition(NSDictionary(dictionary: saved).isEqual(to: defaults.dictionaryRepresentation()))
        var backoff = SpacesRecoveryBackoff()
        precondition(backoff.nextDelay() == 0.25 && backoff.nextDelay() == 1.0 && backoff.nextDelay() == 3.0 && backoff.nextDelay() == 10.0)
        precondition(backoff.nextDelay() == nil)
        backoff.resetIfHealthy(since: 10, at: 19.9)
        precondition(backoff.attempts == 4)
        backoff.resetIfHealthy(since: 10, at: 20.0)
        precondition(backoff.attempts == 0 && backoff.nextDelay() == 0.25)
        print("SPACES_FAULT_PERSISTENCE_PASS saved choices retained, native fallback, bounded transient recovery backoff; no input posted")
    }

    static func testIndependentSelection(_ defaults: UserDefaults) {
        let controller = SpacesController()
        controller.preferences = SpacesPreferences(defaults)
        for keyboard in [false, true] {
            for trackpad in [false, true] {
                controller.preferences.enabled = keyboard
                controller.preferences.trackpadEnabled = trackpad
                precondition(controller.wantsService == (keyboard || trackpad))
            }
        }
        controller.active = true
        gEnabled = true; labAcceptsGesture = true
        controller.failKeyboard("Offline isolation check")
        precondition(controller.active && gEnabled && labAcceptsGesture)
        precondition(controller.preferences.enabled && controller.preferences.trackpadEnabled)
        precondition(controller.keyboardFaultReason != nil && controller.trackpadFaultReason == nil)
        controller.updateKeyboard() // no implicit retry of failed keyboard stream
        precondition(!KeyboardSwitching.shared.isRunning)
        controller.stop("Offline isolation cleanup")
        precondition(!gEnabled && !labAcceptsGesture)
        print("SPACES_INDEPENDENT_INPUTS_PASS four selections; keyboard fault retains shared admission and trackpad selection; no input posted")
    }
    @objc private func showNotices() {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("OpenSource") { NSWorkspace.shared.open(url) }
    }
    private func refreshUI() {
        enabledItem?.state = KeyboardSwitching.shared.isRunning ? .on : (preferences.enabled ? .mixed : .off)
        stateItem?.title = "Spaces: \(message) \(trackpadMessage)"
        let trackpadState: NSControl.StateValue = TrackpadCompletion.shared.isRunning ? .on
            : ((preferences.trackpadEnabled || trackpadTrial) ? .mixed : .off)
        trackpadItem?.state = trackpadState
        trackpadControl?.state = trackpadState
        enableControl?.state = KeyboardSwitching.shared.isRunning ? .on : (preferences.enabled ? .mixed : .off)
        let custom = !preferences.nativeAnimation && !preferences.nativePace
        modeControl?.selectItem(at: preferences.nativeAnimation ? 2 : (preferences.nativePace ? 1 : 0))
        var savedCustom = preferences
        savedCustom.nativeAnimation = false; savedCustom.nativePace = false
        durationControl?.doubleValue = Double(savedCustom.speed.rawValue)
        durationControl?.isEnabled = custom
        durationLabel?.stringValue = custom ? "Duration: \(preferences.speed.label)" : preferences.speed.label
        for button in speedButtons {
            button.isEnabled = custom
            button.state = custom && button.tag == preferences.speed.rawValue ? .on : .off
            button.bezelColor = button.state == .on ? .controlAccentColor : nil
            button.contentTintColor = button.state == .on ? .white : .labelColor
        }
        if preferences.nativeAnimation {
            timingHelp?.stringValue = "The original macOS animation, including its bounce and focus delay. Choose Custom duration to use the slider."
        } else if preferences.nativePace {
            timingHelp?.stringValue = "Automatically matches this display's native pace, without the settling bounce. Choose Custom duration to use the slider."
        } else {
            timingHelp?.stringValue = preferences.duration == 0
                ? "No added animation. Trackpad movement still follows your fingers until release."
                : "Lower time = faster. Applies to keyboard slides and slow swipe releases; quick flicks finish sooner. Click a value or drag the slider."
        }
        statusLabel?.stringValue = "\(message) \(trackpadMessage)"
    }
    @objc func showSettings() {
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 535),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.title = "Slipstream - Desktop Switching"; panel.isReleasedWhenClosed = false
            let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
            stack.translatesAutoresizingMaskIntoConstraints = false
            let title = NSTextField(labelWithString: "Desktop Switching"); title.font = .systemFont(ofSize: 22, weight: .semibold)
            stack.addArrangedSubview(title)
            let info = NSTextField(wrappingLabelWithString: "Keyboard shortcuts, including mouse-generated Control + Left/Right, use continuous slides. Trackpad swipes follow your fingers. Both can be enabled independently and share the timing below. Dock auto-hide is independent.")
            info.preferredMaxLayoutWidth = 594; stack.addArrangedSubview(info)
            let enabled = NSButton(checkboxWithTitle: "Smooth keyboard switching (Control + Left/Right)", target: self, action: #selector(toggle))
            enabled.allowsMixedState = true
            enableControl = enabled; stack.addArrangedSubview(enabled)
            let trackpad = NSButton(checkboxWithTitle: "Faster trackpad release (experimental)", target: self, action: #selector(toggleTrackpad))
            trackpad.allowsMixedState = true
            trackpadControl = trackpad; stack.addArrangedSubview(trackpad)
            let modes = NSPopUpButton(frame: .zero, pullsDown: false)
            modes.addItems(withTitles: ["Custom duration", "Native pace (no bounce)", "macOS original (with bounce)"])
            modes.target = self; modes.action = #selector(changeMode(_:))
            modes.setAccessibilityLabel("Animation mode")
            modeControl = modes
            let modeRow = NSStackView(views: [NSTextField(labelWithString: "Animation:"), modes])
            modeRow.spacing = 12; stack.addArrangedSubview(modeRow)
            let timing = NSTextField(labelWithString: ""); durationLabel = timing; stack.addArrangedSubview(timing)
            timing.font = .monospacedDigitSystemFont(ofSize: 19, weight: .semibold)
            let slider = NSSlider(value: 0, minValue: 0, maxValue: 7, target: self, action: #selector(changeDuration(_:)))
            slider.numberOfTickMarks = 8; slider.allowsTickMarkValuesOnly = true; slider.isContinuous = true
            slider.setAccessibilityLabel("Custom duration; lower is faster. Instant, 100, 200, 300, 400, 450, 500, 600 milliseconds")
            let durationGroup = NSView(); durationGroup.translatesAutoresizingMaskIntoConstraints = false
            let labels = NSStackView(); labels.distribution = .fillEqually; labels.spacing = 0
            for speed in SpacesSpeed.allCases where speed.duration != nil {
                let button = NSButton(title: speed.label, target: self, action: #selector(chooseDuration(_:)))
                button.tag = speed.rawValue; button.setButtonType(.toggle); button.bezelStyle = .rounded
                button.font = .systemFont(ofSize: 12, weight: .medium)
                button.setAccessibilityLabel("Set duration to \(speed.label)")
                speedButtons.append(button); labels.addArrangedSubview(button)
            }
            for view in [slider, labels] { view.translatesAutoresizingMaskIntoConstraints = false; durationGroup.addSubview(view) }
            // Eight equal label columns, with track endpoints centered over the
            // first and last columns (including the native knob's inset).
            NSLayoutConstraint.activate([
                durationGroup.widthAnchor.constraint(equalToConstant: 594),
                slider.topAnchor.constraint(equalTo: durationGroup.topAnchor),
                slider.leadingAnchor.constraint(equalTo: durationGroup.leadingAnchor, constant: 29),
                slider.trailingAnchor.constraint(equalTo: durationGroup.trailingAnchor, constant: -29),
                labels.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 4),
                labels.leadingAnchor.constraint(equalTo: durationGroup.leadingAnchor),
                labels.trailingAnchor.constraint(equalTo: durationGroup.trailingAnchor),
                labels.bottomAnchor.constraint(equalTo: durationGroup.bottomAnchor)])
            durationControl = slider; stack.addArrangedSubview(durationGroup)
            let help = NSTextField(wrappingLabelWithString: "")
            help.font = .systemFont(ofSize: 12); help.textColor = .secondaryLabelColor
            help.preferredMaxLayoutWidth = 594; timingHelp = help; stack.addArrangedSubview(help)
            let state = NSTextField(wrappingLabelWithString: ""); state.preferredMaxLayoutWidth = 594
            statusLabel = state; stack.addArrangedSubview(state)
            stack.addArrangedSubview(NSStackView(views: [
                NSButton(title: "Accessibility Settings", target: self, action: #selector(permission)),
                NSButton(title: "Retry", target: self, action: #selector(retry))]))
            panel.contentView!.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor, constant: 28),
                stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor, constant: -28),
                stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor, constant: 24)])
            panel.center(); window = panel
        }
        refreshUI(); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
}

private func displayLayout() -> [String] {
    NSScreen.screens.map {
        let id = ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        return "\(id):\(NSStringFromRect($0.frame)):\($0.backingScaleFactor):\($0.maximumFramesPerSecond)"
    }.sorted()
}

func testSpacesIntegration() {
    testTrackpadCompletion()
    precondition(labContinuousKeyboard, "Production must use the accepted continuous keyboard path")
    testTapLifecycle(); testKeyboardSwitching(); testAnimationTiming()
    precondition(labValidateEncoding())
    precondition(spacesHostSupported(major: 27)) // No build-number allowlist.
    precondition(!spacesHostSupported(major: 26) && !spacesHostSupported(major: 28))
    let validDisplay: [String: Any] = ["Display Identifier": "Main",
        "Current Space": ["id64": NSNumber(value: 1)],
        "Spaces": [["id64": NSNumber(value: 1)]]]
    precondition(spacesLayoutValid([validDisplay])) // A single desktop is valid.
    var secondDisplay = validDisplay; secondDisplay["Display Identifier"] = "external"
    precondition(spacesLayoutValid([validDisplay, secondDisplay]))
    precondition(!spacesLayoutValid([]) && !spacesLayoutValid([[:]]))
    for spaces: [[String: Any]] in [[], [["id64": 0]], [["id64": 2]],
                                   [["id64": 1], ["id64": 1]], [["id64": 1], [:]]] {
        var malformed = validDisplay; malformed["Spaces"] = spaces
        precondition(!spacesLayoutValid([malformed]))
    }
    var missingCurrent = validDisplay; missingCurrent.removeValue(forKey: "Current Space")
    precondition(!spacesLayoutValid([validDisplay, missingCurrent]))
    print("SPACES_COMPATIBILITY_PASS major profile, single/multiple displays, malformed layouts; no input posted")
    let suite = "Slipstream.SpacesTest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var prefs = SpacesPreferences(defaults)
    precondition(!prefs.enabled && !prefs.trackpadEnabled && prefs.nativePace && !prefs.nativeAnimation && prefs.duration == 0.30)
    prefs.enabled = true; prefs.nativePace = false; prefs.duration = 0.45; prefs.save(defaults)
    let restored = SpacesPreferences(defaults)
    precondition(restored.enabled && !restored.nativePace && restored.duration == 0.45)
    prefs.trackpadEnabled = true; prefs.save(defaults)
    precondition(SpacesPreferences(defaults).trackpadEnabled)
    SpacesController.testFaultPersistence(defaults)
    SpacesController.testIndependentSelection(defaults)
    defaults.set(99.0, forKey: "SlipstreamSpacesDuration")
    precondition(SpacesPreferences(defaults).duration == 0.60)
    for speed in SpacesSpeed.allCases {
        prefs.speed = speed; prefs.save(defaults)
        let loaded = SpacesPreferences(defaults)
        precondition(loaded.speed == speed)
        precondition(loaded.nativeAnimation == (speed == .native))
        precondition(loaded.nativePace == (speed == .matched))
        if let duration = speed.duration { precondition(loaded.duration == duration) }
    }
    print("SPACES_SPEED_PASS all 10 slider choices round-trip, instant/100ms, native passthrough preference")
    precondition(!labAcceptsGesture && gSwipeTap == nil && gGestureEnvelopeTap == nil)
    print("SPACES_INTEGRATION_PASS host gate, preferences, keyboard-only baseline; no input posted")
}
