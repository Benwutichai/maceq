import Foundation

/// Adds the tapped streams into one stereo pair, each at its own volume.
/// `setGain` is called from the UI thread, the rest from the audio thread.
final class TapMixer: @unchecked Sendable {
    static let maxTaps = 33                                  // everything else + 32 apps
    static let capacity = 16384                              // frames per callback

    let left = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    let right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    // Single floats shared between threads; a late read only delays a volume change.
    private let target = UnsafeMutablePointer<Float>.allocate(capacity: maxTaps)
    private let current = UnsafeMutablePointer<Float>.allocate(capacity: maxTaps)

    init() {
        left.initialize(repeating: 0, count: Self.capacity)
        right.initialize(repeating: 0, count: Self.capacity)
        target.initialize(repeating: 1, count: Self.maxTaps)
        current.initialize(repeating: 1, count: Self.maxTaps)
    }

    deinit { for p in [left, right, target, current] { p.deallocate() } }

    func setGain(_ gain: Float, tap: Int) { target[tap] = gain }

    /// Jumps straight to a volume. Only while audio is stopped.
    func reset(_ gain: Float, tap: Int) {
        target[tap] = gain
        current[tap] = gain
    }

    func clear(frames: Int) {
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
    }

    func add(tap: Int, left inL: UnsafePointer<Float>, right inR: UnsafePointer<Float>,
             stride: Int, frames: Int) {
        var gain = current[tap]
        let goal = target[tap]
        for frame in 0..<frames {
            gain += (goal - gain) * 0.002                    // about 10 ms, so no clicks
            left[frame] += inL[frame * stride] * gain
            right[frame] += inR[frame * stride] * gain
        }
        current[tap] = abs(goal - gain) < 0.0001 ? goal : gain
    }
}
