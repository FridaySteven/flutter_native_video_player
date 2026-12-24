import AVFoundation

/// A paused player has no advancing clock to pull a late picture. Arm a
/// one-shot AVFoundation notification before suspending the display link.
/// Registration, callbacks and invalidation all run on the main queue.
final class PausedPicture: NSObject, AVPlayerItemOutputPullDelegate, @unchecked Sendable {
    let time: CMTime
    private weak var output: AVPlayerItemVideoOutput?
    private let frameDuration: Double?
    private let ownsSelection: () -> Bool
    private let wake: () -> Void
    private var armed = false
    private var firstMiss: CFTimeInterval?
    private enum Recovery { case waiting, priming, finished }
    private var recovery = Recovery.waiting
    var recovering: Bool { recovery == .priming }

    init(time: CMTime, output: AVPlayerItemVideoOutput, localHEVCFrameRate: Float?,
         ownsSelection: @escaping () -> Bool, wake: @escaping () -> Void) {
        self.time = time
        self.output = output
        if let fps = localHEVCFrameRate, (1...240).contains(fps) {
            frameDuration = 1 / Double(fps)
        } else {
            frameDuration = nil
        }
        self.ownsSelection = ownsSelection
        self.wake = wake
        super.init()
    }

    var current: Bool { output != nil && ownsSelection() }

    func accepts(_ pts: CMTime, fresh: Bool) -> Bool {
        guard current else { return false }
        guard let frameDuration else { return !pts.isNumeric || pts.seconds <= time.seconds + 0.1 }
        guard pts.isNumeric else { return fresh && recovery == .waiting }
        // A stale buffer may be on either side of the seek. A fresh sample
        // can legitimately cover a longer interval in variable-rate video.
        let age = time.seconds - pts.seconds
        return age >= -0.002 && (age <= frameDuration + 0.002 || (fresh && recovery == .waiting))
    }

    /// Some HEVC pictures just before a random access point need references
    /// from the previous group. Give a normal seek time to deliver first.
    func startRecovery(at now: CFTimeInterval) -> CMTime? {
        guard current, let frameDuration, recovery == .waiting,
              time.seconds > frameDuration else { return nil }
        guard let firstMiss else { self.firstMiss = now; return nil }
        guard now - firstMiss >= 0.05 else { return nil }
        recovery = .priming
        // Look back eight frames at most. Bound the interval for low frame rates.
        return CMTime(seconds: max(0, time.seconds - min(0.8, 8 * frameDuration)),
                      preferredTimescale: 1000)
    }

    func finishRecovery() { recovery = .finished }

    func arm() {
        guard !armed, current, let output else { return }
        armed = true
        output.setDelegate(self, queue: .main)
        output.requestNotificationOfMediaDataChange(withAdvanceInterval: 0.03)
    }

    func outputMediaDataWillChange(_ sender: AVPlayerItemOutput) {
        guard armed, sender === output, current else { return }
        armed = false
        wake()
    }

    func cancel() {
        if output?.delegate === self { output?.setDelegate(nil, queue: nil) }
        output = nil
        finishRecovery()
        armed = false
    }
}
