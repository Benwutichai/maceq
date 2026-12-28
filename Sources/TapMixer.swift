import Foundation

/// Adds the tapped streams together, each at its own volume, into one stereo pair for the
/// EQ and another that goes around it. `setGain` and `setDirect` are called from the UI thread, the rest from the audio thread.
final class TapMixer: @unchecked Sendable {
    static let maxTaps = 33                                  // everything else + 32 apps
    static let capacity = 16384                              // frames per callback

    let left = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    let right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    let directLeft = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    let directRight = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let direct = UnsafeMutablePointer<Bool>.allocate(capacity: maxTaps)
    // Single values shared between threads; a late read only delays a change.
    private let target = UnsafeMutablePointer<Float>.allocate(capacity: maxTaps)
    private let current = UnsafeMutablePointer<Float>.allocate(capacity: maxTaps)

    init() {
        left.initialize(repeating: 0, count: Self.capacity)
        right.initialize(repeating: 0, count: Self.capacity)
        target.initialize(repeating: 1, count: Self.maxTaps)
        current.initialize(repeating: 1, count: Self.maxTaps)
        directLeft.initialize(repeating: 0, count: Self.capacity)
        directRight.initialize(repeating: 0, count: Self.capacity)
        direct.initialize(repeating: false, count: Self.maxTaps)
    }

    deinit {
        for p in [left, right, directLeft, directRight, target, current] { p.deallocate() }
        direct.deallocate()
    }

    func setGain(_ gain: Float, tap: Int) { target[tap] = gain }

    func setDirect(_ on: Bool, tap: Int) { direct[tap] = on }

    /// Jumps straight to a volume. Only while audio is stopped.
    func reset(_ gain: Float, direct on: Bool = false, tap: Int) {
        direct[tap] = on
        target[tap] = gain
        current[tap] = gain
    }

    func clear(frames: Int) {
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        directLeft.update(repeating: 0, count: frames)
        directRight.update(repeating: 0, count: frames)
    }

    func add(tap: Int, left inL: UnsafePointer<Float>, right inR: UnsafePointer<Float>,
             stride: Int, frames: Int) {
        var gain = current[tap]
        let goal = target[tap]
        let outL = direct[tap] ? directLeft : left
        let outR = direct[tap] ? directRight : right
        for frame in 0..<frames {
            gain += (goal - gain) * 0.002                    // about 10 ms, so no clicks
            outL[frame] += inL[frame * stride] * gain
            outR[frame] += inR[frame * stride] * gain
        }
        current[tap] = abs(goal - gain) < 0.0001 ? goal : gain
    }
}
