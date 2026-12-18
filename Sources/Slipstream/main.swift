import AppKit
import ApplicationServices
import Darwin

@_silgen_name("CoreDockGetAutoHideEnabled") private func autoHide() -> Bool
@_silgen_name("CoreDockSetAutoHideEnabled") private func setAutoHide(_ value: Bool)
@_silgen_name("CoreDockGetTileSize") private func dockTileSize() -> Float
@_silgen_name("CoreDockSetTileSize") private func setDockTileSize(_ value: Float, _ persist: Bool) -> Int32

// Dock.app converts normalized tile size via `Int(Double(size) * 112.0 + 16.0)`
// (truncating toward zero), while CoreDockGetTileSize returns Float((px - 16) / 112).
// Rounding to nearest integer pixel and adding +0.25 px prevents 1 px drift for
// tile sizes whose Float32 fraction rounds slightly below the integer boundary.
func safeDockTileSize(from raw: Float) -> Float {
    let clamped = min(max(Double(raw), 0.0), 1.0)
    let pixels = (clamped * 112.0 + 16.0).rounded()
    return min(1.0, max(0.0, Float((pixels + 0.25 - 16.0) / 112.0)))
}

func setDockShowOverride() {
    let size = safeDockTileSize(from: dockTileSize())
    _ = setDockTileSize(size, false)
}

// Resets Dock.app's internal DockServicesSetTileSize flag and re-applies the
// show override regardless of whether the flag is currently 0 or 1. Exiting
// Mission Control / Exposé / Show Desktop flips autoHideOn=1 while leaving the
// flag at 1, making persist=false alone a no-op until persist=true clears it.
func cycleDockShowOverride() {
    let size = safeDockTileSize(from: dockTileSize())
    _ = setDockTileSize(size, true)
    _ = setDockTileSize(size, false)
}

func clearDockShowOverride(assumeActive: Bool) {
    let size = safeDockTileSize(from: dockTileSize())
    if !assumeActive {
        // Dock.app toggles its DockServicesSetTileSize flag on persist=true if
        // the flag was 0; setting persist=false first makes cleanup idempotent.
        _ = setDockTileSize(size, false)
    }
    _ = setDockTileSize(size, true)
}

let arguments = CommandLine.arguments
#if SLIPSTREAM_APP
let isApp = true
#else
let isApp = false
#endif
let appName = isApp ? "Slipstream" : "Slipstream Lab"
let isTestRun = arguments.contains { $0.hasSuffix("smoke-test") }
let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/\(appName)/session.log")
try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
func log(_ message: String) {
    if arguments.contains("--self-test") { return }
    if isApp && !isTestRun && ["FOCUS ", "MAXIMIZE_DIAG ", "MAXIMIZE_RESET ", "CLEAR "].contains(where: message.hasPrefix) { return }
    let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard fd >= 0 else { return }
    _ = fchmod(fd, 0o600)
    var info = stat()
    if isApp, fstat(fd, &info) == 0, info.st_size > 2_000_000 { _ = ftruncate(fd, 0) }
    let stamp = ISO8601DateFormatter()
    stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds] // ms: input timing diagnostics
    let data = Data("\(stamp.string(from: Date())) \(getpid()) \(message)\n".utf8)
    data.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
    close(fd)
}
// The user's own Dock auto-hide setting. Saved once and used for every restore.
// Re-reading it when Slipstream starts can be unreliable right after wake, when
// macOS briefly reports the Dock as shown.
enum UserDockPreference {
    static let key = "SlipstreamUserAutoHide"
    static func original() -> Bool {
        if let saved = UserDefaults.standard.object(forKey: key) as? Bool { return saved }
        let current = autoHide()
        UserDefaults.standard.set(current, forKey: key)
        return current
    }
    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

func rectText(_ r: CGRect) -> String {
    String(format: "%.0f,%.0f %.0fx%.0f", r.minX, r.minY, r.width, r.height)
}
func restoreDock(_ original: Bool, reason: String, clearOverride: Bool = false) {
    if clearOverride {
        clearDockShowOverride(assumeActive: false)
    }
    if autoHide() != original {
        setAutoHide(original)
        usleep(200_000)
    }
    log("RESTORED reason=\(reason) autohide=\(autoHide()) expected=\(original) clearedOverride=\(clearOverride)")
}

struct DockGuardianLease {
    private(set) var paused = false
    private(set) var overrideActive = false
    mutating func receive(_ byte: UInt8) {
        if byte == 2 { paused = true }
        if byte == 3 { paused = false }
        if byte == 4 { overrideActive = true }
        if byte == 5 { overrideActive = false }
    }
}

struct DockLifecycleState {
    var systemAsleep = false
    var sessionInactive = false
    var displayAsleep = false
    var blocked: Bool { systemAsleep || sessionInactive || displayAsleep }
}

func shouldPrepareDockForDesktopSlide(ready: Bool, hold: Bool, hidden: Bool,
                                     slideScreen: CGRect?, dockScreen: CGRect?) -> Bool {
    guard ready, !hold, !hidden, let slideScreen, let dockScreen else { return false }
    return slideScreen == dockScreen
}

struct DockNavigationRevealGate {
    static let quietPeriod: TimeInterval = 0.65
    private(set) var awaitingCompletion = false
    private var revealAfter: TimeInterval = -.infinity

    mutating func begin() { awaitingCompletion = true }

    @discardableResult mutating func finish(at now: TimeInterval) -> Bool {
        guard awaitingCompletion else { return false }
        awaitingCompletion = false
        revealAfter = now + Self.quietPeriod
        return true
    }

    // The normal transition guard owns the active phase. If cancellation did
    // not deliver a completion callback, the first idle tick releases the gate.
    mutating func remainingWhenIdle(at now: TimeInterval) -> TimeInterval {
        finish(at: now)
        return max(0, revealAfter - now)
    }
}

// A separate process owns cleanup, including a main-thread hang or forced quit.
if arguments.count == 4, arguments[1] == "--guardian" {
    let original = arguments[2] == "true"
    let parent = pid_t(arguments[3])!
    let deadline = isApp ? Date.distantFuture : Date().addingTimeInterval(605)
    var reason = "stopped"
    var lease = DockGuardianLease()
    while true {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let result = poll(&descriptor, 1, 5000)
        if result < 0 && errno == EINTR { continue }
        // Sleep is not a hang. EOF still restores the original setting even
        // while paused; a resume command re-arms the five-second watchdog.
        if result == 0 && lease.paused && Date() < deadline { continue }
        if result <= 0 || Date() >= deadline {
            reason = "heartbeat/deadline timeout"
            if getppid() == parent { kill(parent, SIGKILL) }
            break
        }
        var bytes = [UInt8](repeating: 0, count: 64)
        let count = read(STDIN_FILENO, &bytes, bytes.count)
        if count <= 0 { break }
        for byte in bytes.prefix(count) { lease.receive(byte) }
    }
    // Ask Dock itself to republish current geometry; never restore stale monitor coordinates.
    restoreDock(original, reason: reason, clearOverride: lease.overrideActive)
    exit(autoHide() == original ? 0 : 1)
}

struct Reservation {
    var rect: CGRect
    var reason: Int32
    var orientation: Int32
    var valid: Bool {
        [rect.minX, rect.minY, rect.width, rect.height].allSatisfy { $0.isFinite } &&
        !rect.isNull && rect.width >= 0 && rect.height >= 0 && (1...4).contains(orientation)
    }
}

final class DockAPI {
    let handle: UnsafeMutableRawPointer
    let connection: @convention(c) () -> Int32
    let get: @convention(c) (Int32, UnsafeMutablePointer<CGRect>, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Void
    init?() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let c = dlsym(h, "SLSMainConnectionID"),
              let g = dlsym(h, "SLSGetDockRectWithOrientation") else { return nil }
        handle = h
        connection = unsafeBitCast(c, to: type(of: connection))
        get = unsafeBitCast(g, to: type(of: get))
    }
    func read() -> Reservation {
        var r = Reservation(rect: .null, reason: -1, orientation: -1)
        get(connection(), &r.rect, &r.reason, &r.orientation)
        return r
    }
}

func shouldHide(window: CGRect, screens: [CGRect], dockScreen: CGRect, dock: CGRect) -> Bool {
    func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
    guard let owner = screens.max(by: { area($0.intersection(window)) < area($1.intersection(window)) }),
          area(owner.intersection(window)) > 0, owner == dockScreen else { return false }
    // Include the boundary of the reserved area: a Dock-constrained zoom must not oscillate.
    return window.maxY >= dock.minY - 4 && window.maxX >= dock.minX && window.minX <= dock.maxX
}

struct OverlayDockLayout: Equatable {
    let dockScreen: CGRect
    let dockRect: CGRect
    let hoverTrackingRect: CGRect
}

// Compute bottom-Dock collision rect and padded hover-tracking rect directly
// from Dock's AX list frame (works identically whether the Dock is hidden at
// screen.maxY or shown above it).
func resolveOverlayDockLayout(listFrame: CGRect, screens: [CGRect]) -> OverlayDockLayout? {
    guard listFrame.width > listFrame.height,
          listFrame.width >= 50, listFrame.height >= 20,
          [listFrame.minX, listFrame.minY, listFrame.width, listFrame.height].allSatisfy(\.isFinite)
    else { return nil }
    let probe = CGPoint(x: listFrame.midX, y: listFrame.minY - 1)
    guard let screen = screens.first(where: { $0.contains(probe) }) ?? screens.first(where: { $0.intersects(listFrame) }) else {
        return nil
    }
    guard listFrame.minY >= screen.maxY - screen.height / 2,
          listFrame.minY <= screen.maxY + 12 else { return nil }
    let thickness = min(max(listFrame.height + 10, 60), screen.height / 2)
    let dockRect = CGRect(x: listFrame.minX, y: screen.maxY - thickness,
                          width: listFrame.width, height: thickness)
    let hoverRect = CGRect(x: dockRect.minX - 24, y: dockRect.minY - 36,
                           width: dockRect.width + 48, height: dockRect.height + 36)
    return OverlayDockLayout(dockScreen: screen, dockRect: dockRect, hoverTrackingRect: hoverRect)
}

struct OverlayReassertGate {
    static let fastAttempts = 2
    static let fastCooldown: TimeInterval = 0.5
    static let slowCooldown: TimeInterval = 1.5
    private(set) var attempts = 0
    private var lastEnter: TimeInterval = -.infinity

    mutating func noteEnter(at now: TimeInterval) {
        lastEnter = now
    }

    mutating func reset() {
        attempts = 0
    }

    mutating func shouldReassert(dockVisuallyHidden: Bool, heldOpen: Bool, cursorInDock: Bool,
                                 overviewActive: Bool = false, at now: TimeInterval) -> Bool {
        if !dockVisuallyHidden {
            attempts = 0
            return false
        }
        guard heldOpen, !cursorInDock, !overviewActive else { return false }
        let cooldown = attempts < Self.fastAttempts ? Self.fastCooldown : Self.slowCooldown
        guard now - lastEnter >= cooldown else { return false }
        attempts += 1
        lastEnter = now
        return true
    }
}

// Finder exposes the bare desktop across all displays as AXScrollArea for
// kAXFocusedWindowAttribute / kAXMainWindowAttribute when zero windows are open.
func isDesktopScrollArea(role: String?) -> Bool {
    role == kAXScrollAreaRole
}

// Endpoint resolution must still commit while waitingForWakeFocus or wake
// protection is active; otherwise geometry/dockScreen stay nil and deadlock
// policyReady permanently after sleep or display changes (build 173 bug).
func canApplyOverlayEndpoint(active: Bool, lifecyclePaused: Bool, generationMatches: Bool) -> Bool {
    active && !lifecyclePaused && generationMatches
}

struct OnScreenWindowInfo {
    let pid: pid_t
    let layer: Int
    let alpha: Double
    let frame: CGRect
}

func hasOnScreenWindow(pid: pid_t, on screen: CGRect, windows: [OnScreenWindowInfo]) -> Bool {
    windows.contains { w in
        w.pid == pid &&
        w.layer >= 0 && w.layer < 20 &&
        w.alpha > 0.01 &&
        w.frame.width >= 50 && w.frame.height >= 50 &&
        w.frame.intersects(screen)
    }
}

struct OverlayDockEndpoint {
    let pid: pid_t
    let listElement: AXUIElement
    let layout: OverlayDockLayout
}

// Holds Apple's native Dock open via Dock.app's native DockServicesSetTileSize
// visibility override (`CoreDockSetTileSize(size, false)` / `true`) while
// CoreDock auto-hide remains enabled. NSScreen.visibleFrame never shrinks,
// SkyLight never broadcasts 0x4b1, tiled/maximized windows never resize, and
// app switches or hovering off the Dock produce zero bounce with no event tap.
final class OverlayDockController {
    private(set) var isHeldOpen = false
    private(set) var overrideActive = false
    private var pendingHideOnCursorLeave = false
    private var cursorLeaveTimer: Timer?
    private var dockPID: pid_t = 0
    private var hoverRect = CGRect.null
    var onOverrideStateChanged: ((Bool) -> Void)?

    var hasActiveOverride: Bool { overrideActive }

    func updateEndpoint(_ endpoint: OverlayDockEndpoint?) {
        guard let endpoint else {
            hoverRect = .null
            return
        }
        let pidChanged = dockPID != 0 && endpoint.pid != dockPID
        dockPID = endpoint.pid
        hoverRect = endpoint.layout.hoverTrackingRect
        if pidChanged {
            // Dock.app restarted; its in-memory DockServicesSetTileSize flag reset to 0.
            cancelCursorLeaveTimer()
            pendingHideOnCursorLeave = false
            setOverrideTracked(false)
            if isHeldOpen {
                applyShowOverride()
            }
        }
    }

    func cursorInDock() -> Bool {
        guard !hoverRect.isNull, let loc = CGEvent(source: nil)?.location else { return false }
        return hoverRect.contains(loc)
    }

    func start() {
        isHeldOpen = false
        pendingHideOnCursorLeave = false
        cancelCursorLeaveTimer()
    }

    func stop() {
        _ = hide(forceExit: true)
        cancelCursorLeaveTimer()
    }

    func show() {
        isHeldOpen = true
        pendingHideOnCursorLeave = false
        cancelCursorLeaveTimer()
        applyShowOverride()
    }

    func reassertShow() {
        guard isHeldOpen else { return }
        cycleDockShowOverride()
        setOverrideTracked(true)
    }

    @discardableResult
    func hide(forceExit: Bool) -> Bool {
        isHeldOpen = false
        guard overrideActive else {
            pendingHideOnCursorLeave = false
            cancelCursorLeaveTimer()
            return false
        }
        if !forceExit, cursorInDock() {
            pendingHideOnCursorLeave = true
            startCursorLeaveTimerIfNeeded()
            return false // cursor is inside the Dock; hide once cursor leaves
        }
        pendingHideOnCursorLeave = false
        cancelCursorLeaveTimer()
        commitClearOverride()
        return true
    }

    private func applyShowOverride() {
        setDockShowOverride()
        setOverrideTracked(true)
    }

    private func commitClearOverride() {
        guard overrideActive else { return }
        clearDockShowOverride(assumeActive: true)
        setOverrideTracked(false)
    }

    private func setOverrideTracked(_ active: Bool) {
        guard overrideActive != active else { return }
        overrideActive = active
        onOverrideStateChanged?(active)
    }

    private func startCursorLeaveTimerIfNeeded() {
        guard cursorLeaveTimer == nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.pendingHideOnCursorLeave, !self.isHeldOpen else {
                self.cancelCursorLeaveTimer()
                return
            }
            if !self.cursorInDock() {
                self.pendingHideOnCursorLeave = false
                self.cancelCursorLeaveTimer()
                self.commitClearOverride()
            }
        }
        t.tolerance = 0.02
        cursorLeaveTimer = t
        RunLoop.main.add(t, forMode: .common)
    }

    private func cancelCursorLeaveTimer() {
        cursorLeaveTimer?.invalidate()
        cursorLeaveTimer = nil
    }

    static func readEndpoint(screens: [CGRect]) -> (endpoint: OverlayDockEndpoint, visuallyHidden: Bool)? {
        guard let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let pid = dockApp.processIdentifier
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.08)
        guard let children: [AXUIElement] = attribute(appEl, kAXChildrenAttribute as CFString),
              let listEl = children.first else { return nil }
        AXUIElementSetMessagingTimeout(listEl, 0.08)
        guard let listFrame = windowFrame(listEl) else { return nil }
        guard let layout = resolveOverlayDockLayout(listFrame: listFrame, screens: screens) else { return nil }
        let visuallyHidden = listFrame.minY >= layout.dockScreen.maxY - 4
        return (OverlayDockEndpoint(pid: pid, listElement: listEl, layout: layout), visuallyHidden)
    }

    static func readVisuallyHidden(endpoint: OverlayDockEndpoint) -> Bool? {
        AXUIElementSetMessagingTimeout(endpoint.listElement, 0.05)
        guard let frame = windowFrame(endpoint.listElement) else { return nil }
        return frame.minY >= endpoint.layout.dockScreen.maxY - 4
    }
}

enum DockRevealTiming {
    static let confirmation: TimeInterval = 0.08
    static let transitionCooldown: TimeInterval = 0.3

    static func remaining(candidateAge: TimeInterval, transitionAge: TimeInterval) -> TimeInterval {
        max(0, confirmation - candidateAge, transitionCooldown - transitionAge)
    }
}

#if SLIPSTREAM_APP
if arguments.contains("--spaces-shortcut-probe") || arguments.contains("--spaces-multihop-probe") {
    labProbeShortcut(hops: arguments.contains("--spaces-multihop-probe") ? 2 : 1)
    exit(0)
}
if arguments.contains("--switch-input-probe") {
    probeSwitchInput()
    exit(0)
}
if arguments.contains("--browser-popup-diagnostics") {
    for running in NSWorkspace.shared.runningApplications {
        guard let url = running.bundleURL, declaresWebBrowsing(Bundle(url: url)?.infoDictionary ?? [:]) else { continue }
        let app = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard let window: AXUIElement = attribute(app, kAXFocusedWindowAttribute as CFString),
              let frame = windowFrame(window) else {
            print("BROWSER_DIAGNOSTICS bundle=\(running.bundleIdentifier ?? "unknown") recognized=true focused=unavailable")
            continue
        }
        var redirected = 0, unchanged = 0, unavailable = 0, maxMs = 0.0
        for _ in 0..<20 {
            let start = ProcessInfo.processInfo.systemUptime
            switch resolveBrowserPopup(app: app, focused: window, frame: frame, isBrowser: true) {
            case .main: redirected += 1
            case .focused: unchanged += 1
            case .unavailable: unavailable += 1
            }
            maxMs = max(maxMs, (ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        print("BROWSER_DIAGNOSTICS bundle=\(running.bundleIdentifier ?? "unknown") recognized=true focused=\(rectText(frame)) redirected=\(redirected) unchanged=\(unchanged) unavailable=\(unavailable) maxMs=\(maxMs); no input posted")
    }
    exit(0)
}
if arguments.contains("--spaces-compatibility-check") {
    let compatibility = checkSpacesCompatibility()
    print("SPACES \(compatibility.diagnostic); no input posted")
    exit(compatibility.available ? 0 : 1)
}
if arguments.contains("--trackpad-native-probe") {
    probeNativeTrackpad()
    exit(0)
}
if arguments.contains("--trackpad-offline-replay") {
    replayTrackpadCompletionOffline()
    exit(0)
}
if arguments.contains("--spaces-offline-replay") {
    labReplayAnimationOffline()
    exit(0)
}
if arguments.contains("--spaces-pacing-probe") {
    labProbeDisplayPacing()
    exit(0)
}
if arguments.contains("--spaces-diagnostics") {
    print("SPACES_DIAGNOSTICS overview=\(String(describing: currentDockOverviewState())) autohide=\(autoHide()) trusted=\(AXIsProcessTrusted())")
    if let state = labKeyboardDisplayState(displayUUID: displayUUIDUnderCursor(), nativeCompletion: true) {
        print("SPACES_COMMIT_STATE current=\(state.observed) snapshot=\(state.snapshot) animating=\(state.animating.map(String.init) ?? "unknown") spaces=\(state.spaces); read-only")
    }
    exit(0)
}
#endif

if arguments.contains("--self-test") {
    testBrowserPopupPolicy()
    let slideScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
    let otherScreen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    for ready in [false, true] {
        for hold in [false, true] {
            for hidden in [false, true] {
                for target in [nil, slideScreen, otherScreen] as [CGRect?] {
                    let prepared = shouldPrepareDockForDesktopSlide(ready: ready, hold: hold,
                        hidden: hidden, slideScreen: target, dockScreen: slideScreen)
                    precondition(prepared == (ready && !hold && !hidden && target == slideScreen))
                }
            }
        }
    }
    precondition(!shouldPrepareDockForDesktopSlide(ready: true, hold: false, hidden: false,
        slideScreen: slideScreen, dockScreen: nil))
    print("DOCK_SLIDE_PREPARATION_PASS same-display only; hidden/off/paused/hold/unknown bypass; no input posted")
    var navigation = DockNavigationRevealGate()
    precondition(navigation.remainingWhenIdle(at: 0) == 0)
    precondition(!navigation.finish(at: 1)) // unrelated-display completion
    navigation.begin()
    precondition(navigation.finish(at: 10))
    precondition(abs(navigation.remainingWhenIdle(at: 10) - 0.65) < 0.000001)
    precondition(!navigation.finish(at: 10.3)) // duplicate must not extend hold
    precondition(navigation.remainingWhenIdle(at: 10.64) > 0)
    precondition(navigation.remainingWhenIdle(at: 10.66) == 0)
    // Repeated slides, including ones that start with the Dock already hidden,
    // renew from completion, not from the start of the animation.
    for index in 0..<100 {
        navigation.begin()
        precondition(navigation.awaitingCompletion)
        let end = 20 + Double(index) * 0.6
        precondition(navigation.finish(at: end))
        precondition(navigation.remainingWhenIdle(at: end + 0.59) > 0)
    }
    precondition(navigation.remainingWhenIdle(at: 80.1) == 0)
    navigation.begin()
    precondition(abs(navigation.remainingWhenIdle(at: 90) - 0.65) < 0.000001)
    precondition(!navigation.awaitingCompletion) // missed callback cannot stick
    navigation = DockNavigationRevealGate() // sleep/disable/monitor change
    precondition(navigation.remainingWhenIdle(at: 90.1) == 0)
    precondition(!navigation.finish(at: 90.2)) // stale completion after reset
    print("DOCK_NAVIGATION_REVEAL_PASS 100 chained slides, quiet expiry, cancellation, duplicate/stale completion, lifecycle reset; no input posted")
    var lease = DockGuardianLease()
    precondition(!lease.paused && !lease.overrideActive)
    lease.receive(2); lease.receive(1); precondition(lease.paused && !lease.overrideActive)
    lease.receive(4); precondition(lease.paused && lease.overrideActive)
    lease.receive(3); precondition(!lease.paused && lease.overrideActive)
    lease.receive(5); precondition(!lease.paused && !lease.overrideActive)
    var lifecycle = DockLifecycleState()
    lifecycle.systemAsleep = true; lifecycle.sessionInactive = true; lifecycle.displayAsleep = true
    lifecycle.systemAsleep = false; precondition(lifecycle.blocked)
    lifecycle.displayAsleep = false; precondition(lifecycle.blocked)
    lifecycle.sessionInactive = false; precondition(!lifecycle.blocked)
    print("DOCK_LIFECYCLE_POLICY_PASS independent wake blockers, guardian pause/resume/override")
    let centre = CGRect(x: 0, y: 0, width: 2000, height: 1200)
    let right = CGRect(x: 2000, y: 300, width: 1500, height: 900)
    let left = CGRect(x: -1200, y: -500, width: 1200, height: 1600)
    let dock = CGRect(x: 300, y: 1100, width: 1400, height: 100)
    let screens = [centre, right, left]
    func check(_ w: CGRect, _ expected: Bool) {
        precondition(shouldHide(window: w, screens: screens, dockScreen: centre, dock: dock) == expected)
    }
    check(CGRect(x: 0, y: 30, width: 2000, height: 1170), true)
    check(CGRect(x: 0, y: 30, width: 2000, height: 1070), true)
    check(CGRect(x: 700, y: 900, width: 500, height: 250), true)
    check(CGRect(x: 700, y: 100, width: 500, height: 400), false)
    check(CGRect(x: 2100, y: 350, width: 1300, height: 850), false)
    check(CGRect(x: -1150, y: -450, width: 1100, height: 1400), false)
    check(CGRect(x: 10, y: 1000, width: 200, height: 200), false)
    let hiddenList = CGRect(x: 371, y: 1152, width: 2010, height: 85)
    let shownList = CGRect(x: 371, y: 1057, width: 2010, height: 85)
    let mainDisp = CGRect(x: 0, y: 0, width: 2752, height: 1152)
    let leftDisp = CGRect(x: -1440, y: -994, width: 1440, height: 2560)
    let rightDisp = CGRect(x: 2752, y: 615, width: 1512, height: 982)
    let multi = [mainDisp, rightDisp, leftDisp]
    let layoutHidden = resolveOverlayDockLayout(listFrame: hiddenList, screens: multi)!
    let layoutShown = resolveOverlayDockLayout(listFrame: shownList, screens: multi)!
    precondition(layoutHidden == layoutShown)
    precondition(layoutHidden.dockScreen == mainDisp)
    precondition(layoutHidden.dockRect == CGRect(x: 371, y: 1057, width: 2010, height: 95))
    precondition(resolveOverlayDockLayout(listFrame: CGRect(x: 0, y: 200, width: 70, height: 800), screens: multi) == nil)
    var reassert = OverlayReassertGate()
    reassert.noteEnter(at: 10.0)
    precondition(!reassert.shouldReassert(dockVisuallyHidden: true, heldOpen: true, cursorInDock: false, at: 10.4))
    precondition(!reassert.shouldReassert(dockVisuallyHidden: true, heldOpen: true, cursorInDock: true, at: 10.6))
    precondition(!reassert.shouldReassert(dockVisuallyHidden: true, heldOpen: true, cursorInDock: false, overviewActive: true, at: 10.6))
    precondition(reassert.attempts == 0)
    precondition(reassert.shouldReassert(dockVisuallyHidden: true, heldOpen: true, cursorInDock: false, at: 10.6))
    precondition(reassert.shouldReassert(dockVisuallyHidden: true, heldOpen: true, cursorInDock: false, at: 11.2))
    // After fastAttempts, switches to gentle slowCooldown (1.5s) instead of permanently giving up.
    precondition(!reassert.shouldReassert(dockVisuallyHidden: true, heldOpen: true, cursorInDock: false, at: 12.0))
    precondition(reassert.shouldReassert(dockVisuallyHidden: true, heldOpen: true, cursorInDock: false, at: 12.8))
    // Seeing the Dock visible resets attempts back to 0.
    precondition(!reassert.shouldReassert(dockVisuallyHidden: false, heldOpen: true, cursorInDock: false, at: 12.9))
    precondition(reassert.attempts == 0)
    precondition(reassert.shouldReassert(dockVisuallyHidden: true, heldOpen: true, cursorInDock: false, at: 13.4))
    precondition(isDesktopScrollArea(role: kAXScrollAreaRole))
    precondition(!isDesktopScrollArea(role: kAXWindowRole) && !isDesktopScrollArea(role: "AXSheet") && !isDesktopScrollArea(role: nil))
    precondition(canApplyOverlayEndpoint(active: true, lifecyclePaused: false, generationMatches: true))
    precondition(!canApplyOverlayEndpoint(active: false, lifecyclePaused: false, generationMatches: true))
    precondition(!canApplyOverlayEndpoint(active: true, lifecyclePaused: true, generationMatches: true))
    precondition(!canApplyOverlayEndpoint(active: true, lifecyclePaused: false, generationMatches: false))
    let onScreenSamples = [
        OnScreenWindowInfo(pid: 42, layer: 0, alpha: 1, frame: CGRect(x: 0, y: 31, width: 1920, height: 1049)),
        OnScreenWindowInfo(pid: 43, layer: -2147483623, alpha: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
        OnScreenWindowInfo(pid: 44, layer: 0, alpha: 0, frame: CGRect(x: 0, y: 31, width: 1920, height: 1049)),
        OnScreenWindowInfo(pid: 45, layer: 0, alpha: 1, frame: CGRect(x: 2800, y: 31, width: 1000, height: 800))
    ]
    precondition(hasOnScreenWindow(pid: 42, on: mainDisp, windows: onScreenSamples))
    precondition(!hasOnScreenWindow(pid: 99, on: mainDisp, windows: onScreenSamples))
    precondition(!hasOnScreenWindow(pid: 43, on: mainDisp, windows: onScreenSamples))
    precondition(!hasOnScreenWindow(pid: 44, on: mainDisp, windows: onScreenSamples))
    precondition(!hasOnScreenWindow(pid: 45, on: mainDisp, windows: onScreenSamples))
    for px in 16...128 {
        let dockGet = Float(Double(px - 16) / 112.0)
        let safe = safeDockTileSize(from: dockGet)
        let dockTrunc = Int(Double(safe) * 112.0 + 16.0)
        precondition(dockTrunc == px, "safeDockTileSize drift for \(px)px -> \(dockTrunc)px")
    }
    print("OVERLAY_DOCK_POLICY_PASS hidden/shown parity, side-dock rejection, desktop/off-space/wake-recovery guards, tile-size roundtrip 16..128")
    precondition(DockRevealTiming.remaining(candidateAge: 0, transitionAge: 1) == 0.08)
    precondition(DockRevealTiming.remaining(candidateAge: 1, transitionAge: 0) == 0.3)
    precondition(DockRevealTiming.remaining(candidateAge: 0.08, transitionAge: 0.3) == 0)
    print("DOCK_REVEAL_TIMING_PASS confirmation and transition cooldown")
    #if SLIPSTREAM_APP
    testSpacesIntegration()
    #endif
    exit(0)
}

func attribute<T>(_ element: AXUIElement, _ name: CFString) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
    return value as? T
}

func windowFrame(_ window: AXUIElement) -> CGRect? {
    guard let p: AXValue = attribute(window, kAXPositionAttribute as CFString),
          let s: AXValue = attribute(window, kAXSizeAttribute as CFString) else { return nil }
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(p, .cgPoint, &origin), AXValueGetValue(s, .cgSize, &size) else { return nil }
    return CGRect(origin: origin, size: size)
}

struct BrowserWindowTraits {
    var role: String?
    var subrole: String?
    var main: Bool?
    var modal: Bool?
    var minimized: Bool?
    var resizable: Bool?
    var hasControls: Bool?
    var frame: CGRect

    var transientBubble: Bool {
        role == "AXWindow" && subrole == "AXUnknown" && main == false && modal == false
            && minimized == false && resizable == false && hasControls == false
    }
}

func browserBubbleUsesMain(_ popup: BrowserWindowTraits, _ main: BrowserWindowTraits) -> Bool {
    guard popup.transientBubble, main.role == "AXWindow", main.subrole == "AXStandardWindow",
          main.main == true, main.modal == false, main.minimized == false else { return false }
    let p = popup.frame, m = main.frame
    guard [p.minX, p.minY, p.width, p.height, m.minX, m.minY, m.width, m.height].allSatisfy({ $0.isFinite }),
          p.width > 1, p.height > 1, m.width > p.width, m.height > p.height else { return false }
    return m.contains(p)
}

func declaresWebBrowsing(_ info: [String: Any]) -> Bool {
    let types = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
    let schemes = Set(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() })
    let documents = info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
    let viewsHTML = documents.contains { document in
        guard (document["CFBundleTypeRole"] as? String)?.lowercased() == "viewer" else { return false }
        let identifiers = document["LSItemContentTypes"] as? [String] ?? []
        let extensions = document["CFBundleTypeExtensions"] as? [String] ?? []
        let mimeTypes = document["CFBundleTypeMIMETypes"] as? [String] ?? []
        return identifiers.contains("public.html") || identifiers.contains("public.xhtml")
            || extensions.contains("html") || extensions.contains("htm") || mimeTypes.contains("text/html")
    }
    return schemes.contains("http") && schemes.contains("https") && viewsHTML
}

// Each poll shares one budget, rather than allowing every AX attribute to wait
// 120 ms. Batched reads also avoid serial IPC for the popup's window traits.
final class BrowserPopupQuery {
    static let limit: TimeInterval = 0.04
    let deadline: TimeInterval
    init(now: TimeInterval = ProcessInfo.processInfo.systemUptime) { deadline = now + Self.limit }
    private(set) var failed = false
    func prepare(_ element: AXUIElement) -> Bool {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { failed = true; return false }
        AXUIElementSetMessagingTimeout(element, Float(remaining))
        return true
    }
    func read(_ element: AXUIElement, _ names: [String]) -> [String: Any]? {
        guard prepare(element) else { return nil }
        defer { AXUIElementSetMessagingTimeout(element, 0.12) }
        var values: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values)
        guard result == .success, let values = values as? [Any], values.count == names.count,
              ProcessInfo.processInfo.systemUptime < deadline else { failed = true; return nil }
        var resultValues = [String: Any]()
        for (name, value) in zip(names, values) {
            if CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID(),
               AXValueGetType(value as! AXValue) == .axError {
                var error = AXError.success
                AXValueGetValue(value as! AXValue, .axError, &error)
                if error != .noValue && error != .attributeUnsupported { failed = true; return nil }
            } else if CFGetTypeID(value as CFTypeRef) != CFNullGetTypeID() {
                resultValues[name] = value
            }
        }
        return resultValues
    }
    func resizable(_ element: AXUIElement) -> Bool? {
        guard prepare(element) else { return nil }
        defer { AXUIElementSetMessagingTimeout(element, 0.12) }
        var value = DarwinBoolean(false)
        let result = AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &value)
        guard result == .success, ProcessInfo.processInfo.systemUptime < deadline else { failed = true; return nil }
        return value.boolValue
    }
}

enum BrowserPopupResolution {
    case focused, main(CGRect), unavailable
}

// Chromium account bubbles can be AXFocusedWindow without being AXMainWindow.
// Use the enclosing main window only for Dock visibility, never as a resize target.
func resolveBrowserPopup(app: AXUIElement, focused: AXUIElement, frame: CGRect, isBrowser: Bool) -> BrowserPopupResolution {
    guard isBrowser else { return .focused }
    let query = BrowserPopupQuery()
    guard let kind = query.read(focused, [kAXSubroleAttribute]) else { return .unavailable }
    guard kind[kAXSubroleAttribute] as? String == "AXUnknown" else { return .focused }
    let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXMainAttribute, kAXModalAttribute,
                 kAXMinimizedAttribute, kAXCloseButtonAttribute, kAXZoomButtonAttribute, kAXMinimizeButtonAttribute]
    guard let data = query.read(focused, names), let resizable = query.resizable(focused) else { return .unavailable }
    let popup = BrowserWindowTraits(role: data[kAXRoleAttribute] as? String,
        subrole: data[kAXSubroleAttribute] as? String, main: data[kAXMainAttribute] as? Bool,
        modal: data[kAXModalAttribute] as? Bool, minimized: data[kAXMinimizedAttribute] as? Bool,
        resizable: resizable, hasControls: [kAXCloseButtonAttribute, kAXZoomButtonAttribute,
                                          kAXMinimizeButtonAttribute].contains { data[$0] != nil }, frame: frame)
    guard popup.transientBubble else { return .focused }
    guard let appData = query.read(app, [kAXMainWindowAttribute]) else { return .unavailable }
    guard let rawMain = appData[kAXMainWindowAttribute], CFGetTypeID(rawMain as CFTypeRef) == AXUIElementGetTypeID()
    else { return .focused }
    let main = rawMain as! AXUIElement
    guard !CFEqual(main, focused) else { return .focused }
    var owner: pid_t = 0, popupOwner: pid_t = 0
    guard AXUIElementGetPid(main, &owner) == .success,
          AXUIElementGetPid(focused, &popupOwner) == .success, owner == popupOwner else { return .focused }
    guard let parent = query.read(main, [kAXRoleAttribute, kAXSubroleAttribute, kAXMainAttribute, kAXModalAttribute,
                                        kAXMinimizedAttribute, kAXPositionAttribute, kAXSizeAttribute]) else { return .unavailable }
    guard let p = parent[kAXPositionAttribute], CFGetTypeID(p as CFTypeRef) == AXValueGetTypeID(),
          let s = parent[kAXSizeAttribute], CFGetTypeID(s as CFTypeRef) == AXValueGetTypeID() else { return .focused }
    var origin = CGPoint.zero, size = CGSize.zero
    guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
          AXValueGetValue(s as! AXValue, .cgSize, &size) else { return .focused }
    let traits = BrowserWindowTraits(role: parent[kAXRoleAttribute] as? String,
        subrole: parent[kAXSubroleAttribute] as? String, main: parent[kAXMainAttribute] as? Bool,
        modal: parent[kAXModalAttribute] as? Bool, minimized: parent[kAXMinimizedAttribute] as? Bool,
        frame: CGRect(origin: origin, size: size))
    guard browserBubbleUsesMain(popup, traits) else { return .focused }
    guard let verified = query.read(app, [kAXMainWindowAttribute, kAXFocusedWindowAttribute]),
          let stillMain = verified[kAXMainWindowAttribute], let stillFocused = verified[kAXFocusedWindowAttribute],
          CFEqual(stillMain as CFTypeRef, main), CFEqual(stillFocused as CFTypeRef, focused) else { return .unavailable }
    return .main(traits.frame)
}

func testBrowserPopupPolicy() {
    let expired = BrowserPopupQuery(now: ProcessInfo.processInfo.systemUptime - 1)
    precondition(expired.read(AXUIElementCreateApplication(getpid()), [kAXRoleAttribute]) == nil && expired.failed)
    let unused = AXUIElementCreateApplication(getpid())
    if case .focused = resolveBrowserPopup(app: unused, focused: unused, frame: .zero, isBrowser: false) {}
    else { preconditionFailure("Non-browser apps must bypass popup queries") }
    let chromium: [String: Any] = ["CFBundleURLTypes": [["CFBundleURLSchemes": ["HTTP", "HTTPS", "custom"]]],
        "CFBundleDocumentTypes": [["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.html"]]]]
    let gecko: [String: Any] = ["CFBundleURLTypes": [["CFBundleURLSchemes": ["http"]], ["CFBundleURLSchemes": ["https"]]],
        "CFBundleDocumentTypes": [["CFBundleTypeRole": "Viewer", "CFBundleTypeExtensions": ["html", "htm"]]]]
    precondition(declaresWebBrowsing(chromium) && declaresWebBrowsing(gecko))
    for schemes in [[], ["http"], ["https"], ["chrome"], ["zen"], ["file"]] {
        var info = chromium; info["CFBundleURLTypes"] = [["CFBundleURLSchemes": schemes]]
        precondition(!declaresWebBrowsing(info))
    }
    for documents: [[String: Any]] in [[], [["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.data"]]],
        [["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.html"]]]] {
        var info = chromium; info["CFBundleDocumentTypes"] = documents
        precondition(!declaresWebBrowsing(info))
    }
    precondition(!declaresWebBrowsing([:]) && !declaresWebBrowsing(["CFBundleURLTypes": "invalid"]))
    let main = BrowserWindowTraits(role: "AXWindow", subrole: "AXStandardWindow", main: true,
        modal: false, minimized: false, resizable: true, hasControls: true,
        frame: CGRect(x: 0, y: 31, width: 2752, height: 1121))
    let popup = BrowserWindowTraits(role: "AXWindow", subrole: "AXUnknown", main: false,
        modal: false, minimized: false, resizable: false, hasControls: false,
        frame: CGRect(x: 2337, y: 168, width: 375, height: 242))
    precondition(browserBubbleUsesMain(popup, main))
    var changed = popup
    for subrole in ["AXStandardWindow", "AXDialog", "AXFloatingWindow", nil] {
        changed = popup; changed.subrole = subrole
        precondition(!browserBubbleUsesMain(changed, main))
    }
    for key in [\BrowserWindowTraits.main, \.modal, \.minimized, \.resizable, \.hasControls] {
        for value: Bool? in [true, nil] {
            changed = popup; changed[keyPath: key] = value
            precondition(!browserBubbleUsesMain(changed, main))
        }
    }
    for frame in [CGRect(x: -500, y: 168, width: 375, height: 242), main.frame, .zero, .null] {
        changed = popup; changed.frame = frame
        precondition(!browserBubbleUsesMain(changed, main))
    }
    var parent = main; parent.minimized = true
    precondition(!browserBubbleUsesMain(popup, parent))
    parent = main; parent.main = false
    precondition(!browserBubbleUsesMain(popup, parent))
    for key in [\BrowserWindowTraits.main, \.modal, \.minimized] {
        parent = main; parent[keyPath: key] = nil
        precondition(!browserBubbleUsesMain(popup, parent))
    }
    parent = main; parent.modal = true
    precondition(!browserBubbleUsesMain(popup, parent))
    parent = main; parent.frame = CGRect(x: 2200, y: 100, width: 550, height: 600)
    precondition(browserBubbleUsesMain(popup, parent)) // Not limited to maximized browsers.
    precondition(!browserBubbleUsesMain(main, main))
    for dx: CGFloat in [-3000, 0, 3000] {
        parent = main; parent.frame = main.frame.offsetBy(dx: dx, dy: -500)
        changed = popup; changed.frame = popup.frame.offsetBy(dx: dx, dy: -500)
        precondition(browserBubbleUsesMain(changed, parent))
        changed.frame = changed.frame.offsetBy(dx: 3000, dy: 0)
        precondition(!browserBubbleUsesMain(changed, parent))
    }
    // Visibility remains a function of the real browser window, not its bubble.
    let screen = CGRect(x: 0, y: 0, width: 2752, height: 1152)
    let dock = CGRect(x: 200, y: 1060, width: 2300, height: 92)
    precondition(shouldHide(window: main.frame, screens: [screen], dockScreen: screen, dock: dock))
    parent = main; parent.frame = CGRect(x: 2200, y: 100, width: 550, height: 600)
    precondition(!shouldHide(window: parent.frame, screens: [screen], dockScreen: screen, dock: dock))
    print("BROWSER_POPUP_POLICY_PASS account bubble, normal windows/dialogs, missing attributes, other-display and minimized-main rejection")
    print("BROWSER_DETECTION_PASS Chromium/Gecko metadata, HTML-viewer requirement, non-browser bypass, bounded AX budget, main-window Dock collision")
}

final class Lab: NSObject, NSApplicationDelegate, NSWindowDelegate {
    #if SLIPSTREAM_APP
    let spacesController = SpacesController()
    #endif
    let api = DockAPI()
    let overlayDock = OverlayDockController()
    var overlayEndpoint: OverlayDockEndpoint?
    var overlayEndpointRefreshedAt = Date.distantPast
    var overlayReassert = OverlayReassertGate()
    var item: NSStatusItem!
    var statusEntry: NSMenuItem?
    var enabledEntry: NSMenuItem?
    var wantsEnabled = UserDefaults.standard.object(forKey: "SlipstreamEnabled") as? Bool ?? true
    var lifecycle = DockLifecycleState()
    var lifecyclePaused = false
    var wakeProtectionUntil = Date.distantPast
    var waitingForWakeFocus = false
    var resumeAfterRestore = false
    var resumeGeneration = 0
    var terminating = false
    var panel: NSWindow!
    let summary = NSTextField(wrappingLabelWithString: "Stopped. Choose a ten-minute test below.")
    var timer: Timer?
    var guardian: Process?
    var heartbeat: Pipe?
    var originalAutoHide: Bool?
    var active = false
    var hold = true
    var deadline = Date.distantPast
    var geometry: CGRect?
    var dockScreen: CGRect?
    var physicalLayout = [CGRect]()
    var lastTransition = Date.distantPast
    var candidate: Bool?
    var candidateSince = Date.distantPast
    var unknownSince: Date? { didSet { if unknownSince == nil { focusUnavailableLogged = false } } }
    var lastFocus = ""
    // Focused-window AX reads can wait 25-30 ms on a busy app. They run on this
    // queue so the main thread stays free for input-tap policy (build 161).
    var focusQueue = DispatchQueue(label: "Slipstream focus sampling", qos: .userInitiated)
    var focusSampling = false
    var focusResampleRequested = false
    var focusGeneration = 0 // bumped on start/stop/lifecycle; stale samples are dropped
    var focusSample = 0 // identifies the in-flight read
    var focusUnavailableLogged = false
    var focusSampleStarted: TimeInterval = 0
    var demos = [Process]()
    var observers = [NSObjectProtocol]()
    var signalSources = [DispatchSourceSignal]()
    var browserBundles = [URL: Bool]()
    var revealCheck: DispatchWorkItem?
    var navigationReveal = DockNavigationRevealGate()

    func cancelRevealCheck() {
        revealCheck?.cancel(); revealCheck = nil
    }

    func scheduleRevealCheck(after delay: TimeInterval) {
        guard active, !lifecyclePaused, !hold, revealCheck == nil else { return }
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.revealCheck = nil
            self.tick()
        }
        revealCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.02, delay), execute: check)
    }

    var desktopTransitionActive: Bool {
        #if SLIPSTREAM_APP
        return KeyboardSwitching.shared.isTransitioning || TrackpadCompletion.shared.isTransitioning
            || Date() < nativeSwitchUntil
        #else
        return false
        #endif
    }

    // Native switches (macOS animation, external mouse shortcuts when Slipstream's slide is off, Dock
    // clicks) are invisible to the slide hooks; Slipstream moved the Dock during 4 of
    // them in the 165 log. Hold the Dock through the native animation, then let
    // the navigation quiet period decide, exactly as after Slipstream's own slides.
    var nativeSwitchUntil = Date.distantPast
    func noteDesktopChange() {
        guard active, !lifecyclePaused else { return }
        nativeSwitchUntil = Date().addingTimeInterval(0.75)
        overlayReassert.reset()
        cancelRevealCheck()
        navigationReveal.begin()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.76) { [weak self] in
            guard let self, Date() >= self.nativeSwitchUntil else { return }
            self.navigationReveal.finish(at: ProcessInfo.processInfo.systemUptime)
            self.tick()
        }
    }

    #if SLIPSTREAM_APP
    @discardableResult
    func prepareDockForDesktopSlide(display: String?) -> (() -> LabSlideReadiness)? {
        focusGeneration += 1 // a read started before this slide must not be applied after it
        overlayReassert.reset()
        LabLog.shared.write("SLIDE_DOCK_STATE shown=\(overlayDock.isHeldOpen) sinceDockChangeMs=\(Int(Date().timeIntervalSince(lastTransition) * 1000)) active=\(active)")
        let layout = NSScreen.screens
        let top = layout.first?.frame.maxY ?? 0
        let target = layout.first { screen in
            guard let display, let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return false }
            return CFUUIDCreateString(nil, uuid) as String? == display
        }.map { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
        let ready = active && !lifecyclePaused && !lifecycle.blocked && !waitingForWakeFocus
            && Date() >= wakeProtectionUntil && physicalLayout == screens()
        // Register every accepted same-display slide, even if already hidden.
        // Otherwise a second slide could inherit the first slide's reveal time.
        guard shouldPrepareDockForDesktopSlide(ready: ready, hold: hold, hidden: false,
            slideScreen: target, dockScreen: dockScreen) else { return nil }
        cancelRevealCheck()
        navigationReveal.begin()
        // Build 162+: the Dock is held as-is while switching and decided after
        // the navigation quiet period once switching settles on a desktop.
        return nil
    }

    func finishDockDesktopSlide() {
        guard navigationReveal.finish(at: ProcessInfo.processInfo.systemUptime) else { return }
        LabLog.shared.write("DESKTOP_SLIDE_REVEAL_DEFER quietMs=650")
    }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        for value in [SIGTERM, SIGINT] {
            signal(value, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: value, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume(); signalSources.append(source)
        }
        if arguments.contains("--signal-smoke-test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { kill(getpid(), SIGTERM) }
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if isApp {
            let symbol = NSImage(systemSymbolName: "dock.rectangle", accessibilityDescription: "Slipstream")
            symbol?.isTemplate = true
            item.button?.image = symbol
            item.button?.title = symbol == nil ? "S" : ""
            let menu = NSMenu()
            menu.autoenablesItems = false
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
            statusEntry = NSMenuItem(title: "Slipstream \(version) (\(build))", action: nil, keyEquivalent: "")
            statusEntry?.isEnabled = false
            menu.addItem(statusEntry!)
            enabledEntry = NSMenuItem(title: "Dock Auto-Hide", action: #selector(toggleEnabled), keyEquivalent: "")
            enabledEntry?.target = self
            menu.addItem(enabledEntry!)
            item.menu = menu
            updateAppStatus("Disabled")
        } else {
        item.button?.title = "Slipstream Lab"
        let menu = NSMenu()
        for (title, action) in [("Show Test Controls", #selector(showPanel)),
                                ("Hold Dock Shown (10 minutes)", #selector(startHold)),
                                ("Automatic Hiding (10 minutes)", #selector(startAuto)),
                                ("Stop and Restore Dock", #selector(stop)),
                                ("Open Fresh Test Window", #selector(freshWindow)),
                                ("Open Test Log", #selector(openLog)),
                                ("Quit Slipstream Lab", #selector(quit))] {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }
        item.menu = menu
        panel = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 550, height: 420),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Slipstream Lab - Overlay Dock"
        panel.isReleasedWhenClosed = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "Native overlay Dock (zero window resize)")
        title.font = .boldSystemFont(ofSize: 17)
        stack.addArrangedSubview(title)
        let text = NSTextField(wrappingLabelWithString: "Holds macOS's native Dock open via DockServicesSetTileSize while native auto-hide stays enabled. Full-height work area is preserved; bottom Dock only.")
        text.preferredMaxLayoutWidth = 500
        stack.addArrangedSubview(text)
        summary.preferredMaxLayoutWidth = 500
        stack.addArrangedSubview(summary)
        for (title, action) in [("1. Hold Dock Shown", #selector(startHold)),
                                ("2. Try Automatic Hiding", #selector(startAuto)),
                                ("Open Fresh Test Window", #selector(freshWindow)),
                                ("Stop and Restore", #selector(stop))] {
            stack.addArrangedSubview(NSButton(title: title, target: self, action: action))
        }
        panel.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor, constant: 24),
                                     stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor, constant: -24),
                                     stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor, constant: 24)])
        panel.center()
        showPanel()
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in self?.tick() })
        observers.append(workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.noteDesktopChange() })
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if name == NSWorkspace.willSleepNotification { self.lifecycle.systemAsleep = true }
                else { self.lifecycle.sessionInactive = true }
                self.pauseForLifecycle("sleep or lock")
            })
        }
        if isApp {
            for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
                observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    if name == NSWorkspace.didWakeNotification { self.lifecycle.systemAsleep = false }
                    else { self.lifecycle.sessionInactive = false }
                    self.scheduleResume()
                })
            }
        }
        observers.append(workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.lifecycle.displayAsleep = true
            self?.pauseForLifecycle("displays asleep")
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.lifecycle.displayAsleep = false; self?.scheduleResume()
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.active, self.physicalLayout != self.screens() else { return }
            self.pauseForLifecycle("display configuration changed")
            self.scheduleResume()
        })
        log("LAUNCHED build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "lab") trusted=\(AXIsProcessTrusted()) os=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        #if SLIPSTREAM_APP
        if !isTestRun {
            KeyboardSwitching.shared.willBeginDesktopSlide = { [weak self] display in
                self?.prepareDockForDesktopSlide(display: display)
            }
            KeyboardSwitching.shared.didEndDesktopSlide = { [weak self] in self?.finishDockDesktopSlide() }
            TrackpadCompletion.shared.willBeginDesktopSlide = { [weak self] display in
                // Physical motion cannot be held/replayed; only hide initiation
                // is shared. The keyboard-only readiness barrier is not applied.
                _ = self?.prepareDockForDesktopSlide(display: display)
            }
            TrackpadCompletion.shared.didEndDesktopSlide = { [weak self] in self?.finishDockDesktopSlide() }
            spacesController.attach(to: item.menu!)
        }
        if isApp, let menu = item.menu {
            menu.addItem(.separator())
            for (title, action) in [("About Slipstream", #selector(showPanel)),
                                    ("Open Diagnostics", #selector(openLog)),
                                    ("Quit Slipstream", #selector(quit))] {
                let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
                entry.target = self
                menu.addItem(entry)
            }
        }
        #endif
        if isApp, wantsEnabled, !isTestRun, !arguments.contains("--start-auto"), !arguments.contains("--start-hold") { startAuto() }
        if arguments.contains("--start-hold") { startHold() }
        if arguments.contains("--start-auto") { startAuto() }
        if arguments.contains("--smoke-test") {
            startHold()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.freshWindow() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) { self.quit() }
        }
        if arguments.contains("--auto-smoke-test") {
            startAuto()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.freshWindow() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.showPanel() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                if let demo = self.demos.last {
                    NSRunningApplication(processIdentifier: demo.processIdentifier)?.activate(options: [])
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 13) { self.quit() }
        }
        if arguments.contains("--lifecycle-smoke-test") {
            let original = autoHide()
            startAuto()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                precondition(self.active)
                self.toggleEnabled()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                precondition(!self.active && self.guardian == nil && autoHide() == original)
                self.toggleEnabled()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                precondition(self.active)
                self.lifecycle.systemAsleep = true
                self.pauseForLifecycle("simulated sleep")
                precondition(self.active && self.lifecyclePaused && autoHide())
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                self.lifecycle.systemAsleep = false
                self.scheduleResume()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
                precondition(self.active && !self.lifecyclePaused && self.deadline.timeIntervalSinceNow > 3600)
                log("LIFECYCLE_PASS toggle, restore, resume, unlimited session")
                self.quit()
            }
        }
        if arguments.contains("--wake-retention-smoke-test") {
            startAuto()
            let retainedGuardian = guardian?.processIdentifier
            let retainedOriginal = originalAutoHide
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                precondition(self.active && retainedGuardian != nil)
                for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                             NSWorkspace.screensDidSleepNotification] {
                    workspace.post(name: name, object: nil)
                }
                precondition(self.lifecyclePaused && autoHide())
            }
            // Exceed the guardian's normal watchdog interval without sleeping
            // this Mac. The paused lease must survive, with EOF cleanup intact.
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.5) {
                precondition(self.guardian?.isRunning == true && self.guardian?.processIdentifier == retainedGuardian)
                workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
                workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
                precondition(self.lifecyclePaused && self.lifecycle.blocked && autoHide())
                workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.2) {
                precondition(self.active && !self.lifecyclePaused && !self.lifecycle.blocked)
                precondition(self.guardian?.processIdentifier == retainedGuardian && self.originalAutoHide == retainedOriginal)
                precondition((self.api?.read().rect.height ?? 2) <= 1)
                print("WAKE_RETENTION_PASS same guardian, retained original preference, no interim restore, independently gated wake")
                log("WAKE_RETENTION_PASS simulated notifications; physical lid cycle still required")
                self.quit()
            }
        }
    }

    func updateAppStatus(_ message: String) {
        guard isApp else { return }
        statusEntry?.title = "Slipstream: \(message)"
        enabledEntry?.state = active ? .on : .off
        item.button?.toolTip = "Slipstream: \(message)"
    }

    @objc func toggleEnabled() {
        wantsEnabled = !active
        UserDefaults.standard.set(wantsEnabled, forKey: "SlipstreamEnabled")
        resumeGeneration += 1
        if wantsEnabled { startAuto() }
        else { resumeAfterRestore = false; stop() }
    }

    func scheduleResume() {
        guard isApp, wantsEnabled, !lifecycle.blocked, !terminating else { return }
        if guardian != nil && !active { resumeAfterRestore = true; return }
        resumeGeneration += 1
        let generation = resumeGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, generation == self.resumeGeneration, self.wantsEnabled,
                  !self.lifecycle.blocked, !self.terminating else { return }
            if self.active && self.lifecyclePaused { self.resumeRetainedLifecycle() }
            else if !self.active { self.startAuto() }
        }
    }

    func pauseForLifecycle(_ reason: String) {
        guard active else { return }
        cancelRevealCheck()
        navigationReveal = DockNavigationRevealGate()
        resumeGeneration += 1
        focusGeneration += 1
        lifecyclePaused = true
        waitingForWakeFocus = true
        overlayDock.hide(forceExit: true)
        overlayEndpoint = nil
        overlayEndpointRefreshedAt = .distantPast
        overlayDock.updateEndpoint(nil)
        overlayReassert.reset()
        geometry = nil
        dockScreen = nil
        candidate = nil; unknownSince = nil
        // Keep the guardian and the original user preference.
        do { try heartbeat?.fileHandleForWriting.write(contentsOf: Data([lifecycle.blocked ? 2 : 3])) }
        catch { stopWithMessage("Cleanup helper connection lost during pause."); return }
        if !autoHide() { setAutoHide(true); lastTransition = Date() }
        log("LIFECYCLE_PAUSE reason=\(reason) guardianRetained=true")
        updateAppStatus("Paused; full-height work area retained")
    }

    func resumeRetainedLifecycle() {
        guard active, lifecyclePaused, !lifecycle.blocked else { return }
        do { try heartbeat?.fileHandleForWriting.write(contentsOf: Data([3])) }
        catch { stopWithMessage("Cleanup helper connection lost during resume."); return }
        physicalLayout = screens()
        dockScreen = nil
        overlayEndpoint = nil
        overlayEndpointRefreshedAt = .distantPast
        overlayDock.updateEndpoint(nil)
        overlayReassert.reset()
        focusGeneration += 1
        lifecyclePaused = false
        wakeProtectionUntil = Date().addingTimeInterval(0.35)
        candidate = nil; unknownSince = nil
        if !autoHide() { setAutoHide(true); lastTransition = Date() }
        log("LIFECYCLE_RESUME guardianRetained=true")
        tick()
    }

    @objc func showPanel() {
        if isApp {
            NSApp.orderFrontStandardAboutPanel(options: [
                .applicationName: "Slipstream",
                .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
                .credits: NSAttributedString(string: "Smart macOS Dock auto-hide and smooth desktop switching.\nZero window resizing; macOS 27, bottom Dock.\nSpaces motion is native-derived, not pixel-identical.\nGesture engine: Space Rabbit (MPL-2.0); protocol adaptations from FasterSwiper (Apache-2.0). Source and notices are bundled.\nUses private macOS APIs; compatibility may change with updates.")
            ])
        } else { panel.makeKeyAndOrderFront(nil) }
        NSApp.activate(ignoringOtherApps: true)
    }
    #if SLIPSTREAM_APP
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        spacesController.showSettings()
        return false
    }
    #endif
    @objc func openLog() { NSWorkspace.shared.open(logURL) }
    @objc func startHold() { start(holdShown: true) }
    @objc func startAuto() {
        guard AXIsProcessTrusted() else {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            updateAppStatus("Accessibility permission required")
            summary.stringValue = "Enable Slipstream in Privacy & Security > Accessibility, then enable Dock Auto-Hide again."
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            return
        }
        start(holdShown: false)
    }

    func start(holdShown: Bool) {
        guard !lifecycle.blocked else { updateAppStatus("Paused for sleep or lock"); return }
        guard let api, ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 else {
            summary.stringValue = "Requires macOS 27 and the supported Dock APIs."
            updateAppStatus(summary.stringValue)
            return
        }
        if active {
            if lifecyclePaused { resumeRetainedLifecycle(); return }
            hold = holdShown
            navigationReveal = DockNavigationRevealGate()
            candidate = nil
            overlayReassert.reset()
            log("MODE hold=\(hold)")
            tick()
            return
        }
        guard guardian == nil else { summary.stringValue = "Restoring Dock; try again shortly."; updateAppStatus(summary.stringValue); return }
        let r = api.read()
        guard r.valid, r.rect.width > r.rect.height else {
            summary.stringValue = "No valid bottom Dock rectangle detected. No changes made."
            updateAppStatus(summary.stringValue)
            return
        }
        guard !NSWorkspace.shared.runningApplications.contains(where: { running in
            running.processIdentifier != getpid() && !demos.contains(where: { demo in demo.isRunning && demo.processIdentifier == running.processIdentifier }) &&
            // Prevent conflicts with another Slipstream instance or competing Dock controllers.
            ["io.github.haija.Slipstream", "com.euas.ios.DockDoor"].contains(running.bundleIdentifier ?? "")
        }) else { summary.stringValue = "Quit the other Dock controller first."; updateAppStatus(summary.stringValue); return }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = Bundle.main.executableURL
        let original = UserDockPreference.original()
        process.arguments = ["--guardian", String(original), String(getpid())]
        process.standardInput = pipe
        do { try process.run() } catch { summary.stringValue = "Cannot start cleanup helper: \(error)"; updateAppStatus(summary.stringValue); return }
        guardian = process
        originalAutoHide = original
        heartbeat = pipe
        active = true
        navigationReveal = DockNavigationRevealGate()
        lifecyclePaused = false
        waitingForWakeFocus = false
        wakeProtectionUntil = .distantPast
        hold = holdShown
        deadline = isApp ? .distantFuture : Date().addingTimeInterval(600)
        geometry = nil
        dockScreen = nil
        overlayEndpoint = nil
        overlayEndpointRefreshedAt = .distantPast
        overlayDock.updateEndpoint(nil)
        overlayReassert = OverlayReassertGate()
        overlayDock.onOverrideStateChanged = { [weak self] active in
            try? self?.heartbeat?.fileHandleForWriting.write(contentsOf: Data([active ? 4 : 5]))
        }
        if !autoHide() { setAutoHide(true) }
        overlayDock.start()
        physicalLayout = screens()
        unknownSince = nil
        candidate = nil
        lastTransition = .distantPast
        focusGeneration += 1
        log("START originalAutoHide=\(original) current=\(autoHide()) mode=overlay hold=\(hold) guardian=\(process.processIdentifier)")
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.03
        timer = t
        RunLoop.main.add(t, forMode: .common)
        tick()
    }

    func screens() -> [CGRect] {
        let list = NSScreen.screens
        let top = list.first?.frame.maxY ?? 0
        return list.map { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
    }

    func applyResolvedEndpoint(_ endpoint: OverlayDockEndpoint) {
        let previousScreen = dockScreen
        overlayEndpoint = endpoint
        overlayEndpointRefreshedAt = Date()
        overlayDock.updateEndpoint(endpoint)
        geometry = endpoint.layout.dockRect
        dockScreen = endpoint.layout.dockScreen
        if previousScreen == nil || previousScreen != endpoint.layout.dockScreen {
            log("OVERLAY_ENDPOINT pid=\(endpoint.pid) dock=\(rectText(endpoint.layout.dockRect)) screen=\(rectText(endpoint.layout.dockScreen))")
        }
    }

    func requestOverlayMaintenanceSample(applyOwnHide: Bool? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        if focusSampling {
            guard now - focusSampleStarted > 2 else { focusResampleRequested = true; return }
            log("FOCUS_SAMPLE_ABANDONED app=DockOverlay")
            focusQueue = DispatchQueue(label: "Slipstream focus sampling", qos: .userInitiated)
            focusSampling = false
            guard active else { return }
        }
        focusSampling = true
        focusSample &+= 1
        focusSampleStarted = now
        let sample = focusSample, generation = focusGeneration
        let currentScreens = screens()
        let existing = overlayEndpoint
        let needRefresh = existing == nil || Date().timeIntervalSince(overlayEndpointRefreshedAt) >= 5
        let checkHidden = overlayDock.isHeldOpen
        focusQueue.async { [weak self] in
            var resolved: OverlayDockEndpoint?
            var visuallyHidden: Bool?
            #if SLIPSTREAM_APP
            let overviewActive = isMissionControlActive()
            #else
            let overviewActive = false
            #endif
            if needRefresh {
                if let result = OverlayDockController.readEndpoint(screens: currentScreens) {
                    resolved = result.endpoint
                    visuallyHidden = result.visuallyHidden
                }
            } else if checkHidden, let existing {
                visuallyHidden = OverlayDockController.readVisuallyHidden(endpoint: existing)
            }
            DispatchQueue.main.async {
                guard let self, sample == self.focusSample else { return }
                self.focusSampling = false
                let hadEndpoint = self.overlayEndpoint != nil
                if canApplyOverlayEndpoint(active: self.active, lifecyclePaused: self.lifecyclePaused, generationMatches: generation == self.focusGeneration) {
                    if let resolved { self.applyResolvedEndpoint(resolved) }
                    if self.waitingForWakeFocus, self.overlayEndpoint != nil, Date() >= self.wakeProtectionUntil,
                       (applyOwnHide != nil || self.hold) {
                        self.waitingForWakeFocus = false
                    }
                    if self.policyReady {
                        if let applyOwnHide {
                            self.applyVisibility(hide: applyOwnHide, dockVisuallyHidden: visuallyHidden, overviewActive: overviewActive)
                        } else if self.hold {
                            self.applyVisibility(hide: false, dockVisuallyHidden: visuallyHidden, overviewActive: overviewActive)
                        } else if !hadEndpoint && self.overlayEndpoint != nil {
                            self.focusResampleRequested = true
                        }
                    }
                }
                if self.focusResampleRequested {
                    self.focusResampleRequested = false
                    self.tick()
                }
            }
        }
    }

    func tick() {
        guard active else { return }
        guard let guardian, guardian.isRunning, Date() < deadline else { stopWithMessage("Test expired or cleanup helper stopped."); return }
        if lifecyclePaused && lifecycle.blocked { return } // paused guardian still watches pipe EOF
        do { try heartbeat?.fileHandleForWriting.write(contentsOf: Data([1])) }
        catch { stopWithMessage("Cleanup helper connection lost."); return }
        guard !lifecyclePaused else { return }
        if physicalLayout != screens() {
            pauseForLifecycle("display layout changed")
            scheduleResume()
            return
        }
        guard AXIsProcessTrusted() else { stopWithMessage("Accessibility permission unavailable."); return }
        if overlayEndpoint == nil {
            requestOverlayMaintenanceSample()
            return
        }
        guard policyReady else { return }
        if hold { requestOverlayMaintenanceSample(); return }
        guard let foreground = NSWorkspace.shared.frontmostApplication else { return }
        if (NSApp.isActive || foreground.processIdentifier == getpid()), let own = NSApp.keyWindow, own.isVisible {
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let frame = CGRect(x: own.frame.minX, y: top - own.frame.maxY, width: own.frame.width, height: own.frame.height)
            waitingForWakeFocus = false
            let focus = "controls \(rectText(frame))"
            if focus != lastFocus { log("FOCUS \(focus)"); lastFocus = focus; overlayReassert.reset() }
            var hide = false
            if let geometry, let dockScreen { hide = shouldHide(window: frame, screens: screens(), dockScreen: dockScreen, dock: geometry) }
            requestOverlayMaintenanceSample(applyOwnHide: hide)
        } else if foreground.processIdentifier == getpid() {
            // Slipstream's menu bar is open with no window; hold current Dock state.
            return
        } else if foreground.activationPolicy == .regular || foreground.bundleIdentifier == Bundle.main.bundleIdentifier {
            requestFocusSample(foreground)
        } else {
            requestOverlayMaintenanceSample(applyOwnHide: false)
        }
    }

    // Shared by tick() and a focus sample arriving later on main.
    var policyReady: Bool {
        guard active, !lifecyclePaused, Date() >= wakeProtectionUntil else { return false }
        guard !waitingForWakeFocus || (geometry != nil && dockScreen != nil) else { return false }
        // Do not change Dock visibility or query/resize AX windows mid-slide.
        // Reservation clearing and guardian heartbeats remain active.
        if desktopTransitionActive {
            cancelRevealCheck()
            candidate = nil; unknownSince = nil
            return false
        }
        return true
    }

    enum FocusRead {
        // `wakeCheckPassed` is false only when a requested post-wake window-list
        // check found windows or could not read them.
        case noWindow(wakeCheckPassed: Bool)
        case window(AXUIElement, frame: CGRect, focusedFrame: CGRect, popupMain: Bool, fullScreen: Bool?)
        case failed
    }

    // Runs on focusQueue: the same AX reads 148 made on main, touching no Lab state.
    static func readFocus(pid: pid_t, isBrowser: Bool, checkWindows: Bool) -> FocusRead {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        var focused: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused)
        if result == .noValue {
            // While a context menu is open, Chrome reports no focused window
            // although its window is still main (Slipstream revealed the Dock on every
            // right-click). Judge by the main window; only an app without one
            // (Finder's bare desktop, all windows closed) has no window.
            if let main: AXUIElement = attribute(app, kAXMainWindowAttribute as CFString) {
                AXUIElementSetMessagingTimeout(main, 0.12)
                if isDesktopScrollArea(role: attribute(main, kAXRoleAttribute as CFString)) {
                    return .noWindow(wakeCheckPassed: true)
                }
                if let mainFrame = windowFrame(main) {
                    return .window(main, frame: mainFrame, focusedFrame: mainFrame, popupMain: true,
                                   fullScreen: attribute(main, "AXFullScreen" as CFString))
                }
            }
            guard checkWindows else { return .noWindow(wakeCheckPassed: true) }
            let windows: [AXUIElement]? = attribute(app, kAXWindowsAttribute as CFString)
            return .noWindow(wakeCheckPassed: windows?.isEmpty == true)
        }
        guard result == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .failed }
        let window = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.12)
        if isDesktopScrollArea(role: attribute(window, kAXRoleAttribute as CFString)) {
            return .noWindow(wakeCheckPassed: true)
        }
        guard let focusedFrame = windowFrame(window) else { return .failed }
        switch resolveBrowserPopup(app: app, focused: window, frame: focusedFrame, isBrowser: isBrowser) {
        case .focused:
            return .window(window, frame: focusedFrame, focusedFrame: focusedFrame, popupMain: false,
                           fullScreen: attribute(window, "AXFullScreen" as CFString))
        case .main(let frame):
            return .window(window, frame: frame, focusedFrame: focusedFrame, popupMain: true, fullScreen: nil)
        case .unavailable:
            return .failed
        }
    }

    static func appHasOnScreenWindow(pid: pid_t, on screen: CGRect) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return true // conservative fallback if WindowServer query fails
        }
        var windows = [OnScreenWindowInfo]()
        windows.reserveCapacity(list.count)
        for info in list {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let boundsDict = info[kCGWindowBounds as String] else { continue }
            var frame = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict as! CFDictionary, &frame) else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            windows.append(OnScreenWindowInfo(pid: ownerPID, layer: layer, alpha: alpha, frame: frame))
        }
        return hasOnScreenWindow(pid: pid, on: screen, windows: windows)
    }

    // At most one read in flight; ticks arriving meanwhile coalesce into one follow-up.
    func requestFocusSample(_ foreground: NSRunningApplication) {
        let now = ProcessInfo.processInfo.systemUptime
        if focusSampling {
            guard now - focusSampleStarted > 2 else { focusResampleRequested = true; return }
            // An AX call ignored its timeout: leave it on its old queue, count it
            // as a failed read (as a blocked main-thread read was) and continue.
            log("FOCUS_SAMPLE_ABANDONED app=\(foreground.bundleIdentifier ?? String(foreground.processIdentifier))")
            focusQueue = DispatchQueue(label: "Slipstream focus sampling", qos: .userInitiated)
            focusSampling = false
            unknownFocus()
            guard active else { return }
        }
        focusSampling = true
        focusSample &+= 1
        focusSampleStarted = now
        let sample = focusSample, generation = focusGeneration
        let pid = foreground.processIdentifier
        let isBrowser: Bool
        if let url = foreground.bundleURL {
            if browserBundles[url] == nil { browserBundles[url] = declaresWebBrowsing(Bundle(url: url)?.infoDictionary ?? [:]) }
            isBrowser = browserBundles[url] == true
        } else { isBrowser = false }
        let checkWindows = waitingForWakeFocus && foreground.bundleIdentifier != "com.apple.finder"
        let currentScreens = screens()
        let existingEndpoint = overlayEndpoint
        let needEndpointRefresh = existingEndpoint == nil || Date().timeIntervalSince(overlayEndpointRefreshedAt) >= 5
        let checkDockHidden = overlayDock.isHeldOpen
        focusQueue.async { [weak self] in
            let read = Lab.readFocus(pid: pid, isBrowser: isBrowser, checkWindows: checkWindows)
            #if SLIPSTREAM_APP
            let overviewActive = isMissionControlActive()
            #else
            let overviewActive = false
            #endif
            var resolved: OverlayDockEndpoint?
            var dockVisuallyHidden: Bool?
            if needEndpointRefresh {
                if let result = OverlayDockController.readEndpoint(screens: currentScreens) {
                    resolved = result.endpoint
                    dockVisuallyHidden = result.visuallyHidden
                }
            } else if checkDockHidden, let existingEndpoint {
                dockVisuallyHidden = OverlayDockController.readVisuallyHidden(endpoint: existingEndpoint)
            }
            let effectiveLayout = resolved?.layout ?? existingEndpoint?.layout
            var focusedOnScreen = true
            if case .window(_, let frame, _, _, let fullScreen) = read,
               fullScreen != true,
               let layout = effectiveLayout,
               shouldHide(window: frame, screens: currentScreens, dockScreen: layout.dockScreen, dock: layout.dockRect) {
                focusedOnScreen = Lab.appHasOnScreenWindow(pid: pid, on: layout.dockScreen)
            }
            DispatchQueue.main.async {
                guard let self, sample == self.focusSample else { return }
                self.focusSampling = false
                if canApplyOverlayEndpoint(active: self.active, lifecyclePaused: self.lifecyclePaused, generationMatches: generation == self.focusGeneration) {
                    if let resolved { self.applyResolvedEndpoint(resolved) }
                    self.applyFocus(read, foreground: foreground, dockVisuallyHidden: dockVisuallyHidden, focusedOnScreen: focusedOnScreen, overviewActive: overviewActive)
                }
                if self.focusResampleRequested {
                    self.focusResampleRequested = false
                    self.tick()
                }
            }
        }
    }

    // Active-window visibility decision applied via native DockServicesSetTileSize override.
    func applyFocus(_ read: FocusRead, foreground: NSRunningApplication, dockVisuallyHidden: Bool?, focusedOnScreen: Bool, overviewActive: Bool = false) {
        guard policyReady, !hold,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground.processIdentifier,
              // Slipstream's own window took over while the read was in flight.
              !((NSApp.isActive || foreground.processIdentifier == getpid()) && NSApp.keyWindow?.isVisible == true)
        else { return }
        let pid = foreground.processIdentifier
        var hide = false
        switch read {
        case .failed:
            unknownFocus()
            return
        case .noWindow(let wakeCheckPassed):
            if waitingForWakeFocus && !wakeCheckPassed { return }
            waitingForWakeFocus = false
            unknownSince = nil
            let none = "\(foreground.bundleIdentifier ?? String(pid)) no-window"
            if none != lastFocus {
                log("FOCUSED app=\(foreground.bundleIdentifier ?? String(pid)) no focused window")
                lastFocus = none
                overlayReassert.reset()
            }
        case .window(let window, let frame, let focusedFrame, let popupMain, let fullScreen):
            unknownSince = nil
            guard !waitingForWakeFocus || (geometry != nil && dockScreen != nil && frame.width > 1 && frame.height > 1) else { return }
            waitingForWakeFocus = false
            // Fullscreen desktops manage the Dock themselves; Slipstream leaves it alone.
            if fullScreen == true {
                let focus = "\(foreground.bundleIdentifier ?? String(pid)) fullscreen"
                if focus != lastFocus {
                    log("FULLSCREEN_IGNORED app=\(foreground.bundleIdentifier ?? String(pid))")
                    lastFocus = focus
                    overlayReassert.reset()
                }
                if overlayDock.isHeldOpen || overlayDock.hasActiveOverride { _ = overlayDock.hide(forceExit: true) }
                return
            }
            let focus = "\(foreground.bundleIdentifier ?? String(pid)) \(rectText(frame)) popupMain=\(popupMain)"
            if focus != lastFocus {
                log("FOCUS \(focus)")
                if popupMain && focusedFrame != frame { log("BROWSER_POPUP pid=\(pid) popup=\(rectText(focusedFrame)) main=\(rectText(frame))") }
                lastFocus = focus
                overlayReassert.reset()
                let app = foreground.bundleIdentifier ?? String(pid)
                focusQueue.async {
                    let role: String? = attribute(window, kAXRoleAttribute as CFString)
                    let subrole: String? = attribute(window, kAXSubroleAttribute as CFString)
                    log("FOCUSED app=\(app) frame=\(rectText(focusedFrame)) role=\(role ?? "?") subrole=\(subrole ?? "?") popupMain=\(popupMain)")
                }
            }
            if let geometry, let dockScreen {
                hide = focusedOnScreen && shouldHide(window: frame, screens: screens(), dockScreen: dockScreen, dock: geometry)
            }
        }
        applyVisibility(hide: hide, dockVisuallyHidden: dockVisuallyHidden, overviewActive: overviewActive)
    }

    func applyVisibility(hide: Bool, dockVisuallyHidden: Bool? = nil, overviewActive: Bool = false) {
        #if SLIPSTREAM_APP
        KeyboardSwitching.shared.observeExternalOverview(active: overviewActive)
        #endif
        guard !waitingForWakeFocus, overlayEndpoint != nil else { return }
        if overviewActive {
            // Mission Control / App Exposé / Show Desktop owns Dock visibility
            // while active; hold state and recover once it dismisses.
            cancelRevealCheck()
            candidate = nil
            return
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let navigationWait = navigationReveal.remainingWhenIdle(at: nowUptime)
        if candidate != hide { candidate = hide; candidateSince = Date() }
        let currentlyHidden = !overlayDock.isHeldOpen
        if currentlyHidden != hide {
            let candidateAge = Date().timeIntervalSince(candidateSince)
            let transitionAge = Date().timeIntervalSince(lastTransition)
            // Hides also wait for the navigation quiet period: no Dock change
            // until switching stops on a desktop.
            let wait = hide ? max(navigationWait, 0.12 - candidateAge, 0.3 - transitionAge)
                : max(navigationWait, DockRevealTiming.remaining(candidateAge: candidateAge, transitionAge: transitionAge))
            if wait <= 0 {
                cancelRevealCheck()
                if hide {
                    let sentExit = overlayDock.hide(forceExit: false)
                    overlayReassert.reset()
                    lastTransition = Date()
                    log("VISIBILITY overlay=hidden clearedOverride=\(sentExit) autohide=\(autoHide()) hold=\(hold)")
                } else {
                    overlayDock.show()
                    overlayReassert.reset()
                    overlayReassert.noteEnter(at: nowUptime)
                    lastTransition = Date()
                    log("VISIBILITY overlay=shown override=tileSize autohide=\(autoHide()) hold=\(hold)")
                }
            } else { scheduleRevealCheck(after: wait) }
        } else if !hide,
                  navigationWait <= 0,
                  let dockVisuallyHidden,
                  overlayReassert.shouldReassert(dockVisuallyHidden: dockVisuallyHidden,
                                                 heldOpen: overlayDock.isHeldOpen,
                                                 cursorInDock: overlayDock.cursorInDock(),
                                                 overviewActive: overviewActive,
                                                 at: nowUptime) {
            overlayDock.reassertShow()
            log("OVERLAY_REASSERT attempt=\(overlayReassert.attempts) action=cycleOverride")
        }
        if isApp { updateAppStatus("Enabled") }
        else { item.button?.title = hold ? "Slipstream Lab: Shown" : "Slipstream Lab: Auto" }
        summary.stringValue = "\(hold ? "Hold Dock Shown" : "Automatic Hiding") running. \(max(0, Int(deadline.timeIntervalSinceNow))) seconds left."
    }

    func unknownFocus() {
        if unknownSince == nil { unknownSince = Date() }
        // An unresponsive app must not switch Slipstream off. Hold the Dock as it is and keep checking.
        if Date().timeIntervalSince(unknownSince!) > 3, !focusUnavailableLogged {
            focusUnavailableLogged = true
            log("FOCUS_UNAVAILABLE app=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown") seconds=3; Dock held, still checking")
        }
    }

    @objc func stop() { stopWithMessage("Stopped. Normal Dock settings restored.") }
    func stopWithMessage(_ message: String) {
        guard active else { return }
        focusGeneration += 1
        cancelRevealCheck()
        navigationReveal = DockNavigationRevealGate()
        active = false
        lifecyclePaused = false
        waitingForWakeFocus = false
        resumeGeneration += 1
        overlayDock.stop()
        overlayEndpoint = nil
        overlayEndpointRefreshedAt = .distantPast
        overlayDock.updateEndpoint(nil)
        overlayReassert.reset()
        timer?.invalidate()
        timer = nil
        heartbeat?.fileHandleForWriting.closeFile()
        heartbeat = nil
        log("STOP \(message)")
        if !isApp { item.button?.title = "Slipstream Lab: Off" }
        updateAppStatus("Restoring Dock...")
        summary.stringValue = "Restoring normal Dock settings..."
        let process = guardian
        DispatchQueue.global().async {
            process?.waitUntilExit()
            DispatchQueue.main.async {
                if process?.terminationStatus != 0, let original = self.originalAutoHide {
                    restoreDock(original, reason: "parent fallback after guardian failure")
                }
                self.guardian = nil
                self.originalAutoHide = nil
                self.summary.stringValue = process?.terminationStatus == 0 ? message : "Cleanup helper failed. Check native Dock auto-hide in System Settings."
                self.updateAppStatus(self.summary.stringValue)
                if self.resumeAfterRestore {
                    self.resumeAfterRestore = false
                    if process?.terminationStatus == 0 { self.scheduleResume() }
                } else {
                    UserDockPreference.clear()
                }
            }
        }
    }
    @objc func freshWindow() {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = hold ? ["--test-window"] : ["--test-window", "--regular"]
        do { try process.run(); demos.append(process) } catch { summary.stringValue = "Could not open test window." }
    }
    @objc func quit() { terminating = true; resumeAfterRestore = false; NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        resumeAfterRestore = false
        #if SLIPSTREAM_APP
        KeyboardSwitching.shared.willBeginDesktopSlide = nil
        KeyboardSwitching.shared.didEndDesktopSlide = nil
        TrackpadCompletion.shared.willBeginDesktopSlide = nil
        TrackpadCompletion.shared.didEndDesktopSlide = nil
        spacesController.shutdown()
        #endif
        stop()
        // stop() already waits for the guardian on a background thread, which can
        // consume its exit notification; a second waitUntilExit() here could block
        // quit forever after the Dock was restored. Poll with a bound instead.
        if let guardian {
            let limit = Date().addingTimeInterval(3)
            while guardian.isRunning, kill(guardian.processIdentifier, 0) == 0, Date() < limit { usleep(20_000) }
            if !guardian.isRunning, guardian.terminationStatus != 0, let originalAutoHide {
                restoreDock(originalAutoHide, reason: "termination fallback")
            }
            UserDockPreference.clear()
        }
        demos.filter(\.isRunning).forEach { $0.terminate() }
        if arguments.contains("--signal-smoke-test") { print("SIGNAL_CLEANUP_PASS graceful application termination") }
    }
}

let application = NSApplication.shared
application.setActivationPolicy(arguments.contains("--regular") ? .regular : .accessory)
if arguments.contains("--test-window") {
    application.finishLaunching()
    let r = DockAPI()?.read().rect ?? .zero
    let list = NSScreen.screens
    let top = list.first?.frame.maxY ?? 0
    let screen = list.first { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height).contains(CGPoint(x: r.midX, y: r.maxY - 1)) } ?? list.first!
    let window = NSWindow(contentRect: CGRect(x: screen.frame.midX - 320, y: screen.frame.midY - 220, width: 640, height: 440),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
    window.title = "Slipstream Lab - Fresh Process Test Window"
    window.isReleasedWhenClosed = false
    let label = NSTextField(wrappingLabelWithString: "Disposable test window. Resize it or double-click its title bar. Compare its maximized height with an app that was already running before the experiment.")
    label.frame = CGRect(x: 24, y: 280, width: 570, height: 100)
    window.contentView?.addSubview(label)
    window.makeKeyAndOrderFront(nil)
    application.activate(ignoringOtherApps: true)
    if !arguments.contains("--manual") { DispatchQueue.main.asyncAfter(deadline: .now() + (arguments.contains("--regular") ? 2 : 0.5)) {
        window.zoom(nil)
        log("FRESH_WINDOW frame=\(rectText(window.frame)) visible=\(rectText(screen.visibleFrame))")
    } }
    let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
        if !window.isVisible && !window.isMiniaturized { application.terminate(nil) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 600) { application.terminate(nil) }
    withExtendedLifetime((window, timer)) { application.run() }
} else {
    let delegate = Lab()
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
