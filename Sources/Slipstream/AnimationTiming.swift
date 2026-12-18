import AppKit

// Main-thread setting, sampled once when a horizontal transition is created.
var labHorizontalDuration: TimeInterval = 0.30
var labMatchNativePace = true
var labUseNativeAnimation = false

// Independent numerical model of the recurrence documented in
// SpaceSwitchSpeed/docs/REVERSE-ENGINEERING.md; no Dock patching or linked code.
struct LabNativeMotion {
    struct Sample { let position: Double; let velocity: Double }
    let refreshHz: Double
    let displayID: CGDirectDisplayID?
    let samples: [Sample]
    let tailDuration: TimeInterval
    var joinTime: TimeInterval { Double(samples.count - 1) / refreshHz }
    var duration: TimeInterval { joinTime + tailDuration }

    init(refreshHz: Double, displayID: CGDirectDisplayID? = nil) {
        let hz = refreshHz.isFinite && (30...360).contains(refreshHz) ? refreshHz : 60
        self.refreshHz = hz
        self.displayID = displayID
        var points = [Sample(position: 0, velocity: 0)]
        var x = 0.0, v = 0.0
        // Preserve the documented trajectory through 90% of travel. A monotone
        // Quintic tail replaces the remaining spring, matching entry velocity
        // and acceleration and ending with both zero. Duration stays unchanged.
        for _ in 0..<Int(hz * 2) {
            v = 0.695 * v + 2 * (1 - x)
            x += v / hz
            points.append(Sample(position: x, velocity: v))
            if x >= 0.90 { break }
        }
        samples = points
        tailDuration = 1.5 * (1 - x) / v
    }

    func progress(at seconds: TimeInterval) -> Double {
        guard seconds.isFinite else { return seconds == .infinity ? 1 : 0 }
        if seconds <= 0 { return 0 }
        if seconds >= duration { return 1 }
        if seconds >= joinTime {
            let last = samples[samples.count - 1]
            let previous = samples[samples.count - 2]
            let dt = 1 / refreshHz
            // Second derivative at the end of the preceding Hermite segment.
            let acceleration = 6 * (previous.position - last.position) / (dt * dt)
                + (2 * previous.velocity + 4 * last.velocity) / dt
            let u = (seconds - joinTime) / tailDuration
            let c0 = last.position, c1 = last.velocity * tailDuration
            let c2 = 0.5 * acceleration * tailDuration * tailDuration
            let d = 1 - c0 - c1 - c2, e = -c1 - 2 * c2, f = -2 * c2
            let c3 = 10 * d - 4 * e + 0.5 * f
            let c4 = -15 * d + 7 * e - f
            let c5 = 6 * d - 3 * e + 0.5 * f
            return c0 + u * (c1 + u * (c2 + u * (c3 + u * (c4 + u * c5))))
        }
        let index = min(samples.count - 2, Int(seconds * refreshHz))
        return Self.interpolate(from: samples[index], to: samples[index + 1],
                                elapsed: seconds - Double(index) / refreshHz, duration: 1 / refreshHz)
    }

    private static func interpolate(from a: Sample, to b: Sample,
                                    elapsed: Double, duration: Double) -> Double {
        let u = min(1, max(0, elapsed / duration))
        let u2 = u * u, u3 = u2 * u
        return (2 * u3 - 3 * u2 + 1) * a.position + (u3 - 2 * u2 + u) * duration * a.velocity
            + (-2 * u3 + 3 * u2) * b.position + (u3 - u2) * duration * b.velocity
    }
}

// Resolve once on the main thread, not from animation ticks. A variable-rate
// display may report zero; maximumFramesPerSecond is an estimate in that case.
func labCurrentNativeMotion() -> LabNativeMotion {
    let point = NSEvent.mouseLocation
    let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
    let id = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    let reported = id.flatMap { CGDisplayCopyDisplayMode($0)?.refreshRate } ?? 0
    let hz = reported > 0 ? reported : Double(screen?.maximumFramesPerSecond ?? 60)
    let motion = LabNativeMotion(refreshHz: hz, displayID: id)
    LabLog.shared.write("MOTION_PROFILE native-derived hz=\(motion.refreshHz) estimatedHz=\(reported <= 0) seconds=\(labMatchNativePace ? motion.duration : labHorizontalDuration)")
    return motion
}

// Protocols follow FasterSwiper's SpaceState and continuous/segmented switch
// operations (revision and Apache-2.0 notices in Vendor/FasterSwiper).
struct LabHorizontalSlide {
    enum Context: CaseIterable { case desktop, overview }
    let spaceCount: Int
    let travel: Double
    let terminalTravel: Double
    let endProgress: Double
    let endVelocity: Double

    init?(spaceCount: Int, context: Context = .desktop) {
        guard spaceCount >= 2 else { return nil }
        self.spaceCount = spaceCount
        // Stop just before the boundary; Ended commits it once, not twice.
        let boundary = Double(spaceCount) / Double(spaceCount - 1)
        travel = boundary * (1 - 20.0 / 1_000_000)
        let epsilon = 1.0 / 65536.0
        switch context {
        case .desktop:
            terminalTravel = travel
            endProgress = epsilon
            endVelocity = 500
        case .overview:
            // Mission Control commits a segment at its exact boundary, without
            // the high-velocity release used to exit a desktop gesture.
            terminalTravel = boundary
            endProgress = boundary
            endVelocity = epsilon
        }
    }
}

func labClampedDuration(milliseconds: Double) -> TimeInterval {
    guard milliseconds.isFinite else { return 0.30 }
    return min(600, max(0, (milliseconds / 50).rounded() * 50)) / 1000
}

func labHorizontalProgress(_ fraction: Double) -> Double {
    let t = min(1, max(0, fraction))
    // Symmetric smoothstep: visible travel throughout the animation, with
    // zero slope at both ends instead of a front-loaded cubic ease-out.
    return t * t * (3 - 2 * t)
}

func testAnimationTiming() {
    for hz in [30.0, 60, 90, 120, 144, 165, 240, 360] {
        let motion = LabNativeMotion(refreshHz: hz)
        precondition(motion.duration > motion.joinTime && motion.duration < 1)
        precondition(motion.progress(at: -1) == 0 && motion.progress(at: motion.duration) == 1)
        var x = 0.0, v = 0.0
        for index in 1..<motion.samples.count {
            v = 0.695 * v + 2 * (1 - x); x += v / hz
            precondition(abs(motion.progress(at: Double(index) / hz) - x) < 1e-12)
        }
        var previous = 0.0
        for index in 0...10000 {
            let value = motion.progress(at: Double(index) / 10000 * motion.duration)
            precondition(value.isFinite && value >= previous - 1e-12 && value <= 1)
            previous = value
        }
        let h = 1e-6, join = motion.joinTime
        let leftSpeed = (motion.progress(at: join) - motion.progress(at: join - h)) / h
        let rightSpeed = (motion.progress(at: join + h) - motion.progress(at: join)) / h
        precondition(abs(leftSpeed - rightSpeed) < 0.001)
        precondition(abs((1 - motion.progress(at: motion.duration - h)) / h) < 0.001)
        let aLeft = (motion.progress(at: join) - 2 * motion.progress(at: join - h)
            + motion.progress(at: join - 2 * h)) / (h * h)
        let aRight = (motion.progress(at: join + 2 * h) - 2 * motion.progress(at: join + h)
            + motion.progress(at: join)) / (h * h)
        precondition(abs(aLeft - aRight) < 0.1)
        let end = motion.duration
        let aEnd = (1 - 2 * motion.progress(at: end - h) + motion.progress(at: end - 2 * h)) / (h * h)
        precondition(abs(aEnd) < 0.1)
        print("NATIVE_MOTION_PASS hz=\(hz) duration=\(motion.duration)")
    }
    for hz in [Double.nan, .infinity, 0, -1, 1000] {
        precondition(LabNativeMotion(refreshHz: hz).refreshHz == 60)
    }
    for context in LabHorizontalSlide.Context.allCases {
        precondition(LabHorizontalSlide(spaceCount: 0, context: context) == nil)
        precondition(LabHorizontalSlide(spaceCount: 1, context: context) == nil)
    }
    for count in 2...100 {
        let slide = LabHorizontalSlide(spaceCount: count)!
        let boundary = Double(count) / Double(count - 1)
        precondition(slide.travel > 1 && slide.travel < boundary)
        precondition(boundary - slide.travel < 0.00005)
        precondition(slide.endProgress == 1.0 / 65536.0 && slide.endVelocity == 500)
        precondition(slide.terminalTravel == slide.travel)
        let overview = LabHorizontalSlide(spaceCount: count, context: .overview)!
        precondition(overview.travel == slide.travel)
        precondition(overview.terminalTravel == boundary && overview.endProgress == boundary)
        precondition(overview.endVelocity == 1.0 / 65536.0)
    }
    precondition(labClampedDuration(milliseconds: .nan) == 0.30)
    precondition(labClampedDuration(milliseconds: 0) == 0)
    precondition(labClampedDuration(milliseconds: 100) == 0.1)
    precondition(labClampedDuration(milliseconds: 900) == 0.60)
    precondition(labClampedDuration(milliseconds: 349) == 0.35)
    let ticks = stride(from: 150.0, through: 600.0, by: 50).map { $0 }
    precondition(ticks.count == 10)
    for value in ticks { precondition(labClampedDuration(milliseconds: value) == value / 1000) }
    precondition(labHorizontalProgress(0) == 0 && labHorizontalProgress(1) == 1)
    precondition(labHorizontalProgress(0.5) == 0.5)
    precondition(labHorizontalProgress(-1) == 0 && labHorizontalProgress(2) == 1)
    var previous = 0.0
    for step in 0...1000 {
        let t = Double(step) / 1000
        let progress = labHorizontalProgress(t)
        precondition(progress >= previous && progress <= 1)
        precondition(abs(progress + labHorizontalProgress(1 - t) - 1) < 1e-12)
        previous = progress
    }
    print("ANIMATION_TIMING_PASS bounded duration, monotonic symmetric progress, exact endpoints")
    testDisplayPacing()
}
