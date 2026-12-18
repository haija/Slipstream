import AppKit

final class LabKeyboardAdmission {
    private let lock = NSLock()
    private var open = false
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }
    func set(_ value: Bool) { lock.lock(); open = value; lock.unlock() }
}
let labKeyboardAdmission = LabKeyboardAdmission()

// One native gesture owns the input path through its bounded settling period.
// Event-source PIDs identify posters, not necessarily the physical input device.
struct LabNativeSwipeHandoff {
    private var active = false
    private var until = 0.0
    mutating func begin(at time: TimeInterval) { active = true; until = time + 15 }
    func blocks(at time: TimeInterval) -> Bool { time < until }
    mutating func receive(phase: Int64, at time: TimeInterval) -> Bool {
        guard blocks(at: time) else { active = false; return false }
        if phase == kCGSGesturePhaseBegan { begin(at: time) }
        else if phase == kCGSGesturePhaseEnded || phase == kCGSGesturePhaseCancelled {
            active = false; until = time + 0.35
        } else if active { until = time + 15 }
        return true
    }
}

// A shortcut passed through during native ownership can start another native
// animation without a new DockControl Began. Keep that burst native instead
// of taking over halfway through it. No timer or input replay is needed.
struct LabNativeShortcutLease {
    static let quietPeriod = LabKeyboardCommitWindow.nativeAnimationTimeout
    private var until: TimeInterval = 0
    func blocks(at time: TimeInterval) -> Bool { time < until }
    mutating func passed(at time: TimeInterval) { until = time + Self.quietPeriod }
}

func labKeyboardCanOwnDesktop(_ state: LabKeyboardDisplayState?, spaces: [CGSSpaceID], index: Int) -> Bool {
    guard let state, spaces.indices.contains(index) else { return false }
    return state.animating == false && state.spaces == spaces &&
        state.observed == spaces[index] && state.snapshot == state.observed
}

// Overview windows can disappear before WindowManager finishes dismissal.
// Track the triggering input, not just the instantaneous window-list marker.
struct LabKeyboardOverviewGate {
    static let settling: TimeInterval = 0.8
    private var until: TimeInterval = 0
    private var dismissalArmed = false
    mutating func control(at time: TimeInterval) {
        dismissalArmed = true
        until = time + Self.settling
    }
    mutating func dismiss(at time: TimeInterval) -> Bool {
        guard dismissalArmed else { return false }
        dismissalArmed = false
        until = time + Self.settling
        return true
    }
    mutating func observe(_ state: DockOverviewState?, at time: TimeInterval) {
        if state != .desktop { dismissalArmed = true }
        else if time >= until { dismissalArmed = false }
    }
    func blocks(at time: TimeInterval) -> Bool { time < until }
    var isArmed: Bool { dismissalArmed }
}

#if SLIPSTREAM_APP
// Explicit, bounded diagnostic only. Records shortcut metadata, never text,
// mouse movement, window titles, or input outside the workspace shortcut.
private final class SwitchInputProbe {
    static let shared = SwitchInputProbe()
    let started = ProcessInfo.processInfo.systemUptime
    var rows: [String] = []
    var arrows: Set<Int64> = []
    var samples = 0
    var stopped = false
    func receive(_ type: CGEventType, _ event: CGEvent) {
        guard rows.count < 600, !stopped else { stopped = true; return }
        let detail: String
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            stopped = true; detail = "tapDisabled=\(type.rawValue)"
        } else if type == .keyDown || type == .keyUp {
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            guard (code == 123 || code == 124), event.flags.contains(.maskControl) || arrows.contains(code) else { return }
            if type == .keyDown { arrows.insert(code) } else { arrows.remove(code) }
            let buttons = (3...4).filter { CGEventSource.buttonState(.combinedSessionState, button: CGMouseButton(rawValue: UInt32($0))!) }
            detail = "key=\(code) down=\(type == .keyDown) repeat=\(event.getIntegerValueField(.keyboardEventAutorepeat)) flags=\(event.flags.rawValue) sideButtons=\(buttons)"
        } else if type.rawValue == UInt32(kCGSEventDockControl) {
            guard event.getIntegerValueField(kCGEventGestureHIDType) == kIOHIDEventTypeDockSwipe,
                  event.getIntegerValueField(kCGEventGestureSwipeMotion) == kGestureMotionHorizontal else { return }
            let phase = event.getIntegerValueField(kCGEventGesturePhase)
            if phase == kCGSGesturePhaseChanged { samples += 1; return }
            detail = "gesturePhase=\(phase) changedSamples=\(samples) syntheticSlipstream=\(isSyntheticGesture(event))"
            samples = 0
        } else { return }
        rows.append(String(format: "INPUT t=%.6f pid=%lld %@", ProcessInfo.processInfo.systemUptime - started,
            event.getIntegerValueField(.eventSourceUnixProcessID), detail))
    }
}

func probeSwitchInput() {
    _ = NSApplication.shared
    NSApp.finishLaunching()
    guard AXIsProcessTrusted() else { print("INPUT_PROBE_UNAVAILABLE no permission requested"); return }
    let probe = SwitchInputProbe.shared
    let mask = [Int64(CGEventType.keyDown.rawValue), Int64(CGEventType.keyUp.rawValue), kCGSEventDockControl]
        .reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1) }
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
        options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, _ in
            SwitchInputProbe.shared.receive(type, event)
            return Unmanaged.passUnretained(event)
        }, userInfo: nil), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
        print("INPUT_PROBE_UNAVAILABLE listen-only tap could not be created"); return
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    print("INPUT_PROBE_READY limit=90s/600 records; Control+Left/Right metadata and horizontal gesture boundaries only; no input changed or posted")
    fflush(stdout)
    while !probe.stopped && ProcessInfo.processInfo.systemUptime - probe.started < 90 {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    CGEvent.tapEnable(tap: tap, enable: false)
    CFMachPortInvalidate(tap)
    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    probe.rows.forEach { print($0) }
    print("INPUT_PROBE_STOP records=\(probe.rows.count); no input changed or posted")
}
#endif

// Bounded budget for isolated transient switching hiccups (commit mismatch,
// layout shift, missed animation deadline). An isolated hiccup cancels only
// that single transition; repeated consecutive failures trigger recovery.
struct LabTransientFaultBudget {
    let limit: Int
    let window: TimeInterval
    private var timestamps: [TimeInterval] = []

    init(limit: Int = 4, window: TimeInterval = 30) {
        self.limit = limit
        self.window = window
    }

    mutating func recordSuccess() {
        timestamps.removeAll()
    }

    mutating func recordFault(at now: TimeInterval) -> Bool {
        timestamps.removeAll { now - $0 > window }
        timestamps.append(now)
        return timestamps.count >= limit
    }
}

func labStopForAnimationFault(_ reason: String) {
    // Close admission immediately; the UI/controller teardown is asynchronous.
    #if SLIPSTREAM_APP
    labKeyboardAdmission.set(false)
    #else
    labAcceptsGesture = false; gEnabled = false
    #endif
    labTapFault?(reason)
}

func labRecoverFromTapDisable(_ reason: String) {
    #if SLIPSTREAM_APP
    labKeyboardAdmission.set(false)
    if let recover = labTapRecoverableFault { recover(reason) }
    else { labTapFault?(reason) }
    #else
    labStopForAnimationFault(reason)
    #endif
}

func labKeyboardDirection(keycode: Int64, flags: CGEventFlags) -> Int? {
    let modifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    guard flags.intersection(modifiers) == .maskControl else { return nil }
    if keycode == 123 { return -1 }
    if keycode == 124 { return 1 }
    return nil
}

struct LabSwitchBuffer {
    private var requests: [(direction: Int, time: TimeInterval)] = []
    mutating func append(_ direction: Int, at time: TimeInterval) -> Bool {
        requests.removeAll { time - $0.time > 0.8 }
        guard requests.count < 2 else { return false }
        requests.append((direction, time)); return true
    }
    mutating func take(at time: TimeInterval) -> Int? {
        requests.removeAll { time - $0.time > 0.8 }
        return requests.isEmpty ? nil : requests.removeFirst().direction
    }
    mutating func clear() { requests.removeAll() }
}

struct LabKeyboardCommitWindow {
    enum Decision: Equatable { case acknowledged, wait(TimeInterval), timedOut }
    static let timeout: TimeInterval = 0.8
    static let nativeAnimationTimeout: TimeInterval = 3.0
    let started: TimeInterval
    func decide(expected: CGSSpaceID, observed: CGSSpaceID,
                animating: Bool? = nil, at now: TimeInterval) -> Decision {
        // Publishing a destination is not necessarily the end of Dock cleanup.
        // Unknown animation state preserves the prior compatibility fallback.
        if expected == observed && animating != true { return .acknowledged }
        let elapsed = now - started
        // macOS 27 can report animating=false while Dock/WindowManager is still
        // preparing or committing the switch. Live failures later committed
        // successfully, so that flag must not shorten the deadline.
        let limit = Self.nativeAnimationTimeout
        if elapsed >= limit { return .timedOut }
        return .wait(min(elapsed < 0.2 ? 0.008 : (elapsed < Self.timeout ? 0.032 : 0.064), limit - elapsed))
    }
}

struct LabKeyboardDisplayState {
    let spaces: [CGSSpaceID]
    let observed: CGSSpaceID
    let snapshot: CGSSpaceID
    let animating: Bool?
    init?(spaces: [CGSSpaceID], snapshot: CGSSpaceID, direct: CGSSpaceID?, animating: Bool?) {
        let observed = direct ?? snapshot
        guard !spaces.isEmpty, !spaces.contains(0), Set(spaces).count == spaces.count,
              spaces.contains(snapshot), spaces.contains(observed) else { return nil }
        self.spaces = spaces; self.snapshot = snapshot
        self.observed = observed; self.animating = animating
    }
}

// Producer cadence alone cannot detect events waiting in the input pipeline.
// Each tap has its own observer on the shared input run loop. Keeping stages
// separate avoids double-counting interleaved callbacks as duplicate frames.
// These timings end at Slipstream's tap, NOT at compositor presentation.
final class LabGestureTransit {
    static let keyboard = LabGestureTransit(name: "keyboard")
    static let trackpad = LabGestureTransit(name: "trackpad")
    let name: String
    init(name: String = "test") { self.name = name }
    private let tickSeconds: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()
    private var lastTimestamp = 0.0
    private var lastPhase: Int64 = -1
    private var samples = 0
    private var maximumAge = 0.0
    private var firstAge = 0.0
    private var previousEnd: TimeInterval?
    private var idle: TimeInterval?

    func observe(_ event: CGEvent) {
        guard isSyntheticGesture(event),
              event.getIntegerValueField(kCGSEventTypeField) == kCGSEventDockControl,
              event.getIntegerValueField(kCGEventGestureSwipeMotion) == kGestureMotionHorizontal else { return }
        let phase = event.getIntegerValueField(kCGEventGesturePhase)
        // Fresh synthetic CGEvents have timestamp=0 on this host. The gesture
        // field is stamped by our encoder in mach ticks before it is posted.
        let stamp = event.getDoubleValueField(kCGEventGestureTimestamp)
        guard stamp.isFinite, stamp > 0 else { return }
        guard stamp != lastTimestamp || phase != lastPhase else { return }
        lastTimestamp = stamp; lastPhase = phase
        let now = ProcessInfo.processInfo.systemUptime
        let age = max(0, (Double(mach_absolute_time()) - stamp) * tickSeconds)
        if phase == kCGSGesturePhaseBegan || samples == 0 {
            samples = 0; maximumAge = 0; firstAge = age
            idle = previousEnd.map { max(0, now - $0) }
        }
        samples += 1; maximumAge = max(maximumAge, age)
        if phase == kCGSGesturePhaseEnded || phase == kCGSGesturePhaseCancelled {
            LabLog.shared.write("GESTURE_TRANSIT tap=\(name) samples=\(samples) firstAgeMs=\(firstAge * 1000) maxAgeMs=\(maximumAge * 1000) idleSeconds=\(idle.map(String.init(describing:)) ?? "first") phase=\(phase); tap delivery only, not rendered frames")
            previousEnd = now
            samples = 0; maximumAge = 0
        }
    }

    static func testClock() {
        let observer = LabGestureTransit()
        let event = prepareMissionControlDockEvent(phase: kCGSGesturePhaseBegan,
            motion: kGestureMotionHorizontal, direction: 1,
            progressMagnitude: 1.0 / 65536, augmented: true)!
        observer.observe(event)
        observer.observe(event)
        precondition(observer.samples == 1 && observer.maximumAge < 0.1)
        print("GESTURE_TRANSIT_PASS encoder mach clock and duplicate tap observations; no input posted")
    }
}

// Use one layout read and the exact identifier it returns (including "Main").
// This runs only while verifying an owned keyboard transition, never at idle.
func labKeyboardDisplayState(displayUUID: String?, nativeCompletion: Bool) -> LabKeyboardDisplayState? {
    guard let displayUUID, let connection = cgsMainConnection?(), connection != 0,
          let displays = cgsCopyDisplaySpaces?(connection, nil)?.takeRetainedValue() as? [[String: Any]],
          let display = displays.first(where: {
              guard let name = $0["Display Identifier"] as? String else { return false }
              return displayIdentifierMatches(name, uuid: displayUUID)
          }), let name = display["Display Identifier"] as? String,
          let current = display["Current Space"] as? [String: Any],
          let snapshot = (current["id64"] as? NSNumber)?.uint64Value,
          let layout = display["Spaces"] as? [[String: Any]] else { return nil }
    let spaces = layout.compactMap { ($0["id64"] as? NSNumber)?.uint64Value }
    guard spaces.count == layout.count, spaces.contains(snapshot) else { return nil }
    return LabKeyboardDisplayState(spaces: spaces, snapshot: snapshot,
        direct: nativeCompletion ? slsDisplayCurrentSpace?(connection, name as CFString) : nil,
        animating: nativeCompletion ? slsDisplayAnimating?(connection, name as CFString) : nil)
}

final class KeyboardSwitching {
    static let shared = KeyboardSwitching()
    private var tap: CFMachPort?
    private var registration = 0
    private var claimed: Set<Int64> = [] {
        didSet { syncFastPath() }
    }
    private struct Flight {
        let id: UInt64
        let spaces: [CGSSpaceID]
        var target: CGSSpaceID
        let display: String?
        let overview: DockOverviewState
        var commitPolls = 0
        var nativeTailLogged = false
    }
    private var flight: Flight? {
        didSet {
            if oldValue == nil, flight != nil { inputActivity = LabAnimationActivity() }
            if flight == nil { inputActivity?.end(); inputActivity = nil }
            if oldValue?.overview == .desktop, flight == nil { didEndDesktopSlide?() }
            syncFastPath()
        }
    }
    // The producer can finish while its frames are still in the input queue.
    // Keep interactive scheduling until commit, not just until the last post.
    private var inputActivity: LabAnimationActivity?
    // Main-thread consumers defer competing Dock policy until Space commit.
    var isTransitioning: Bool { flight != nil }
    private var generation: UInt64 = 0
    private var buffer = LabSwitchBuffer()
    private var nativeHandoff = LabNativeSwipeHandoff()
    private var nativeShortcutLease = LabNativeShortcutLease()
    private var overviewGate = LabKeyboardOverviewGate() {
        didSet { syncFastPath() }
    }
    private var transientFaults = LabTransientFaultBudget()
    private var lastDirectionKey: TimeInterval = 0 // diagnostics: gap between switch shortcuts

    private func syncFastPath() {
        guard self === KeyboardSwitching.shared else { return }
        LabInputFastPath.shared.setKeyboardState(
            active: flight != nil,
            overviewArmed: overviewGate.isArmed,
            claimed: claimed
        )
    }

    // Allows external overview observers (hot corners, external Mission Control
    // shortcuts) to arm dismissal protection so clicks/Esc/Return reach main.
    func observeExternalOverview(active: Bool) {
        overviewGate.observe(active ? .missionControl : .desktop, at: ProcessInfo.processInfo.systemUptime)
    }

    func recordTransientAnimationFault(_ reason: String) {
        let now = ProcessInfo.processInfo.systemUptime
        nativeShortcutLease.passed(at: now)
        if transientFaults.recordFault(at: now) {
            LabLog.shared.write("KEYBOARD_TRANSIENT_LIMIT reason=\(reason); requesting recovery")
            labRecoverFromTapDisable(reason)
        } else {
            LabLog.shared.write("KEYBOARD_TRANSIENT_RECOVER reason=\(reason); transition aborted, keyboard stays active")
        }
    }
    // Slipstream's slide cannot enter or leave a fullscreen Space: Dock never commits
    // it and the 3 s timeout paused smooth switching (165 log, RDP desktop).
    // Those switches go to macOS; keys Slipstream re-posts for that carry this marker.
    static let nativeKeyMarker: Int64 = 0x534C_4950_4E41_5431 // "SLIPNAT1"
    private func isFullscreenSpace(_ space: CGSSpaceID) -> Bool { !getUserDesktops().contains(space) }
    private func postNativeSwitch(_ direction: Int) {
        let flags: CGEventFlags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
        for down in [true, false] {
            guard let key = CGEvent(keyboardEventSource: nil, virtualKey: direction < 0 ? 123 : 124, keyDown: down) else { return }
            key.flags = flags
            key.setIntegerValueField(.eventSourceUserData, value: Self.nativeKeyMarker)
            key.post(tap: .cgSessionEventTap)
        }
    }
    var isRunning: Bool { tap != nil }
    // Optional readiness check runs after returning the key, never on the tap.
    var willBeginDesktopSlide: ((String?) -> (() -> LabSlideReadiness)?)?
    var didEndDesktopSlide: (() -> Void)?

    static func testDockSlideCompletion() {
        let owner = KeyboardSwitching()
        var ended = 0
        owner.didEndDesktopSlide = { ended += 1 }
        let desktop = Flight(id: 1, spaces: [1, 2], target: 2, display: nil, overview: .desktop)
        owner.flight = desktop
        let activity = owner.inputActivity!
        precondition(activity.isActive)
        owner.flight?.target = 1 // retarget/poll is not a completion
        precondition(owner.inputActivity === activity && activity.isActive)
        precondition(ended == 0)
        owner.flight = nil
        owner.flight = nil
        precondition(ended == 1)
        precondition(!activity.isActive && owner.inputActivity == nil)
        owner.flight = desktop
        owner.stop() // fault/disable must also release Dock coordination
        precondition(ended == 2)
        precondition(owner.inputActivity == nil)
        owner.flight = Flight(id: 2, spaces: [1, 2], target: 2, display: nil, overview: .missionControl)
        owner.stop()
        precondition(ended == 2)
        print("KEYBOARD_DOCK_COMPLETION_PASS once per desktop flight, retarget/overview bypass, stop cleanup; no input posted")
    }

    static func testNativeSwipeHandoff() {
        for sourcePID: Int64 in [0, 1139] {
            for _ in 0..<100 {
                let owner = KeyboardSwitching()
                owner.flight = Flight(id: 10, spaces: [41, 42], target: 42,
                    display: nil, overview: .desktop)
                owner.claimed.insert(123)
                precondition(owner.buffer.append(1, at: 10))
                var cancellations = 0, ends = 0
                owner.didEndDesktopSlide = { ends += 1 }
                let cancel = {
                    precondition(!owner.isTransitioning)
                    precondition(owner.buffer.take(at: 10) == nil)
                    cancellations += 1
                }
                // Either input tap may see Began first; cancellation happens once.
                owner.receiveNativeSwipe(phase: kCGSGesturePhaseBegan, sourcePID: sourcePID, at: 10, cancel: cancel)
                owner.receiveNativeSwipe(phase: kCGSGesturePhaseBegan, sourcePID: sourcePID, at: 10, cancel: cancel)
                precondition(cancellations == 1 && ends == 1 && owner.claimed.contains(123))
                owner.receiveNativeSwipe(phase: kCGSGesturePhaseChanged, sourcePID: sourcePID, at: 10.1, cancel: cancel)
                owner.receiveNativeSwipe(phase: kCGSGesturePhaseEnded, sourcePID: sourcePID, at: 10.2, cancel: cancel)
                precondition(owner.nativeHandoff.blocks(at: 10.3))
                precondition(!owner.nativeHandoff.blocks(at: 10.6))
                // Late animation/commit callbacks must not fault or clear a new flight.
                owner.flight = Flight(id: 11, spaces: [41, 42], target: 41,
                    display: nil, overview: .desktop)
                owner.finish(id: 10, success: true, window: LabKeyboardCommitWindow(started: 0))
                precondition(owner.flight?.id == 11 && cancellations == 1)
                owner.stop()
                precondition(!owner.nativeHandoff.blocks(at: 10.3))
            }
        }
        var gate = LabNativeSwipeHandoff()
        gate.begin(at: 1)
        precondition(gate.blocks(at: 15.9) && !gate.blocks(at: 16))
        print("KEYBOARD_NATIVE_HANDOFF_PASS 200 physical/injected tap-order cases, once-only cancellation, no stale commit, bounded gate and unchanged key-up ownership; no input posted")
    }

    func start() -> Bool {
        stop()
        let id = labTapLifecycle.register()
        let mask = [CGEventType.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            .reduce(CGEventMask(1 << kCGSEventDockControl)) { $0 | CGEventMask(1 << $1.rawValue) }
        guard let newTap = LabSharedInputTap.shared.attach(.keyboard, mask: mask, auxiliaryMouseDown: { [weak self] in
            self?.buffer.clear()
        }, callback: { [weak self] proxy, type, event in
            guard let self else { return Unmanaged.passUnretained(event) }
            return self.handle(proxy, type, event, UnsafeMutableRawPointer(bitPattern: id))
        }) else {
            labTapLifecycle.retire(id)
            return false
        }
        tap = newTap; registration = id
        labKeyboardAdmission.set(CGEvent.tapIsEnabled(tap: newTap))
        return CGEvent.tapIsEnabled(tap: newTap)
    }

    func stop() {
        labKeyboardAdmission.set(false)
        generation &+= 1; flight = nil; buffer.clear()
        nativeHandoff = LabNativeSwipeHandoff()
        nativeShortcutLease = LabNativeShortcutLease()
        overviewGate = LabKeyboardOverviewGate()
        transientFaults = LabTransientFaultBudget()
        labTapLifecycle.retire(registration)
        if tap != nil { LabSharedInputTap.shared.detach(.keyboard) }
        tap = nil; registration = 0; claimed.removeAll()
        syncFastPath()
    }

    // Also called by the trackpad tap, whichever tap sees Began first. Draining
    // the producer and posting its cancellation must precede the native Began.
    func observeNativeSwipe(_ proxy: CGEventTapProxy, _ event: CGEvent) {
        guard !isSyntheticGesture(event),
              event.getIntegerValueField(kCGSEventTypeField) == kCGSEventDockControl,
              event.getIntegerValueField(kCGEventGestureHIDType) == kIOHIDEventTypeDockSwipe,
              event.getIntegerValueField(kCGEventGestureSwipeMotion) == kGestureMotionHorizontal else { return }
        receiveNativeSwipe(phase: event.getIntegerValueField(kCGEventGesturePhase),
            sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID),
            at: ProcessInfo.processInfo.systemUptime) {
                var cancellation: CGEvent?
                labStopContinuousSwitch(cancellationDelivery: { cancellation = $0 })
                cancellation?.tapPostEvent(proxy)
            }
    }

    private func yieldToOverview(_ proxy: CGEventTapProxy) {
        receiveOverviewInput {
            var cancellation: CGEvent?
            labStopContinuousSwitch(cancellationDelivery: { cancellation = $0 })
            cancellation?.tapPostEvent(proxy)
        }
    }

    private func receiveOverviewInput(cancel: () -> Void) {
        guard let interrupted = flight else { return }
        generation &+= 1
        flight = nil; buffer.clear()
        cancel()
        LabLog.shared.write("KEYBOARD_OVERVIEW_HANDOFF interruptedTarget=\(interrupted.target); producer stopped before native overview input")
    }

    static func testOverviewHandoff() {
        var gate = LabKeyboardOverviewGate()
        precondition(!gate.blocks(at: 0) && !gate.dismiss(at: 0))
        gate.control(at: 1)
        precondition(gate.blocks(at: 1.79) && !gate.blocks(at: 1.81))
        gate.observe(.appExpose, at: 2)
        // Dismissal may occur long after entry; only that transition is gated.
        precondition(gate.dismiss(at: 100))
        precondition(gate.blocks(at: 100.79) && !gate.blocks(at: 100.81))
        precondition(!gate.dismiss(at: 101))
        gate.observe(.missionControl, at: 102)
        precondition(!gate.blocks(at: 102)) // stable Mission Control stays supported
        precondition(gate.dismiss(at: 103))
        gate.observe(.desktop, at: 103.1)
        precondition(gate.blocks(at: 103.2)) // vanished overlay is not completion
        gate.observe(.desktop, at: 104)
        precondition(!gate.dismiss(at: 105))

        let owner = KeyboardSwitching()
        owner.flight = Flight(id: 10, spaces: [41, 42], target: 42, display: nil, overview: .desktop)
        owner.claimed.insert(124)
        _ = owner.buffer.append(1, at: 10)
        var cancelled = 0
        let cancel = {
            precondition(!owner.isTransitioning && owner.inputActivity == nil)
            precondition(owner.buffer.take(at: 10) == nil)
            cancelled += 1
        }
        owner.receiveOverviewInput(cancel: cancel)
        owner.receiveOverviewInput(cancel: cancel)
        precondition(cancelled == 1 && owner.claimed.contains(124))
        owner.flight = Flight(id: 11, spaces: [41, 42], target: 41, display: nil, overview: .desktop)
        owner.finish(id: 10, success: true, window: LabKeyboardCommitWindow(started: 0))
        precondition(owner.flight?.id == 11)
        owner.stop()

        let savedEnabled = gEnabled, savedAccepts = labAcceptsGesture, savedSpeed = gSwitchSpeed
        let savedAdmission = labKeyboardAdmission.isOpen
        defer {
            owner.stop()
            gEnabled = savedEnabled; labAcceptsGesture = savedAccepts; gSwitchSpeed = savedSpeed
            labKeyboardAdmission.set(savedAdmission)
        }
        gEnabled = true; labAcceptsGesture = true; gSwitchSpeed = 0.5
        labKeyboardAdmission.set(true)
        owner.registration = labTapLifecycle.register()
        let info = UnsafeMutableRawPointer(bitPattern: owner.registration)!
        let proxy = OpaquePointer(bitPattern: 1)! // unused: these idle paths never post
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 125, keyDown: true)!
        down.flags = .maskControl
        precondition(owner.handle(proxy, .keyDown, down, info)?.takeUnretainedValue() === down)
        let click = CGEvent(source: nil)!
        precondition(owner.handle(proxy, .leftMouseDown, click, info)?.takeUnretainedValue() === click)
        let right = CGEvent(keyboardEventSource: nil, virtualKey: 124, keyDown: true)!
        right.flags = .maskControl
        precondition(owner.handle(proxy, .keyDown, right, info)?.takeUnretainedValue() === right)
        precondition(owner.claimed.isEmpty && owner.flight == nil)
        precondition(owner.nativeShortcutLease.blocks(at: ProcessInfo.processInfo.systemUptime))
        print("KEYBOARD_OVERVIEW_HANDOFF_PASS entry/dismissal grace, stable overview allowed, once-only cancellation, stale callback isolation, Control+Down/click/Right passed unchanged; no input posted")
    }

    private func receiveNativeSwipe(phase: Int64, sourcePID: Int64, at time: TimeInterval,
                                    cancel: () -> Void) {
        if phase == kCGSGesturePhaseBegan { nativeHandoff.begin(at: time) }
        _ = nativeHandoff.receive(phase: phase, at: time)
        guard phase == kCGSGesturePhaseBegan, let interrupted = flight else { return }
        generation &+= 1
        flight = nil; buffer.clear()
        cancel()
        LabLog.shared.write("KEYBOARD_NATIVE_HANDOFF sourcePID=\(sourcePID) interruptedTarget=\(interrupted.target); producer stopped before native Began; stale commit discarded; selection unchanged")
    }

    func handle(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
                _ info: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
        let passthrough = Unmanaged.passUnretained(event)
        if labHandleTapNotice(type, userInfo: info) { return passthrough }
        // A callback may have waited on main while its tap was replaced.
        guard registration != 0, info.map({ Int(bitPattern: $0) }) == registration else { return passthrough }
        let now = ProcessInfo.processInfo.systemUptime
        if type.rawValue == UInt32(kCGSEventDockControl) {
            if !isSyntheticGesture(event),
               event.getIntegerValueField(kCGEventGestureHIDType) == kIOHIDEventTypeDockSwipe,
               event.getIntegerValueField(kCGEventGestureSwipeMotion) != kGestureMotionHorizontal {
                overviewGate.control(at: now)
                yieldToOverview(proxy)
            }
            observeNativeSwipe(proxy, event)
            return passthrough
        }
        if type == .leftMouseDown || type == .rightMouseDown {
            if overviewGate.dismiss(at: now) {
                yieldToOverview(proxy)
                LabLog.shared.write("KEYBOARD_OVERVIEW_DISMISS source=click graceMs=800")
            }
            buffer.clear(); return passthrough
        }
        if (type == .keyDown || type == .keyUp),
           event.getIntegerValueField(.eventSourceUserData) == Self.nativeKeyMarker { return passthrough }
        guard labKeyboardAdmission.isOpen else { return passthrough }
        guard labAcceptsGesture, gEnabled, !isNativeSwitchSpeed() else { return passthrough }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp { return claimed.remove(code) != nil ? nil : passthrough }
        guard type == .keyDown else { return passthrough }
        if claimed.contains(code) {
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return nil }
            // Previous key-up was lost (sleep, app switch, or tap reset): clear stale claim.
            claimed.remove(code)
        }
        let modifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
        if (code == 125 || code == 126) && event.flags.intersection(modifiers) == .maskControl {
            overviewGate.control(at: now)
            yieldToOverview(proxy)
            buffer.clear()
            LabLog.shared.write("KEYBOARD_OVERVIEW_CONTROL key=\(code) sourcePID=\(event.getIntegerValueField(.eventSourceUnixProcessID)) graceMs=800")
            return passthrough
        }
        if (code == 53 || code == 36), overviewGate.dismiss(at: now) {
            yieldToOverview(proxy)
            buffer.clear()
            return passthrough
        }
        let direction = labKeyboardDirection(keycode: code, flags: event.flags)
        if direction != nil && overviewGate.blocks(at: now) {
            noteNativeShortcut(event, reason: "overview entry or dismissal settling", at: now)
            buffer.clear(); return passthrough
        }
        if nativeHandoff.blocks(at: now) || nativeShortcutLease.blocks(at: now) {
            if direction != nil { noteNativeShortcut(event, reason: "native handoff or shortcut burst", at: now) }
            buffer.clear(); return passthrough
        }
        // Finish an already-owned transition; new idle input is fully native.
        if labUseNativeAnimation && flight == nil { return passthrough }
        #if SLIPSTREAM_APP
        // Do not create a competing synthetic stream during a physical swipe
        // or its completion. Keyboard-only behavior is unchanged when idle.
        if TrackpadCompletion.shared.isTransitioning {
            if direction != nil { noteNativeShortcut(event, reason: "trackpad transition", at: now) }
            buffer.clear(); return passthrough
        }
        #endif
        guard let direction,
              !CGEventSource.buttonState(.combinedSessionState, button: .left) else {
            buffer.clear(); return passthrough
        }

        let sinceLastKeyMs = Int((now - lastDirectionKey) * 1000)
        lastDirectionKey = now
        // Do not truncate an in-flight curve or query an uncommitted Space.
        if var flight {
            guard flight.display == displayUUIDUnderCursor() else {
                buffer.clear(); return passthrough
            }
            if let current = flight.spaces.firstIndex(of: flight.target),
               flight.spaces.indices.contains(current + direction),
               isFullscreenSpace(flight.spaces[current + direction]) {
                // Never extend a slide into a fullscreen Space; macOS takes it after commit.
                let accepted = buffer.append(direction, at: ProcessInfo.processInfo.systemUptime)
                claimed.insert(code)
                LabLog.shared.write("KEYBOARD_BUFFER_FULLSCREEN accepted=\(accepted)")
                return nil
            }
            if labContinuousKeyboard, let target = labRetargetContinuousSwitch(direction) {
                flight.target = flight.spaces[target]
                self.flight = flight
                claimed.insert(code)
                LabLog.shared.write("KEYBOARD_RETARGET targetIndex=\(target) sourcePID=\(event.getIntegerValueField(.eventSourceUnixProcessID)) sinceLastKeyMs=\(sinceLastKeyMs) autorepeat=\(event.getIntegerValueField(.keyboardEventAutorepeat))")
                return nil
            }
            let accepted = buffer.append(direction, at: ProcessInfo.processInfo.systemUptime)
            if accepted && !labContinuousKeyboard { labExpediteAnimation() }
            claimed.insert(code)
            LabLog.shared.write("KEYBOARD_BUFFER accepted=\(accepted)")
            return nil
        }

        let started = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            if elapsed > 0.03 { LabLog.shared.write("KEYBOARD_SLOW_HANDLER seconds=\(elapsed)") }
        }
        let (spaces, index) = getSpaceList()
        guard index >= 0, spaces.indices.contains(index + direction) else {
            LabLog.shared.write("KEYBOARD_DECLINED unknown layout or desktop boundary")
            return passthrough
        }
        if isFullscreenSpace(spaces[index]) || isFullscreenSpace(spaces[index + direction]) {
            // No native-shortcut lease: the next ordinary switch is Slipstream's again.
            LabLog.shared.write("KEYBOARD_NATIVE_FULLSCREEN from=\(spaces[index]) to=\(spaces[index + direction]); key passed to macOS")
            return passthrough
        }
        let overview = currentDockOverviewState()
        overviewGate.observe(overview, at: now)
        if overview == .desktop {
            let state = labKeyboardDisplayState(displayUUID: displayUUIDUnderCursor(), nativeCompletion: true)
            guard labKeyboardCanOwnDesktop(state, spaces: spaces, index: index) else {
                noteNativeShortcut(event, reason: "native desktop busy or snapshot uncertain", at: now)
                return passthrough
            }
        }
        LabLog.shared.write("KEYBOARD_KEY sinceLastKeyMs=\(sinceLastKeyMs) autorepeat=\(event.getIntegerValueField(.keyboardEventAutorepeat)) sourcePID=\(event.getIntegerValueField(.eventSourceUnixProcessID))")
        guard begin(direction: direction, proxy: proxy, spaces: spaces, index: index, overview: overview,
                    sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)) else {
            LabLog.shared.write("KEYBOARD_DECLINED unsupported overview or event construction failed")
            return passthrough
        }
        claimed.insert(code)
        return nil
    }

    private func noteNativeShortcut(_ event: CGEvent, reason: String, at time: TimeInterval) {
        nativeShortcutLease.passed(at: time)
        LabLog.shared.write("KEYBOARD_NATIVE_SHORTCUT reason=\(reason) sourcePID=\(event.getIntegerValueField(.eventSourceUnixProcessID)) quietMs=\(Int(LabNativeShortcutLease.quietPeriod * 1000)); key passed unchanged, acceleration selection retained")
    }

    private func begin(direction: Int, proxy: CGEventTapProxy?, spaces: [CGSSpaceID], index: Int,
                       overview: DockOverviewState?, rapid: Bool = false, sourcePID: Int64? = nil) -> Bool {
        guard spaces.indices.contains(index + direction), let overview,
              overview == .desktop || overview == .missionControl else { return false }
        generation &+= 1
        let id = generation
        let display = displayUUIDUnderCursor()
        let posted: Bool
        let completed: (Bool) -> Void = { [weak self] success in
            self?.finish(id: id, success: success,
                         window: LabKeyboardCommitWindow(started: ProcessInfo.processInfo.systemUptime))
        }
        if labContinuousKeyboard && gSwitchSpeed != 1 {
            posted = labBeginContinuousSwitch(direction: direction, spaces: spaces.count,
                index: index, overview: overview == .missionControl,
                beforeStart: { [weak self] in
                    overview == .desktop ? self?.willBeginDesktopSlide?(display) : nil
                }, completion: completed)
        } else { switch overview {
        case .desktop:
            posted = gSwitchSpeed == 1 ? postSwitchGesture(direction: direction)
                : labPostSmoothDesktop(direction: direction, spaceCount: spaces.count, rapid: rapid, completion: completed)
        case .missionControl:
            if gSwitchSpeed == 1 {
                guard let proxy else { return false }
                posted = postOverviewSpaceSwitch(proxy: proxy, direction: direction)
            } else {
                posted = labPostSmoothOverview(proxy: proxy, direction: direction, spaceCount: spaces.count, rapid: rapid, completion: completed)
            }
        default:
            return false
        } }
        guard posted else { return false }
        if gSwitchSpeed != 1 {
            flight = Flight(id: id, spaces: spaces, target: spaces[index + direction],
                            display: display, overview: overview)
        }
        gLastSpaceSwitchTime = Date()
        gMenu?.recordSwitch()
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        LabLog.shared.write("KEYBOARD_SWITCH direction=\(direction) speed=\(gSwitchSpeed) rapid=\(rapid) nativePace=\(labMatchNativePace) spaces=\(spaces.count) originIndex=\(index) originSpace=\(spaces[index]) targetSpace=\(spaces[index + direction]) overview=\(String(describing: overview)) build=\(build) sourcePID=\(sourcePID.map(String.init) ?? "buffered")")
        return true
    }

    private func finish(id: UInt64, success: Bool, window: LabKeyboardCommitWindow) {
        guard var current = flight, current.id == id else { return }
        guard success, labAcceptsGesture, gEnabled, current.display == displayUUIDUnderCursor() else {
            flight = nil; buffer.clear(); return
        }
        guard let state = labKeyboardDisplayState(displayUUID: current.display,
                  nativeCompletion: current.overview == .desktop),
              state.spaces == current.spaces,
              let index = state.spaces.firstIndex(of: state.observed) else {
            flight = nil; buffer.clear(); return
        }
        let spaces = state.spaces
        // Finishing event delivery is not the same as WindowServer publishing
        // the committed Space, particularly after a multi-desktop retarget.
        let now = ProcessInfo.processInfo.systemUptime
        current.commitPolls += 1
        flight = current
        let detail = "expectedSpace=\(current.target) observedSpace=\(state.observed) snapshotSpace=\(state.snapshot) animating=\(state.animating.map(String.init) ?? "unknown") observedIndex=\(index) display=\(current.display ?? "unknown") polls=\(current.commitPolls) elapsedMs=\((now - window.started) * 1000)"
        switch window.decide(expected: current.target, observed: state.observed, animating: state.animating, at: now) {
        case .wait(let delay):
            if current.commitPolls == 1 { LabLog.shared.write("KEYBOARD_COMMIT_PENDING \(detail)") }
            if !current.nativeTailLogged && now - window.started >= LabKeyboardCommitWindow.timeout {
                current.nativeTailLogged = true; flight = current
                LabLog.shared.write("KEYBOARD_NATIVE_SETTLE \(detail)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.finish(id: id, success: true, window: window)
            }
            return
        case .timedOut:
            LabLog.shared.write("KEYBOARD_COMMIT_TIMEOUT \(detail) buffered requests discarded")
            flight = nil; buffer.clear()
            recordTransientAnimationFault("Dock did not acknowledge the desktop switch.")
            return
        case .acknowledged:
            transientFaults.recordSuccess()
            if current.commitPolls > 1 { LabLog.shared.write("KEYBOARD_COMMIT_ACK \(detail)") }
        }
        flight = nil
        guard let direction = buffer.take(at: ProcessInfo.processInfo.systemUptime) else { return }
        if spaces.indices.contains(index + direction),
           isFullscreenSpace(spaces[index]) || isFullscreenSpace(spaces[index + direction]) {
            buffer.clear()
            LabLog.shared.write("KEYBOARD_NATIVE_FULLSCREEN buffered to=\(spaces[index + direction]); posted to macOS")
            postNativeSwitch(direction)
            return
        }
        guard currentDockOverviewState() == current.overview,
              !CGEventSource.buttonState(.combinedSessionState, button: .left),
              begin(direction: direction, proxy: nil, spaces: spaces, index: index, overview: current.overview, rapid: true) else {
            buffer.clear(); return
        }
    }
}

func testKeyboardSwitching() {
    var lease = LabNativeShortcutLease()
    precondition(!lease.blocks(at: 10))
    lease.passed(at: 10)
    precondition(lease.blocks(at: 10.35) && lease.blocks(at: 12.99))
    lease.passed(at: 12.9)
    precondition(lease.blocks(at: 15.89) && !lease.blocks(at: 15.91))
    lease = LabNativeShortcutLease()
    precondition(!lease.blocks(at: 11))
    var faultBudget = LabTransientFaultBudget(limit: 4, window: 30)
    precondition(!faultBudget.recordFault(at: 10))
    precondition(!faultBudget.recordFault(at: 11))
    precondition(!faultBudget.recordFault(at: 12))
    faultBudget.recordSuccess()
    precondition(!faultBudget.recordFault(at: 13))
    precondition(!faultBudget.recordFault(at: 14))
    precondition(!faultBudget.recordFault(at: 15))
    precondition(faultBudget.recordFault(at: 16))
    // Stale faults outside the window age out and do not accumulate forever.
    precondition(!faultBudget.recordFault(at: 100))
    let idle = LabKeyboardDisplayState(spaces: [41, 42], snapshot: 41, direct: 41, animating: false)
    precondition(labKeyboardCanOwnDesktop(idle, spaces: [41, 42], index: 0))
    precondition(!labKeyboardCanOwnDesktop(idle, spaces: [42, 41], index: 0))
    precondition(!labKeyboardCanOwnDesktop(idle, spaces: [41, 42], index: 1))
    precondition(!labKeyboardCanOwnDesktop(nil, spaces: [41, 42], index: 0))
    for animating: Bool? in [true, nil] {
        let state = LabKeyboardDisplayState(spaces: [41, 42], snapshot: 41, direct: 41, animating: animating)
        precondition(!labKeyboardCanOwnDesktop(state, spaces: [41, 42], index: 0))
    }
    let disagreeing = LabKeyboardDisplayState(spaces: [41, 42], snapshot: 42, direct: 41, animating: false)
    precondition(!labKeyboardCanOwnDesktop(disagreeing, spaces: [41, 42], index: 0))
    print("KEYBOARD_NATIVE_SHORTCUT_PASS native-key burst renews ownership; no first-switch delay; busy/unknown/mismatched state not claimed; no input posted")
    LabGestureTransit.testClock()
    testContinuousSwitching()
    KeyboardSwitching.testDockSlideCompletion()
    KeyboardSwitching.testNativeSwipeHandoff()
    KeyboardSwitching.testOverviewHandoff()
    precondition(LabKeyboardDisplayState(spaces: [41, 42], snapshot: 41, direct: 42, animating: true)?.observed == 42)
    precondition(LabKeyboardDisplayState(spaces: [41, 42], snapshot: 41, direct: nil, animating: nil)?.observed == 41)
    precondition(LabKeyboardDisplayState(spaces: [41, 42], snapshot: 41, direct: 0, animating: false) == nil)
    precondition(LabKeyboardDisplayState(spaces: [41, 42], snapshot: 41, direct: 43, animating: false) == nil)
    precondition(LabKeyboardDisplayState(spaces: [41, 42], snapshot: 43, direct: 42, animating: false) == nil)
    precondition(LabKeyboardDisplayState(spaces: [41, 41], snapshot: 41, direct: 41, animating: false) == nil)
    precondition(LabKeyboardDisplayState(spaces: [], snapshot: 0, direct: nil, animating: nil) == nil)
    let commit = LabKeyboardCommitWindow(started: 10)
    for elapsed in [0.0, 0.1, 0.2, 0.35, 0.6, 0.79, 0.8, 1.0, 1.95, 2.6, 3.0] {
        precondition(commit.decide(expected: 42, observed: 42, at: 10 + elapsed) == .acknowledged)
        let mismatch = commit.decide(expected: 42, observed: 41, at: 10 + elapsed)
        if elapsed < LabKeyboardCommitWindow.nativeAnimationTimeout {
            guard case .wait(let delay) = mismatch else { preconditionFailure("Premature commit timeout") }
            precondition(delay > 0 && delay <= 0.064)
        } else { precondition(mismatch == .timedOut) }
    }
    precondition(commit.decide(expected: 42, observed: 41, at: 10.2) != .timedOut)
    precondition(commit.decide(expected: 42, observed: 42, at: 10.35) == .acknowledged)
    for observed: CGSSpaceID in [41, 42] {
        for elapsed in [0.0, 0.35, 0.8, 1.25, 1.9, 2.6] {
            guard case .wait(let delay) = commit.decide(expected: 42, observed: observed,
                animating: true, at: 10 + elapsed) else { preconditionFailure("Released an animating display") }
            precondition(delay > 0 && delay <= 0.064)
        }
        precondition(commit.decide(expected: 42, observed: observed, animating: true, at: 13) == .timedOut)
    }
    precondition(commit.decide(expected: 42, observed: 42, animating: false, at: 11.25) == .acknowledged)
    for flag: Bool? in [false, nil, true] {
        precondition(commit.decide(expected: 42, observed: 41, animating: flag, at: 12.6) != .timedOut)
        precondition(commit.decide(expected: 42, observed: 41, animating: flag, at: 13) == .timedOut)
    }
    print("KEYBOARD_NATIVE_SETTLE_PASS late macOS 27 commits tolerated even with false/unknown animation flag; 3-second hard stop; no input posted")
    print("KEYBOARD_COMMIT_PASS immediate/late acknowledgement, intermediate desktop, bounded timeout and lower-rate grace polling; no input posted")
    precondition(labKeyboardDirection(keycode: 123, flags: .maskControl) == -1)
    precondition(labKeyboardDirection(keycode: 124, flags: [.maskControl, .maskSecondaryFn]) == 1)
    precondition(labKeyboardDirection(keycode: 124, flags: []) == nil)
    for flag in [CGEventFlags.maskShift, .maskCommand, .maskAlternate] {
        precondition(labKeyboardDirection(keycode: 123, flags: [.maskControl, flag]) == nil)
    }
    precondition(labKeyboardDirection(keycode: 125, flags: .maskControl) == nil)
    precondition(labKeyboardDirection(keycode: 126, flags: .maskControl) == nil)
    var buffer = LabSwitchBuffer()
    precondition(buffer.append(1, at: 0) && buffer.append(-1, at: 0.1))
    precondition(!buffer.append(1, at: 0.2))
    // Expired entries are pruned on append so stale requests never block fresh input.
    precondition(buffer.append(1, at: 1.5))
    precondition(buffer.take(at: 1.6) == 1 && buffer.take(at: 1.7) == nil)
    precondition(buffer.append(1, at: 0) && buffer.append(-1, at: 0.1))
    precondition(buffer.take(at: 0.4) == 1 && buffer.take(at: 0.5) == -1)
    precondition(buffer.take(at: 0.5) == nil)
    precondition(buffer.append(1, at: 1) && buffer.take(at: 2) == nil)
    precondition(buffer.append(1, at: 3)); buffer.clear()
    precondition(buffer.take(at: 3) == nil)
    let oldAdmission = labAcceptsGesture, oldEnabled = gEnabled, oldFault = labTapFault
    let oldKeyboardAdmission = labKeyboardAdmission.isOpen
    var faultReported = false
    labTapFault = { _ in faultReported = true }
    labAcceptsGesture = true; gEnabled = true
    labKeyboardAdmission.set(true)
    labStopForAnimationFault("test")
    #if SLIPSTREAM_APP
    precondition(labAcceptsGesture && gEnabled && !labKeyboardAdmission.isOpen && faultReported)
    #else
    precondition(!labAcceptsGesture && !gEnabled && faultReported)
    #endif
    labKeyboardAdmission.set(oldKeyboardAdmission)
    labAcceptsGesture = oldAdmission; gEnabled = oldEnabled; labTapFault = oldFault
    print("KEYBOARD_POLICY_PASS control arrows only; other shortcuts unchanged")
}
