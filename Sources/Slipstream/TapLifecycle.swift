import CoreGraphics
import Foundation

// Keep our already-encoded frames off the AX/UI thread. Native input decisions
// still execute synchronously on main, preserving gesture/key ownership and
// proxy lifetime. Auxiliary clicks only enqueue bookkeeping and pass unchanged.
// This run loop sleeps when there are no incoming events.
// Fast-path state read on the input thread to avoid blocking WindowServer on
// DispatchQueue.main.sync for ordinary typing and clicks while idle.
final class LabInputFastPath {
    static let shared = LabInputFastPath()
    private var lock = os_unfair_lock_s()
    private var activeClients: Int = 0
    private var keyboardActive = false
    private var trackpadActive = false
    private var overviewArmed = false
    private var claimedKeys: Set<Int64> = []

    func setKeyboardState(active: Bool, overviewArmed: Bool, claimed: Set<Int64>) {
        os_unfair_lock_lock(&lock)
        keyboardActive = active
        self.overviewArmed = overviewArmed
        claimedKeys = claimed
        os_unfair_lock_unlock(&lock)
    }

    func setTrackpadState(active: Bool) {
        os_unfair_lock_lock(&lock)
        trackpadActive = active
        os_unfair_lock_unlock(&lock)
    }

    func canBypassMain(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .leftMouseDown, .rightMouseDown:
            os_unfair_lock_lock(&lock)
            let busy = keyboardActive || trackpadActive || overviewArmed
            os_unfair_lock_unlock(&lock)
            return !busy
        case .keyDown, .keyUp:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let modifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
            let isControlArrow = (123...126).contains(code) && event.flags.intersection(modifiers) == .maskControl
            if isControlArrow { return false }
            os_unfair_lock_lock(&lock)
            let needsMain = trackpadActive || keyboardActive ||
                (overviewArmed && (code == 53 || code == 36)) ||
                claimedKeys.contains(code)
            os_unfair_lock_unlock(&lock)
            return !needsMain
        default:
            return false
        }
    }
}

enum LabInputDelivery {
    static let runLoop: CFRunLoop = {
        let ready = DispatchSemaphore(value: 0)
        var result: CFRunLoop?
        let thread = Thread {
            RunLoop.current.add(Port(), forMode: .default)
            result = CFRunLoopGetCurrent()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "Slipstream Spaces Input"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return result!
    }()

    static func route(_ type: CGEventType, _ event: CGEvent,
                      transit: LabGestureTransit,
                      auxiliaryMouseDown: (() -> Void)? = nil,
                      allowFastBypass: Bool = false,
                      policy: () -> Unmanaged<CGEvent>?) -> Unmanaged<CGEvent>? {
        // A disabled-tap notice must always reach lifecycle policy, even when
        // its attached event happens to carry our synthetic marker.
        if type != .tapDisabledByTimeout && type != .tapDisabledByUserInput,
           isSyntheticGesture(event) {
            transit.observe(event)
            return Unmanaged.passUnretained(event)
        }
        if type == .otherMouseDown, let auxiliaryMouseDown {
            // No event or tap proxy escapes the callback. Enqueue before the
            // next key's synchronous policy so shortcut-buffer ordering holds.
            if Thread.isMainThread { auxiliaryMouseDown() }
            else { DispatchQueue.main.async(execute: auxiliaryMouseDown) }
            return Unmanaged.passUnretained(event)
        }
        if allowFastBypass, LabInputFastPath.shared.canBypassMain(type, event) {
            return Unmanaged.passUnretained(event)
        }
        if Thread.isMainThread { return policy() }
        let started = ProcessInfo.processInfo.systemUptime
        let result = DispatchQueue.main.sync(execute: policy)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        if elapsed > 0.025 {
            LabLog.shared.write("INPUT_POLICY_WAIT tap=\(transit.name) type=\(type.rawValue) elapsedMs=\(elapsed * 1000)")
        }
        return result
    }

    static func testIsolation() {
        let loop = runLoop
        let event = prepareMissionControlDockEvent(phase: kCGSGesturePhaseChanged,
            motion: kGestureMotionHorizontal, direction: 1,
            progressMagnitude: 0.25, augmented: true)!
        let transit = LabGestureTransit(name: "offline")
        let started = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
            started.signal()
            Thread.sleep(forTimeInterval: 0.025)
            for _ in 0..<120 {
                let result = route(event.type, event, transit: transit) {
                    preconditionFailure("Synthetic frame reached main-thread policy")
                }
                precondition(result?.takeUnretainedValue() === event)
            }
            finished.signal()
        }
        CFRunLoopWakeUp(loop)
        precondition(started.wait(timeout: .now() + 1) == .success)
        // No run-loop pumping: main is genuinely unavailable to the input path.
        precondition(finished.wait(timeout: .now() + 0.25) == .success)
        var handled = 0
        let native = CGEvent(source: nil)!
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
            for (type, input) in [(CGEventType.keyDown, native), (.tapDisabledByTimeout, event), (.tapDisabledByUserInput, event)] {
                _ = route(type, input, transit: transit) {
                    precondition(Thread.isMainThread)
                    handled += 1
                    return nil
                }
            }
        }
        CFRunLoopWakeUp(loop)
        let deadline = Date().addingTimeInterval(1)
        while handled < 3 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(handled == 3)
        print("INPUT_DELIVERY_PASS 120 synthetic callbacks bypass blocked main; native policy and both tap notices remain on main; no taps installed or input posted")

        var order: [Int] = []
        let passed = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
            let result = route(.otherMouseDown, native, transit: transit, auxiliaryMouseDown: {
                precondition(Thread.isMainThread)
                order.append(1)
            }) {
                preconditionFailure("Auxiliary click reached synchronous policy")
            }
            precondition(result?.takeUnretainedValue() === native)
            passed.signal()
            _ = route(.keyDown, native, transit: transit) {
                precondition(Thread.isMainThread && order == [1])
                order.append(2)
                return Unmanaged.passUnretained(native)
            }
        }
        CFRunLoopWakeUp(loop)
        // The click returns while main is blocked; its bookkeeping must still
        // precede a following Ctrl+Arrow handled on the same input run loop.
        precondition(passed.wait(timeout: .now() + 0.25) == .success && order.isEmpty)
        let auxiliaryDeadline = Date().addingTimeInterval(1)
        while order.count < 2 && Date() < auxiliaryDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(order == [1, 2])
        print("AUXILIARY_INPUT_PASS click bypasses blocked main unchanged; bookkeeping precedes next key; no taps installed or input posted")
    }
}

// One WindowServer round trip per frame, not one per enabled feature. Client
// policy still runs on main; generated frames bypass both clients on the input
// thread. Detaching one client must never disable the other's physical tap.
final class LabSharedInputTap {
    static let shared = LabSharedInputTap()
    enum Client: CaseIterable { case trackpad, keyboard }
    private struct Entry {
        let mask: CGEventMask
        let callback: (CGEventTapProxy, CGEventType, CGEvent) -> Unmanaged<CGEvent>?
        let auxiliaryMouseDown: (() -> Void)?
        let attachedAt: TimeInterval
    }
    private var clients: [Client: Entry] = [:]
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var generation = 0
    private static let transit = LabGestureTransit(name: "shared")
    private static let mask = [CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue,
        CGEventType.leftMouseDown.rawValue, CGEventType.rightMouseDown.rawValue,
        CGEventType.otherMouseDown.rawValue, UInt32(kCGSEventGesture), UInt32(kCGSEventDockControl)]
        .reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1) }

    func attach(_ client: Client, mask: CGEventMask,
                auxiliaryMouseDown: (() -> Void)? = nil,
                callback: @escaping (CGEventTapProxy, CGEventType, CGEvent) -> Unmanaged<CGEvent>?) -> CFMachPort? {
        precondition(Thread.isMainThread && clients[client] == nil)
        precondition(mask & (1 << CGEventType.otherMouseDown.rawValue) == 0 || auxiliaryMouseDown != nil)
        if tap == nil {
            generation += 1
            guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: Self.mask, callback: { proxy, type, event, info in
                    let generation = Int(bitPattern: info)
                    let auxiliaryMouseDown: (() -> Void)?
                    if type == .otherMouseDown {
                        let receivedAt = ProcessInfo.processInfo.systemUptime
                        auxiliaryMouseDown = {
                            LabSharedInputTap.shared.receiveAuxiliaryMouseDown(generation: generation, receivedAt: receivedAt)
                        }
                    } else { auxiliaryMouseDown = nil }
                    return LabInputDelivery.route(type, event, transit: LabSharedInputTap.transit,
                        auxiliaryMouseDown: auxiliaryMouseDown, allowFastBypass: true) {
                        LabSharedInputTap.shared.receive(proxy, type, event, generation: generation)
                    }
                }, userInfo: UnsafeMutableRawPointer(bitPattern: generation)) else { return nil }
            guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
                CFMachPortInvalidate(port); return nil
            }
            self.tap = port; self.source = source
            CFRunLoopAddSource(LabInputDelivery.runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            guard CGEvent.tapIsEnabled(tap: port) else { close(); return nil }
            LabLog.shared.write("INPUT_SHARED_START one session hook for keyboard and trackpad")
        }
        clients[client] = Entry(mask: mask, callback: callback,
            auxiliaryMouseDown: auxiliaryMouseDown, attachedAt: ProcessInfo.processInfo.systemUptime)
        return tap
    }

    var isHealthy: Bool {
        precondition(Thread.isMainThread)
        guard !clients.isEmpty, let tap else { return clients.isEmpty }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    func detach(_ client: Client) {
        precondition(Thread.isMainThread)
        clients.removeValue(forKey: client)
        if clients.isEmpty { close() }
    }

    private func close() {
        generation += 1
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(LabInputDelivery.runLoop, source, .commonModes) }
        tap = nil; source = nil
    }

    private func receive(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
                         generation: Int) -> Unmanaged<CGEvent>? {
        guard self.generation == generation, tap != nil else { return Unmanaged.passUnretained(event) }
        // Keep trackpad-first ordering: a click/key finishes an owned finger
        // tail before keyboard policy sees it. A swallowed gesture stops here.
        let handlers = Client.allCases.compactMap { client -> (CGEventMask, (CGEvent) -> Unmanaged<CGEvent>?)? in
            guard let entry = clients[client] else { return nil }
            return (entry.mask, { entry.callback(proxy, type, $0) })
        }
        return Self.dispatch(type, event, handlers: handlers)
    }

    private func receiveAuxiliaryMouseDown(generation: Int, receivedAt: TimeInterval) {
        precondition(Thread.isMainThread)
        guard self.generation == generation else { return }
        for client in Client.allCases {
            guard let entry = clients[client],
                  entry.mask & (1 << CGEventType.otherMouseDown.rawValue) != 0,
                  receivedAt >= entry.attachedAt else { continue }
            // Ignore a queued press from before a client was stopped/restarted,
            // even if the other client kept the shared physical tap alive.
            entry.auxiliaryMouseDown?()
        }
    }

    private static func dispatch(_ type: CGEventType, _ event: CGEvent,
                                 handlers: [(CGEventMask, (CGEvent) -> Unmanaged<CGEvent>?)]) -> Unmanaged<CGEvent>? {
        let notice = type == .tapDisabledByTimeout || type == .tapDisabledByUserInput
        var result: Unmanaged<CGEvent>? = Unmanaged.passUnretained(event)
        for (mask, handle) in handlers where notice || (type.rawValue < 64 && mask & (1 << type.rawValue) != 0) {
            // Lifecycle notices must reach both clients even if one tears down
            // the shared tap; their own registration IDs reject retired work.
            if notice { _ = handle(event) }
            else if let current = result { result = handle(current.takeUnretainedValue()) }
        }
        return result
    }

    static func testRouting() {
        let event = CGEvent(source: nil)!
        let keyMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        var visited: [Int] = []
        let pass: (CGEvent) -> Unmanaged<CGEvent>? = { visited.append(1); return Unmanaged.passUnretained($0) }
        let consume: (CGEvent) -> Unmanaged<CGEvent>? = { _ in visited.append(2); return nil }
        precondition(dispatch(.keyDown, event, handlers: [(keyMask, pass), (keyMask, consume)]) == nil)
        precondition(visited == [1, 2]); visited = []
        precondition(dispatch(.keyDown, event, handlers: [(keyMask, consume), (keyMask, pass)]) == nil)
        precondition(visited == [2]); visited = []
        precondition(dispatch(.keyUp, event, handlers: [(keyMask, pass)])?.takeUnretainedValue() === event)
        precondition(visited.isEmpty)
        for notice in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            _ = dispatch(notice, event, handlers: [(keyMask, consume), (keyMask, pass)])
            precondition(visited == [2, 1]); visited = []
        }
        let owner = LabSharedInputTap()
        let entry = Entry(mask: keyMask, callback: { _, _, event in Unmanaged.passUnretained(event) },
            auxiliaryMouseDown: nil, attachedAt: 0)
        owner.clients = [.keyboard: entry, .trackpad: entry]
        let generation = owner.generation
        let auxiliary = Entry(mask: CGEventMask(1 << CGEventType.otherMouseDown.rawValue),
            callback: { _, _, _ in preconditionFailure("Auxiliary observer used event policy") },
            auxiliaryMouseDown: { visited.append(3) }, attachedAt: 10)
        owner.clients[.keyboard] = auxiliary
        owner.clients[.trackpad] = Entry(mask: keyMask, callback: entry.callback,
            auxiliaryMouseDown: { preconditionFailure("Auxiliary observer ignored client mask") }, attachedAt: 0)
        owner.receiveAuxiliaryMouseDown(generation: generation, receivedAt: 9)
        owner.receiveAuxiliaryMouseDown(generation: generation + 1, receivedAt: 11)
        precondition(visited.isEmpty)
        owner.receiveAuxiliaryMouseDown(generation: generation, receivedAt: 11)
        precondition(visited == [3]); visited = []
        owner.detach(.keyboard)
        precondition(owner.clients.count == 1 && owner.clients[.trackpad] != nil && owner.generation == generation)
        owner.clients[.keyboard] = Entry(mask: auxiliary.mask, callback: auxiliary.callback,
            auxiliaryMouseDown: auxiliary.auxiliaryMouseDown, attachedAt: 20)
        owner.receiveAuxiliaryMouseDown(generation: generation, receivedAt: 11)
        precondition(visited.isEmpty)
        owner.detach(.keyboard)
        owner.detach(.trackpad)
        precondition(owner.clients.isEmpty && owner.generation > generation)
        print("SHARED_INPUT_PASS ordered ownership, no duplicate delivery, masks, both lifecycle notices and stale auxiliary observers; no taps installed or input posted")
    }
}

// Policy access remains on main. IDs keep delayed notifications
// from a retired tap from shutting down a newly started test.
final class TapLifecycle {
    enum Notice { case timeout, disabled }
    enum Decision: Equatable { case ignoreRetired, ignoreExpected, stopTimeout, stopDisabled }
    private var nextID = 0
    private var expected: [Int: Int] = [:]

    func register() -> Int {
        nextID += 1
        expected[nextID] = 0
        return nextID
    }
    func expectDisable(_ id: Int) {
        if let count = expected[id] { expected[id] = count + 1 }
    }
    func retire(_ id: Int) { expected.removeValue(forKey: id) }
    func receive(_ notice: Notice, id: Int) -> Decision {
        guard let count = expected[id] else { return .ignoreRetired }
        if case .timeout = notice { return .stopTimeout }
        if count > 0 { expected[id] = count - 1; return .ignoreExpected }
        return .stopDisabled
    }
}

let labTapLifecycle = TapLifecycle()
private var labTapRegistrations: [(port: CFMachPort, id: Int)] = []

func labRegisterTap(_ tap: CFMachPort, id: Int) {
    labTapRegistrations.append((tap, id))
}

func labSetTapEnabled(_ tap: CFMachPort, _ enabled: Bool) {
    guard CGEvent.tapIsEnabled(tap: tap) != enabled else { return }
    if !enabled, let entry = labTapRegistrations.first(where: { CFEqual($0.port, tap) }) {
        labTapLifecycle.expectDisable(entry.id)
    }
    CGEvent.tapEnable(tap: tap, enable: enabled)
}

func labRetireTap(_ tap: CFMachPort) {
    for entry in labTapRegistrations where CFEqual(entry.port, tap) {
        labTapLifecycle.retire(entry.id)
    }
    labTapRegistrations.removeAll { CFEqual($0.port, tap) }
}

func labHandleTapNotice(_ type: CGEventType, userInfo: UnsafeMutableRawPointer?) -> Bool {
    guard type == .tapDisabledByTimeout || type == .tapDisabledByUserInput else { return false }
    let id = userInfo.map { Int(bitPattern: $0) } ?? 0
    let decision = labTapLifecycle.receive(type == .tapDisabledByTimeout ? .timeout : .disabled, id: id)
    LabLog.shared.write("TAP_NOTICE id=\(id) type=\(type.rawValue) decision=\(decision)")
    switch decision {
    case .ignoreRetired, .ignoreExpected: break
    case .stopTimeout, .stopDisabled:
        #if SLIPSTREAM_APP
        labRecoverFromTapDisable(decision == .stopTimeout ? "input tap timed out" : "input tap was disabled externally")
        #else
        labAcceptsGesture = false
        gEnabled = false
        resetSwipeIntercept()
        for tap in [gSwipeTap, gGestureEnvelopeTap].compactMap({ $0 }) {
            labSetTapEnabled(tap, false)
        }
        labTapFault?(decision == .stopTimeout ? "input tap timed out" : "input tap was disabled externally")
        #endif
    }
    return true
}

func testTapLifecycle() {
    LabInputDelivery.testIsolation()
    LabSharedInputTap.testRouting()
    let state = TapLifecycle()
    let envelope = state.register()
    state.expectDisable(envelope)
    precondition(state.receive(.disabled, id: envelope) == .ignoreExpected)
    precondition(state.receive(.disabled, id: envelope) == .stopDisabled)
    state.expectDisable(envelope)
    precondition(state.receive(.timeout, id: envelope) == .stopTimeout)
    precondition(state.receive(.disabled, id: envelope) == .ignoreExpected)
    state.expectDisable(envelope); state.expectDisable(envelope)
    precondition(state.receive(.disabled, id: envelope) == .ignoreExpected)
    precondition(state.receive(.disabled, id: envelope) == .ignoreExpected)
    state.retire(envelope)
    let replacement = state.register()
    precondition(replacement != envelope)
    precondition(state.receive(.timeout, id: envelope) == .ignoreRetired)
    precondition(state.receive(.disabled, id: envelope) == .ignoreRetired)
    precondition(state.receive(.timeout, id: replacement) == .stopTimeout)
    precondition(state.receive(.disabled, id: replacement) == .stopDisabled)
    print("TAP_LIFECYCLE_PASS expected disables, real timeout, external disable, retired callbacks")
}
