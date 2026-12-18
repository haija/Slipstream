// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Slipstream continuous/segmented switching layer, adapted from FasterSwiper
// protocol designs (Apache-2.0, see Vendor/FasterSwiper) for use with Space Rabbit.

import AppKit
import QuartzCore

// Continuous and segmented desktop switching protocol.
#if SLIPSTREAM_APP
var labContinuousKeyboard = true
#else
var labContinuousKeyboard = false
#endif

// Superpose native-shaped steps: new input contributes on the next frame,
// without resetting the existing trajectory or stopping at intermediate Spaces.
struct LabContinuousMotion {
    let profile: LabNativeMotion
    let duration: TimeInterval
    let origin: Int
    let count: Int
    private(set) var target: Int
    private var settled = 0.0
    private var steps: [(time: TimeInterval, delta: Double)] = []
    private(set) var sampledTime: TimeInterval
    private(set) var deadline: TimeInterval

    init(profile: LabNativeMotion, duration: TimeInterval, origin: Int,
         count: Int, direction: Int, time: TimeInterval) {
        self.profile = profile; self.duration = duration
        self.origin = origin; self.count = count; target = origin + direction
        sampledTime = time; deadline = time + duration
        steps = [(time, Double(direction))]
    }

    mutating func retarget(_ direction: Int, at time: TimeInterval) -> Int {
        let next = min(count - 1, max(0, target + direction))
        guard next != target, steps.count < 64 else { return target }
        let time = max(time, sampledTime)
        steps.append((time, Double(next - target)))
        target = next; deadline = time + duration
        return target
    }

    mutating func sample(_ time: TimeInterval) -> Double {
        sampledTime = max(sampledTime, time)
        if duration == 0 { return Double(target - origin) }
        while let first = steps.first, sampledTime - first.time >= duration {
            settled += first.delta; steps.removeFirst()
        }
        return settled + steps.reduce(0) {
            $0 + $1.delta * profile.progress(at: (sampledTime - $1.time) / duration * profile.duration)
        }
    }
}

struct LabContinuousEvent {
    let phase: Int64
    let progress: Double
    let velocity: Double?
}

// Describes protocol events without creating or posting CGEvents. Single desktop
// slides keep their accepted recipe. Multi-desktop travel and Mission Control
// commit at crossed boundaries instead of piling up instant commits at the end.
struct LabContinuousProtocol {
    let overview: Bool
    let boundary: Double
    private(set) var position = 0.0
    private var segmentOrigin = 0.0
    private var active = false
    private var latestDirection = 1.0
    private(set) var segmentedDesktop = false
    private let epsilon = 1.0 / 65536
    private let margin = 20.0 / 1_000_000

    init(count: Int, overview: Bool) {
        self.overview = overview; boundary = Double(count) / Double(count - 1)
    }

    mutating func enableDesktopSegments() {
        guard !overview, !segmentedDesktop else { return }
        // Retargeting runs on the producer queue, before the first boundary.
        // Keep the current Began/progress; only subsequent boundary commits change.
        precondition(abs(position) < 1)
        segmentedDesktop = true
    }

    mutating func move(to next: Double, final: Bool = false) -> [LabContinuousEvent] {
        var events: [LabContinuousEvent] = []
        func event(_ phase: Int64, _ progress: Double, _ velocity: Double? = nil) {
            events.append(LabContinuousEvent(phase: phase, progress: progress, velocity: velocity))
        }
        if !overview && !segmentedDesktop {
            if next != position {
                latestDirection = next > position ? 1 : -1
                if !active { event(kCGSGesturePhaseBegan, epsilon * latestDirection); active = true }
                var effective = next
                if abs(next - next.rounded()) <= margin {
                    effective = next.rounded() - margin * latestDirection
                }
                event(kCGSGesturePhaseChanged, effective * boundary)
                position = next
            }
            if final && active {
                if next == 0 {
                    event(kCGSGesturePhaseCancelled, -epsilon * latestDirection, epsilon * latestDirection)
                } else {
                    let sign = next > 0 ? 1.0 : -1.0
                    event(kCGSGesturePhaseEnded, epsilon * sign, 500 * latestDirection)
                    for _ in 1..<max(1, Int(abs(next))) {
                        event(kCGSGesturePhaseBegan, epsilon * sign)
                        event(kCGSGesturePhaseEnded, epsilon * sign, 500 * latestDirection)
                    }
                }
                active = false
            }
            return events
        }

        while next != position {
            latestDirection = next > position ? 1 : -1
            if !active {
                segmentOrigin = position.rounded()
                event(kCGSGesturePhaseBegan, epsilon * latestDirection); active = true
            }
            let limit: Double
            if position > segmentOrigin { limit = latestDirection > 0 ? segmentOrigin + 1 : segmentOrigin }
            else if position < segmentOrigin { limit = latestDirection < 0 ? segmentOrigin - 1 : segmentOrigin }
            else { limit = segmentOrigin + latestDirection }
            let reaches = latestDirection > 0 ? next >= limit : next <= limit
            position = reaches ? limit : next
            if reaches {
                if limit == segmentOrigin {
                    event(kCGSGesturePhaseChanged, epsilon * latestDirection)
                    event(kCGSGesturePhaseCancelled, epsilon * latestDirection, epsilon * latestDirection)
                } else {
                    event(kCGSGesturePhaseChanged, (limit - segmentOrigin) * boundary)
                    event(kCGSGesturePhaseEnded, (limit - segmentOrigin) * boundary, epsilon * latestDirection)
                }
                active = false
            } else {
                event(kCGSGesturePhaseChanged, (position - segmentOrigin) * boundary)
            }
        }
        return events
    }
}

private var continuousSwitch: LabContinuousSwitch?
private var continuousGeneration: UInt64 = 0

enum LabSlideReadiness { case ready, waiting, cancelled }

func labRetargetContinuousSwitch(_ direction: Int) -> Int? {
    kMissionControlAnimationQueue.sync {
        guard let session = continuousSwitch,
              CACurrentMediaTime() - session.started < 4 else { return nil }
        // Input during Dock preparation changes the target, not the clock.
        let target = session.motion.retarget(direction, at: session.armed ? CACurrentMediaTime() : session.started)
        if abs(target - session.motion.origin) > 1 { session.protocolState.enableDesktopSegments() }
        return target
    }
}

func labStopContinuousSwitch(cancellationDelivery: ((CGEvent) -> Void)? = nil) {
    kMissionControlAnimationQueue.sync {
        continuousSwitch?.finish(success: false, fault: false, cancellationDelivery: cancellationDelivery)
        continuousGeneration &+= 1
    }
}

func labBeginContinuousSwitch(direction: Int, spaces: Int, index: Int, overview: Bool,
                              beforeStart: (() -> (() -> LabSlideReadiness)?)? = nil,
                              completion: @escaping (Bool) -> Void) -> Bool {
    guard (2...32).contains(spaces), (0..<spaces).contains(index + direction),
          kMissionControlAnimationQueue.sync(execute: { continuousSwitch == nil && gMissionControlAnimation == nil }) else { return false }
    let profile = labCurrentNativeMotion()
    let screen = NSScreen.screens.first {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == profile.displayID
    }
    guard let screen, let display = profile.displayID,
          CGDisplayIsActive(display) != 0, CGDisplayIsAsleep(display) == 0 else { return false }
    let session = LabContinuousSwitch(profile: profile, count: spaces, index: index,
        direction: direction, overview: overview, completion: completion)
    guard session.prepareFallback() else { return false }
    let driver = LabFrameDriver(screen: screen, refreshHz: profile.refreshHz,
        queue: kMissionControlAnimationQueue) { [weak session] in session?.tick($0) }
    session.driver = driver
    // All construction checks passed; prepare native work area before any frame.
    let readiness = beforeStart?()
    if readiness == nil { session.arm() }
    kMissionControlAnimationQueue.sync { continuousSwitch = session }
    if let readiness {
        // The flight is owned immediately, but no gesture or display link starts
        // until native Dock hiding is acknowledged. Do not sleep in the key tap.
        let deadline = CACurrentMediaTime() + 0.35
        DispatchQueue.main.async { session.beginWhenReady(readiness, deadline: deadline) }
    } else {
        driver.start()
        session.watchdog()
    }
    return true
}

private final class LabContinuousSwitch {
    private let created = CACurrentMediaTime()
    private(set) var started = CACurrentMediaTime()
    var motion: LabContinuousMotion
    var protocolState: LabContinuousProtocol
    var driver: LabFrameDriver?
    private let sign: Double
    private let augmented = requiresEventAugmentation()
    private let activity = LabAnimationActivity()
    private let completion: (Bool) -> Void
    private let recording: ((CGEvent) -> Void)?
    private let generation: UInt64
    private var health: LabAnimationHealth
    private var metrics = LabFrameMetrics()
    private var fallback: CGEvent?
    private var ended = false
    private(set) var armed = false
    private var hasPosted = false
    private var firstFrameDelay: TimeInterval?

    init(profile: LabNativeMotion, count: Int, index: Int, direction: Int,
         overview: Bool, completion: @escaping (Bool) -> Void,
         recording: ((CGEvent) -> Void)? = nil) {
        motion = LabContinuousMotion(profile: profile,
            duration: labMatchNativePace ? profile.duration : labHorizontalDuration,
            origin: index, count: count, direction: direction, time: started)
        protocolState = LabContinuousProtocol(count: count, overview: overview)
        sign = controlledDockSwipeSign(motion: kGestureMotionHorizontal, direction: 1, augmented: augmented)
        health = LabAnimationHealth(started: started, refreshHz: profile.refreshHz)
        self.completion = completion
        self.recording = recording
        generation = kMissionControlAnimationQueue.sync {
            continuousGeneration &+= 1; return continuousGeneration
        }
    }

    private func prepare(_ spec: LabContinuousEvent) -> CGEvent? {
        let eventSign = spec.progress < 0 ? -1.0 : 1.0
        return prepareMissionControlDockEvent(phase: spec.phase, motion: kGestureMotionHorizontal,
            direction: 1, progressMagnitude: max(1.0 / 65536, abs(spec.progress)),
            velocityMagnitude: spec.velocity.map { $0 * eventSign }, augmented: augmented,
            resolvedSign: sign * eventSign, maximumProgress: 32)
    }

    func prepareFallback() -> Bool {
        fallback = prepare(LabContinuousEvent(phase: kCGSGesturePhaseCancelled,
            progress: 1.0 / 65536, velocity: 1.0 / 65536))
        return fallback != nil
    }

    // Construction and native Dock preparation are not animation progress.
    // Arm exactly once, before starting its driver. Pending retargets are folded
    // into this first trajectory; preparation must not consume motion progress.
    func arm(at time: TimeInterval = CACurrentMediaTime()) {
        precondition(!armed && !ended && time >= started)
        armed = true; started = time
        motion = LabContinuousMotion(profile: motion.profile, duration: motion.duration,
            origin: motion.origin, count: motion.count, direction: motion.target - motion.origin, time: time)
        health = LabAnimationHealth(started: time, refreshHz: motion.profile.refreshHz)
    }

    // Main-only, bounded and active only for a shown-Dock first switch. Stop,
    // native takeover and lifecycle changes invalidate the unpublished gesture.
    func beginWhenReady(_ readiness: @escaping () -> LabSlideReadiness, deadline: TimeInterval) {
        guard kMissionControlAnimationQueue.sync(execute: { !ended && !armed && continuousSwitch === self }) else { return }
        let state = CACurrentMediaTime() < deadline ? readiness() : .waiting
        let now = CACurrentMediaTime()
        kMissionControlAnimationQueue.sync {
            guard !ended, !armed, continuousSwitch === self else { return }
            switch state {
            case .ready where now <= deadline:
                arm(at: now)
                LabLog.shared.write("DESKTOP_SLIDE_DOCK_READY preparationMs=\((started - created) * 1000)")
                driver?.start(); watchdog()
            case .waiting where now < deadline:
                // Slipstream: poll at 240 Hz so the slide starts within ~4 ms of the
                // Dock starting to move (each poll only reads a cached probe result).
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 240) { [weak self] in
                    self?.beginWhenReady(readiness, deadline: deadline)
                }
            default:
                LabLog.shared.write("DESKTOP_SLIDE_PREPARATION_ABORT state=\(state) elapsedMs=\((now - created) * 1000); no gesture posted")
                finish(success: false, fault: state != .cancelled)
            }
        }
    }

    private func post(_ specs: [LabContinuousEvent]) -> Bool {
        let events = specs.compactMap { prepare($0) }
        guard events.count == specs.count else { return false }
        for event in events { hasPosted = true; deliver(event) }
        return true
    }

    private func deliver(_ event: CGEvent) {
        if let recording { recording(event) }
        else { event.post(tap: .cgSessionEventTap) }
    }

    func tick(_ time: TimeInterval) {
        guard !ended else { return }
        let start = CACurrentMediaTime()
        if firstFrameDelay == nil { firstFrameDelay = start - started }
        guard health.accept(time: start) else { finish(success: false, fault: true); return }
        let position = motion.sample(time)
        if time >= motion.deadline { finish(success: true, fault: false); return }
        guard post(protocolState.move(to: position)) else { finish(success: false, fault: true); return }
        metrics.record(time: start, work: CACurrentMediaTime() - start, hz: motion.profile.refreshHz)
    }

    func finish(success: Bool, fault: Bool, cancellationDelivery: ((CGEvent) -> Void)? = nil) {
        guard !ended else { return }
        ended = true; driver?.stop(); activity.end()
        let posted: Bool
        let lastPosition = protocolState.position
        var terminalEvents: [LabContinuousEvent] = []
        if success {
            terminalEvents = protocolState.move(to: Double(motion.target - motion.origin), final: true)
            posted = post(terminalEvents)
        }
        else { posted = false }
        if !posted, hasPosted, let fallback {
            if let cancellationDelivery { cancellationDelivery(fallback) }
            else { deliver(fallback) }
        }
        if continuousSwitch === self { continuousSwitch = nil }
        LabLog.shared.write("CONTINUOUS_FINISH delivery=\(recording == nil ? "live" : "recording") success=\(success && posted) originIndex=\(motion.origin) targetIndex=\(motion.target) lastPosition=\(lastPosition) terminalPhases=\(terminalEvents.map { $0.phase }) overview=\(protocolState.overview) segmentedDesktop=\(protocolState.segmentedDesktop) frames=\(metrics.frames) missed=\(metrics.missed) maxGapMs=\(metrics.maxGap * 1000) preparationMs=\((started - created) * 1000) firstFrameMs=\((firstFrameDelay ?? 0) * 1000) elapsed=\(CACurrentMediaTime() - started)")
        let reportFault = recording == nil && (fault || (success && !posted))
        let reason = armed ? "Continuous slide failed; native switching restored."
            : "Dock hide preparation expired; native switching restored."
        DispatchQueue.main.async { [completion, generation] in
            completion(success && posted)
            if reportFault, kMissionControlAnimationQueue.sync(execute: { continuousGeneration == generation }) {
                #if SLIPSTREAM_APP
                KeyboardSwitching.shared.recordTransientAnimationFault(reason)
                #else
                labStopForAnimationFault(reason)
                #endif
            }
        }
    }

    func watchdog() {
        kMissionControlAnimationQueue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, !self.ended else { return }
            let now = CACurrentMediaTime()
            if now > self.motion.deadline + 0.25 || now - self.started > 5 {
                self.finish(success: false, fault: true)
            } else { self.watchdog() }
        }
    }
}

// Explicit live diagnostic only: exercise the installed keyboard controller,
// one/two adjacent desktops and return, instead of running a competing producer.
// No settings are changed. Failed acknowledgement stops further input.
func labProbeShortcut(hops: Int = 1) {
    precondition((1...2).contains(hops))
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    NSApp.finishLaunching()
    guard AXIsProcessTrusted(), let screen = NSScreen.screens.first,
          currentDockOverviewState() == .desktop,
          let pointer = CGEvent(source: nil)?.location,
          NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.haija.Slipstream").contains(where: {
              $0.processIdentifier != getpid() && $0.bundleURL?.path == "/Applications/Slipstream.app"
          }) else { print("SHORTCUT_UNAVAILABLE permission/display/overview/installed app"); return }
    let top = screen.frame.maxY
    let center = CGPoint(x: screen.frame.midX, y: top - screen.frame.midY)
    func pointerUnchanged() -> Bool {
        guard let now = CGEvent(source: nil)?.location else { return false }
        return abs(now.x - center.x) <= 2 && abs(now.y - center.y) <= 2
    }
    CGWarpMouseCursorPosition(center)
    defer { if pointerUnchanged() { CGWarpMouseCursorPosition(pointer) } }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    guard let display = displayUUIDUnderCursor(),
          let state = labKeyboardDisplayState(displayUUID: display, nativeCompletion: true),
          state.animating == false, let index = state.spaces.firstIndex(of: state.observed) else {
        print("SHORTCUT_UNAVAILABLE desktop not idle"); return
    }
    let users = Set(getUserDesktops())
    guard users.contains(state.observed), let direction = [1, -1].first(where: {
        direction in (1...hops).allSatisfy {
            state.spaces.indices.contains(index + $0 * direction) && users.contains(state.spaces[index + $0 * direction])
        }
    }) else { print("SHORTCUT_UNAVAILABLE insufficient adjacent ordinary desktops"); return }
    let original = state.observed
    let target = state.spaces[index + hops * direction]
    print("SHORTCUT_READY original=\(original) target=\(target) display=\(display); \(hops) Control+Arrow presses and return")
    fflush(stdout)
    for (origin, delta, expected) in [(index, direction, target), (index + hops * direction, -direction, original)] {
        guard let before = labKeyboardDisplayState(displayUUID: display, nativeCompletion: true),
              before.observed == state.spaces[origin], before.spaces == state.spaces,
              before.animating == false, displayUUIDUnderCursor() == display, pointerUnchanged(),
              !(0...4).contains(where: { CGEventSource.buttonState(.combinedSessionState, button: CGMouseButton(rawValue: UInt32($0))!) }) else {
            print("SHORTCUT_ABORT desktop/display changed before posting"); return
        }
        let key: CGKeyCode = delta > 0 ? 124 : 123
        let start = CACurrentMediaTime()
        for stroke in 0..<hops {
            guard pointerUnchanged() else { print("SHORTCUT_ABORT pointer moved; no further input"); return }
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else { return }
            down.flags = .maskControl
            up.flags = CGEventSource.flagsState(.hidSystemState)
            down.post(tap: .cgSessionEventTap)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015))
            up.post(tap: .cgSessionEventTap)
            if stroke + 1 < hops { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08)) }
        }
        var acknowledged = false
        let deadline = CACurrentMediaTime() + 5
        while CACurrentMediaTime() < deadline {
            guard pointerUnchanged() else { print("SHORTCUT_ABORT pointer moved; no further input or pointer restoration"); return }
            if let current = labKeyboardDisplayState(displayUUID: display, nativeCompletion: true),
               current.observed == expected, current.animating == false {
                acknowledged = true; break
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        print("SHORTCUT_RESULT expected=\(expected) acknowledged=\(acknowledged) totalMs=\((CACurrentMediaTime() - start) * 1000); verify installed app log for interception")
        fflush(stdout)
        guard acknowledged else { print("SHORTCUT_ABORT no retry or fallback input posted"); return }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
    }
    print("SHORTCUT_RETURNED original=\(original)")
}

// Exercise the actual display driver, serialization and every cleanup path
// with a recording sink. This function never creates an input tap or posts.
func labReplayContinuousOffline() {
    let screen = NSScreen.screens.first {
        let id = ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        return CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0
    }
    let profile = LabNativeMotion(refreshHz: Double(screen?.maximumFramesPerSecond ?? 120))
    let savedPace = labMatchNativePace, savedDuration = labHorizontalDuration
    defer { labMatchNativePace = savedPace; labHorizontalDuration = savedDuration }
    for scenario in 0..<16 {
        labMatchNativePace = scenario < 10 ? savedPace : false
        labHorizontalDuration = scenario >= 14 ? 0.4 : (scenario < 10 ? savedDuration : (scenario < 12 ? 0 : 0.1))
        var done = false, success = false
        var proxyCancellations = 0
        let lock = NSLock()
        var phases: [Int64] = [], progress: [Double] = []
        let session = LabContinuousSwitch(profile: profile, count: 7, index: 3,
            direction: 1, overview: scenario < 15 && scenario % 2 == 1,
            completion: { success = $0; done = true }, recording: { event in
                lock.lock(); defer { lock.unlock() }
                phases.append(event.getIntegerValueField(kCGEventGesturePhase))
                progress.append(event.getDoubleValueField(kCGEventGestureSwipeProgress))
            })
        precondition(session.prepareFallback())
        let driver = LabFrameDriver(screen: screen, refreshHz: profile.refreshHz,
            queue: kMissionControlAnimationQueue) { [weak session] in session?.tick($0) }
        session.driver = driver
        if scenario != 15 { session.arm() }
        kMissionControlAnimationQueue.sync { continuousSwitch = session }
        if scenario == 15 {
            let preparation = CACurrentMediaTime()
            session.beginWhenReady({ CACurrentMediaTime() - preparation >= 0.06 ? .ready : .waiting },
                                   deadline: preparation + 0.35)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                lock.lock(); defer { lock.unlock() }
                precondition(phases.isEmpty && !session.armed)
            }
        } else { driver.start(); session.watchdog() }
        let retargets = scenario == 15 ? [(0.02, 1), (0.04, -1), (0.05, 1)]
            : (scenario < 10 ? [(0.06, 1), (0.11, scenario < 2 ? 1 : -1),
                (0.16, scenario < 2 ? 1 : -1), (0.20, scenario < 4 ? 1 : -1)] : [])
        for (delay, direction) in retargets {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { _ = labRetargetContinuousSwitch(direction) }
        }
        if scenario == 6 || scenario == 7 {
            kMissionControlAnimationQueue.asyncAfter(deadline: .now() + 0.25) { Thread.sleep(forTimeInterval: 0.18) }
        } else if scenario == 8 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { labStopContinuousSwitch() }
        } else if scenario == 9 {
            kMissionControlAnimationQueue.asyncAfter(deadline: .now() + 0.25) { session.driver?.stop() }
        } else if scenario == 14 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                var terminal: CGEvent?
                labStopContinuousSwitch(cancellationDelivery: { terminal = $0 })
                // Record the proxy-bound terminal before a simulated native Began.
                precondition(terminal?.getIntegerValueField(kCGEventGesturePhase) == kCGSGesturePhaseCancelled)
                lock.lock()
                proxyCancellations += 1
                phases.append(terminal!.getIntegerValueField(kCGEventGesturePhase))
                progress.append(terminal!.getDoubleValueField(kCGEventGestureSwipeProgress))
                lock.unlock()
                labStopContinuousSwitch(cancellationDelivery: { _ in preconditionFailure("Duplicate cancellation") })
            }
        }
        let deadline = Date(timeIntervalSinceNow: 2)
        while !done && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        precondition(done && success == (scenario < 6 || (10..<14).contains(scenario) || scenario == 15))
        precondition(proxyCancellations == (scenario == 14 ? 1 : 0))
        lock.lock(); let count = phases.count, captured = phases, values = progress; lock.unlock()
        precondition(count >= (scenario >= 10 ? 3 : 9) && captured.first == kCGSGesturePhaseBegan)
        precondition(captured.last == kCGSGesturePhaseEnded || captured.last == kCGSGesturePhaseCancelled)
        precondition(values.allSatisfy { $0.isFinite && abs($0) <= 7 })
        if scenario < 6 || (10..<14).contains(scenario) || scenario == 15 {
            var active = false
            for phase in captured {
                if phase == kCGSGesturePhaseBegan { precondition(!active); active = true }
                else { precondition(active) }
                if phase == kCGSGesturePhaseEnded || phase == kCGSGesturePhaseCancelled { active = false }
            }
            precondition(!active)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        lock.lock(); precondition(count == phases.count); lock.unlock()
        precondition(kMissionControlAnimationQueue.sync { continuousSwitch == nil })
        print("CONTINUOUS_REPLAY_CASE \(scenario) success=\(success) samples=\(count) cleaned=true")
    }
    print("CONTINUOUS_REPLAY_PASS 6 multi-target paths, 4 safety faults, 4 instant/100ms desktop/overview cases, 1 native takeover, 1 deferred start with pending retargets; no input posted")
}

func testContinuousSwitching() {
    let savedPace = labMatchNativePace, savedDuration = labHorizontalDuration
    labMatchNativePace = false; labHorizontalDuration = 0.4
    for delay in [0.0, 0.008, 0.02, 0.08, 0.2] {
        let session = LabContinuousSwitch(profile: LabNativeMotion(refreshHz: 120),
            count: 5, index: 2, direction: 1, overview: false, completion: { _ in }, recording: { _ in })
        let ready = session.started + delay
        session.arm(at: ready)
        precondition(session.motion.sample(ready) == 0)
        precondition(abs(session.motion.deadline - ready - 0.4) < 1e-8)
        let first = session.motion.sample(ready + 1.0 / 120)
        let expected = session.motion.profile.progress(at: (1.0 / 120) / 0.4 * session.motion.profile.duration)
        precondition(abs(first - expected) < 1e-8)
        precondition(session.motion.sample(ready + 0.401) == 1)
    }
    // Hold without posting, accept rapid intent, then arm a full-length curve.
    // A cancelled/expired/stale preparation must not emit even Cancelled.
    for outcome in [LabSlideReadiness.ready, .cancelled, .waiting] {
        var phases: [Int64] = []
        let session = LabContinuousSwitch(profile: LabNativeMotion(refreshHz: 120),
            count: 7, index: 3, direction: 1, overview: false, completion: { _ in },
            recording: { phases.append($0.getIntegerValueField(kCGEventGesturePhase)) })
        precondition(session.prepareFallback())
        kMissionControlAnimationQueue.sync { continuousSwitch = session }
        session.beginWhenReady({ .waiting }, deadline: CACurrentMediaTime() + 1)
        precondition(!session.armed && phases.isEmpty)
        precondition(labRetargetContinuousSwitch(1) == 5)
        precondition(labRetargetContinuousSwitch(-1) == 4)
        precondition(labRetargetContinuousSwitch(1) == 5)
        precondition(session.protocolState.segmentedDesktop && phases.isEmpty)
        let pendingTarget = session.motion.target
        let deadline = CACurrentMediaTime() + (outcome == .waiting ? -1 : 1)
        session.beginWhenReady({
            precondition(outcome != .waiting) // expired wait must not query AX
            return outcome
        }, deadline: deadline)
        if outcome == .ready {
            precondition(session.armed && session.motion.target == pendingTarget)
            precondition(session.motion.sample(session.started) == 0)
            precondition(abs(session.motion.deadline - session.started - 0.4) < 1e-8)
            session.beginWhenReady({ preconditionFailure("Duplicate preparation queried") }, deadline: deadline)
        } else {
            precondition(!session.armed)
        }
        labStopContinuousSwitch()
        session.beginWhenReady({ preconditionFailure("Stale preparation queried") }, deadline: deadline)
        precondition(phases.isEmpty && kMissionControlAnimationQueue.sync { continuousSwitch == nil })
    }
    print("DOCK_HIDE_READINESS_PASS pending retarget/reversal preserved, full curve after readiness, deadline/cancellation/stale callback emits no gesture; no input posted")
    labMatchNativePace = savedPace; labHorizontalDuration = savedDuration
    print("CONTINUOUS_START_PASS setup delays do not consume motion; unchanged curve and duration; no input posted")
    for duration in [0.0, 0.1, 0.2, 0.3, 0.4, 0.45, 0.5, 0.6] {
        for direction in [-1, 1] {
            var motion = LabContinuousMotion(profile: LabNativeMotion(refreshHz: 120),
                duration: duration, origin: 2, count: 5, direction: direction, time: 0)
            for step in 0...100 {
                let value = motion.sample(Double(step) / 100 * duration)
                precondition(value.isFinite && abs(value) <= 1)
            }
            precondition(motion.sample(duration) == Double(direction))
        }
    }
    for hz in [60.0, 120, 144, 240] {
        let profile = LabNativeMotion(refreshHz: hz)
        var motion = LabContinuousMotion(profile: profile, duration: profile.duration,
            origin: 2, count: 5, direction: 1, time: 0)
        for frame in 0...10 {
            let time = Double(frame) / 240
            precondition(abs(motion.sample(time) - profile.progress(at: time)) < 1e-12)
        }
        let before = motion.sample(0.05)
        precondition(motion.retarget(1, at: 0.05) == 4)
        precondition(motion.sample(0.05) == before)
        precondition(motion.retarget(1, at: 0.05) == 4) // boundary, not queued
        for step in 51...90 { _ = motion.sample(Double(step) / 1000) }
        precondition(motion.retarget(-1, at: 0.09) == 3)
        precondition(motion.retarget(-1, at: 0.10) == 2)
        precondition(motion.retarget(-1, at: 0.11) == 1)
        for frame in 0...1000 {
            let value = motion.sample(0.11 + Double(frame) / 1000)
            precondition(value.isFinite && value >= -2.00001 && value <= 2.00001)
        }
        precondition(motion.sample(2) == -1)
    }
    for overview in [false, true] {
        for target in [-3, -2, -1, 0, 1, 2, 3] {
            var protocolState = LabContinuousProtocol(count: 7, overview: overview)
            var events = protocolState.move(to: 0.4)
            for step in 1...200 {
                events += protocolState.move(to: 0.4 + (Double(target) - 0.4) * Double(step) / 200)
            }
            events += protocolState.move(to: Double(target), final: true)
            precondition(events.first?.phase == kCGSGesturePhaseBegan)
            precondition(events.last?.phase == kCGSGesturePhaseEnded || events.last?.phase == kCGSGesturePhaseCancelled)
            var active = false
            for event in events {
                precondition(event.progress.isFinite && abs(event.progress) <= 7)
                if event.phase == kCGSGesturePhaseBegan { precondition(!active); active = true }
                else { precondition(active) }
                if event.phase == kCGSGesturePhaseEnded || event.phase == kCGSGesturePhaseCancelled { active = false }
            }
            precondition(!active)
        }
    }
    print("CONTINUOUS_SWITCH_PASS native single curve, immediate retarget, reversals, bounds, balanced desktop/overview protocol")

    for count in 3...32 {
        for direction in [-1.0, 1.0] {
            for enableAt in [0.0, 0.25, 0.9, 0.99999] {
                var state = LabContinuousProtocol(count: count, overview: false)
                var events = state.move(to: enableAt * direction)
                state.enableDesktopSegments()
                let target = Double(count - 1) * direction
                for step in 1...240 {
                    events += state.move(to: direction * enableAt + (target - direction * enableAt) * Double(step) / 241)
                }
                let terminal = state.move(to: target, final: true)
                events += terminal
                precondition(terminal.filter { $0.phase == kCGSGesturePhaseEnded }.count == 1)
                precondition(events.filter { $0.phase == kCGSGesturePhaseEnded }.count == count - 1)
                var began = false, changed = false
                for event in events {
                    switch event.phase {
                    case kCGSGesturePhaseBegan:
                        precondition(!began); began = true; changed = false
                    case kCGSGesturePhaseChanged:
                        precondition(began); changed = true
                    case kCGSGesturePhaseEnded:
                        precondition(began && changed && abs(event.progress) == state.boundary)
                        precondition(abs(event.velocity!) < 0.001)
                        began = false
                    default: preconditionFailure("Unexpected boundary phase")
                    }
                }
                precondition(!began)
            }
            var reversal = LabContinuousProtocol(count: count, overview: false)
            _ = reversal.move(to: 0.4 * direction)
            reversal.enableDesktopSegments()
            _ = reversal.move(to: 1.4 * direction)
            let returning = reversal.move(to: -direction, final: true)
            precondition(returning.filter { $0.phase == kCGSGesturePhaseEnded }.count == 2)
            precondition(returning.last?.phase == kCGSGesturePhaseEnded && reversal.position == -direction)
        }
    }
    print("DESKTOP_BOUNDARY_COMMIT_PASS 240 multi-hop streams, 60 reversals; complete Began/Changed/Ended per crossed boundary, one final commit and no terminal burst; no input posted")
}
