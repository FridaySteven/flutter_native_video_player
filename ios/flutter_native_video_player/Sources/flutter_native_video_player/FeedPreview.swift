import AVFoundation
import Flutter
import UIKit

/// One short-lived, cancellable image generator per pool. JPEG compression
/// stays off the main queue and the full image never crosses the channel.
final class FeedPreview {
    private var generator: AVAssetImageGenerator?
    private var result: FlutterResult?
    var busy: Bool { generator != nil }

    func cancel() {
        generator?.cancelAllCGImageGeneration()
        generator = nil
        let previous = result
        result = nil
        previous?(nil)
    }

    func request(_ asset: AVAsset, time: CMTime, size: Int, reply: @escaping FlutterResult) {
        cancel()
        let job = AVAssetImageGenerator(asset: asset)
        job.maximumSize = CGSize(width: size, height: size)
        job.appliesPreferredTrackTransform = true
        job.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        job.requestedTimeToleranceAfter = job.requestedTimeToleranceBefore
        generator = job
        result = reply
        job.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { [weak self, weak job] _, image, _, _, _ in
            let data = image.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.82) }
            DispatchQueue.main.async {
                guard let self, let job, self.generator === job else { return }
                self.generator = nil
                let callback = self.result
                self.result = nil
                callback?(data.map { FlutterStandardTypedData(bytes: $0) })
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak job] in
            if let job, self?.generator === job { self?.cancel() }
        }
    }
}
