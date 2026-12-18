import AppKit
import QuartzCore

// Scoped to a single slide; never disable App Nap globally or prevent sleep.
final class LabAnimationActivity {
    // This is interactive scrolling, not background/export work. Keep the
    // scheduling hint finite and explicitly allow system sleep throughout.
    static let options: ProcessInfo.ActivityOptions = .userInteractive.subtracting(.idleSystemSleepDisabled)
    private var token: NSObjectProtocol? = ProcessInfo.processInfo.beginActivity(
        options: options, reason: "Slipstream interactive desktop transition")
    var isActive: Bool { token != nil }
    func end() {
        if let token { ProcessInfo.processInfo.endActivity(token); self.token = nil }
    }
    deinit { end() }
}

struct LabAnimationHealth {
    private var previous: TimeInterval
    let maximumGap: TimeInterval
    init(started: TimeInterval, refreshHz: Double) {
        previous = started
        maximumGap = max(0.1, 4 / refreshHz)
    }
    mutating func accept(time: TimeInterval) -> Bool {
        guard time.isFinite, time >= previous, time - previous <= maximumGap else { return false }
        previous = time; return true
    }
}

// Only one frame may wait on the animation queue. Never replay stale vsyncs
// after a stall; sample current elapsed time instead.
final class LabFrameGate {
    private let lock = NSLock()
    private var pending = false
    private var cancelled = false
    func reserve() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled, !pending else { return false }
        pending = true
        return true
    }
    func release() { lock.lock(); pending = false; lock.unlock() }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return !cancelled }
}

private enum LabDisplayThread {
    // AppKit/AX work on the main thread must not delay display callbacks.
    // The run loop sleeps when there is no animation, with no polling timer.
    static let thread: Thread = {
        let thread = Thread {
            RunLoop.current.add(Port(), forMode: .default)
            CFRunLoopRun()
        }
        thread.name = "Slipstream Spaces Display"
        thread.qualityOfService = .userInteractive
        thread.start()
        return thread
    }()
}

final class LabFrameDriver: NSObject {
    // Start the sleeping run-loop thread at feature enable, not on first input.
    // No display link or polling runs until a real animation starts.
    static func prepareThread() { _ = LabDisplayThread.thread }
    private let gate = LabFrameGate()
    private let queue: DispatchQueue
    private let tick: (TimeInterval) -> Void
    private var link: CADisplayLink?
    private var timer: DispatchSourceTimer?
    let mode: String

    // Create the NSScreen link on main; install/invalidate it only on its own
    // run loop. The timer path serves legacy callers without a display binding.
    init(screen: NSScreen?, refreshHz: Double, queue: DispatchQueue,
         tick: @escaping (TimeInterval) -> Void) {
        self.queue = queue; self.tick = tick
        mode = screen == nil ? "timer" : "display-link"
        super.init()
        if let screen {
            let link = screen.displayLink(target: self, selector: #selector(frame(_:)))
            let hz = Float(min(360, max(30, refreshHz)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
            self.link = link
        } else {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.schedule(deadline: .now(), repeating: 1 / max(30, refreshHz), leeway: .microseconds(100))
            timer.setEventHandler { [weak self] in self?.enqueue(CACurrentMediaTime()) }
            self.timer = timer
        }
    }

    func start() {
        if let timer { timer.resume() }
        else { perform(#selector(install), on: LabDisplayThread.thread, with: nil, waitUntilDone: false) }
    }

    func stop() {
        gate.cancel()
        timer?.cancel()
        if timer == nil { perform(#selector(invalidate), on: LabDisplayThread.thread, with: nil, waitUntilDone: false) }
    }

    @objc private func install() {
        if gate.isActive { link?.add(to: .current, forMode: .default) }
        else { invalidate() }
    }
    @objc private func invalidate() { link?.invalidate(); link = nil }
    @objc private func frame(_ sender: CADisplayLink) { enqueue(sender.targetTimestamp) }

    private func enqueue(_ target: TimeInterval) {
        guard gate.reserve() else { return }
        queue.async { [self] in
            defer { gate.release() }
            guard gate.isActive else { return }
            autoreleasepool { tick(max(target, CACurrentMediaTime())) }
        }
    }
}

struct LabFrameMetrics {
    var frames = 0
    var missed = 0
    var maxGap = 0.0
    var maxWork = 0.0
    private var previous: TimeInterval?
    mutating func record(time: TimeInterval, work: TimeInterval, hz: Double) {
        if let previous {
            let gap = max(0, time - previous)
            maxGap = max(maxGap, gap)
            missed += max(0, Int((gap * hz).rounded()) - 1)
        }
        previous = time; frames += 1; maxWork = max(maxWork, work)
    }
}

struct LabAnimationTimeline {
    let started: TimeInterval
    let duration: TimeInterval
    private(set) var progress = 0.0
    private var sampledTime: TimeInterval
    private var boost: (time: TimeInterval, progress: Double, rate: Double)?
    private let ramp = 0.04

    init(started: TimeInterval, duration: TimeInterval) {
        self.started = started; self.duration = duration; sampledTime = started
    }

    // Retiming is continuous in position, velocity and acceleration. A repeat
    // speeds up the existing stream; it never posts an early endpoint or Began.
    @discardableResult mutating func expedite(at time: TimeInterval) -> Bool {
        guard time.isFinite, boost == nil else { return false }
        let origin = sample(time)
        let remaining = (1 - origin) * duration
        guard remaining > 0.12 else { return false }
        let rate = (remaining - ramp / 2) / (0.12 - ramp / 2)
        boost = (sampledTime, origin, rate)
        return true
    }

    mutating func sample(_ target: TimeInterval) -> Double {
        // A changed refresh prediction must not move the desktop backwards.
        guard target.isFinite else { return progress }
        sampledTime = max(sampledTime, target)
        let value: Double
        if let boost {
            let elapsed = max(0, sampledTime - boost.time)
            let virtualTime: Double
            if elapsed < ramp {
                let u = elapsed / ramp
                // Integral of smoothstep speed: no instantaneous speed jump.
                virtualTime = elapsed + (boost.rate - 1) * ramp * (u * u * u - 0.5 * u * u * u * u)
            } else {
                virtualTime = boost.rate * elapsed - (boost.rate - 1) * ramp / 2
            }
            value = boost.progress + virtualTime / duration
        } else {
            value = (sampledTime - started) / duration
        }
        progress = min(1, max(progress, value))
        return progress
    }
}

func testDisplayPacing() {
    precondition(LabAnimationActivity.options.contains(.latencyCritical))
    precondition(!LabAnimationActivity.options.contains(.idleSystemSleepDisabled))
    precondition(!LabAnimationActivity.options.contains(.idleDisplaySleepDisabled))
    let activity = LabAnimationActivity()
    precondition(activity.isActive)
    activity.end(); activity.end()
    precondition(!activity.isActive)
    print("INTERACTIVE_ACTIVITY_PASS interactive scheduling, no idle/display sleep prevention, idempotent release")
    let gate = LabFrameGate()
    precondition(gate.reserve() && !gate.reserve())
    gate.release(); precondition(gate.reserve())
    gate.cancel(); gate.release()
    precondition(!gate.reserve() && !gate.isActive)
    var metrics = LabFrameMetrics()
    for time in [0.0, 1.0 / 120, 2.0 / 120, 5.0 / 120] {
        metrics.record(time: time, work: 0.0002, hz: 120)
    }
    precondition(metrics.frames == 4 && metrics.missed == 2)
    precondition(abs(metrics.maxGap - 0.025) < 1e-9)
    var timeline = LabAnimationTimeline(started: 10, duration: 0.5)
    precondition(timeline.sample(9) == 0)
    precondition(timeline.sample(10.25) == 0.5)
    precondition(timeline.sample(10.2) == 0.5 && timeline.sample(.nan) == 0.5)
    precondition(timeline.sample(11) == 1 && timeline.sample(10.4) == 1)
    for duration in [0.15, 0.30, 0.4967552290943763, 0.6] {
        for fraction in [0.01, 0.25, 0.5, 0.85, 0.99] {
            let press = duration * fraction
            var accelerated = LabAnimationTimeline(started: 0, duration: duration)
            let before = accelerated.sample(press)
            accelerated.expedite(at: press)
            precondition(abs(accelerated.sample(press) - before) < 1e-12)
            var repeated = accelerated
            precondition(!repeated.expedite(at: press + 0.001))
            let h = 1e-6
            let slope = (accelerated.sample(press + h) - before) / h
            precondition(abs(slope - 1 / duration) < 0.001)
            var previous = before
            for step in 1...1000 {
                let progress = accelerated.sample(press + 0.12 * Double(step) / 1000)
                precondition(progress >= previous && progress <= 1)
                previous = progress
            }
            precondition(accelerated.sample(press + 0.120001) == 1)
        }
    }
    print("RAPID_RETIMING_PASS continuous onset, monotonic progress, 120ms bounded finish")
    var health = LabAnimationHealth(started: 0, refreshHz: 120)
    precondition(health.accept(time: 1 / 120) && health.accept(time: 2 / 120))
    precondition(!health.accept(time: 0.5) && !health.accept(time: .nan))
    print("DISPLAY_PACING_PASS coalesced frames, cancellation, missed-frame accounting")
}

// Live, non-posting timing test: no keyboard tap, Dock events, or preferences.
func labProbeDisplayPacing() {
    _ = NSApplication.shared
    NSApp.finishLaunching()
    let queue = DispatchQueue(label: "Slipstream.pacing-probe", qos: .userInteractive)
    let screens = NSScreen.screens
    var tested = 0
    for screen in screens {
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        guard CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0 else {
            print("PACING_PROBE skipped inactive/asleep screen=\(screen.localizedName)")
            continue
        }
        tested += 1
        let hz = Double(screen.maximumFramesPerSecond)
        var metrics = LabFrameMetrics()
        let started = CACurrentMediaTime()
        var firstDelay = 0.0
        var constructionFailed = false
        let driver = LabFrameDriver(screen: screen, refreshHz: hz, queue: queue) { _ in
            let now = CACurrentMediaTime()
            if metrics.frames == 0 { firstDelay = now - started }
            if !labBuildProbeFrame() { constructionFailed = true }
            metrics.record(time: now, work: CACurrentMediaTime() - now, hz: hz)
        }
        driver.start()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
        let beforeStall = queue.sync { metrics.frames }
        Thread.sleep(forTimeInterval: 0.5)
        let duringStall = queue.sync { metrics.frames - beforeStall }
        driver.stop()
        let result = queue.sync { metrics }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let stopped = queue.sync { metrics.frames == result.frames }
        print("PACING_PROBE screen=\(screen.localizedName) hz=\(hz) frames=\(result.frames) missed=\(result.missed) maxGapMs=\(result.maxGap * 1000) maxWorkMs=\(result.maxWork * 1000) firstDelayMs=\(firstDelay * 1000) framesDuringMainStall=\(duringStall) stopped=\(stopped)")
        fflush(stdout)
        if result.frames < 20 || duringStall < 5 || !stopped || constructionFailed { exit(1) }
    }
    if tested == 0 { print("PACING_PROBE_UNAVAILABLE wake/unlock the Mac and retry"); exit(2) }
}
