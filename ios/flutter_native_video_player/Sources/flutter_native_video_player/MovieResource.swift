import AVFoundation
import Flutter

extension URL {
    var isLocalMovie: Bool { isFileURL || scheme == "feedmovie" }
}

/// AVFoundation may discard a request as soon as a seek supersedes it.
/// Respond in bounded pages on the delegate queue, checking ownership
/// again when the Dart worker completes. The asset owns this delegate.
final class MovieResource: NSObject, AVAssetResourceLoaderDelegate {
    private let channel: FlutterMethodChannel
    private let token: Int64
    private let length: Int64
    private var cancelled = false
    weak var item: AVPlayerItem?
    // AVFoundation probes the sample tables and sparse subtitle tracks
    // repeatedly. Keep only the first four pages for this asset.
    private var prefix: [Int64: Data] = [:]
    private let pageSize: Int64 = 128 * 1024

    init?(_ url: URL, channel: FlutterMethodChannel) {
        guard url.scheme == "feedmovie", url.host == "local",
              url.pathComponents.count == 3,
              let id = Int64(url.pathComponents[1]),
              let size = Int64(url.deletingPathExtension().lastPathComponent),
              size > 0 else { return nil }
        self.channel = channel
        token = id
        length = size
    }

    func cancel() {
        cancelled = true
        prefix.removeAll()
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !cancelled else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = "public.mpeg-4"
            info.contentLength = length
            info.isByteRangeAccessSupported = true
            if #available(iOS 16.0, *) {
                info.isEntireLengthAvailableOnDemand = true
            }
        }
        if request.dataRequest == nil {
            request.finishLoading()
        } else {
            supply(request)
        }
        return true
    }

    private func supply(_ request: AVAssetResourceLoadingRequest) {
        guard !request.isCancelled, !request.isFinished, !cancelled else { return }
        guard let data = request.dataRequest, data.currentOffset >= 0,
              data.currentOffset <= length else {
            request.finishLoading(with: URLError(.cannotDecodeContentData))
            return
        }
        let start = data.requestedOffset
        guard start >= 0, start <= length, data.requestedLength >= 0 else {
            request.finishLoading(with: URLError(.badServerResponse))
            return
        }
        let end = data.requestsAllDataToEndOfResource ? length :
            start + min(length - start, Int64(data.requestedLength))
        let position = data.currentOffset
        guard position < end else { request.finishLoading(); return }
        // A sequential request may extend to EOF. Let AVPlayer fill a
        // short buffer, then follow its playback clock, including pauses.
        // A new seek gets its own immediate reads independently.
        if data.currentOffset - start >= 1024 * 1024, let item {
            let now = item.currentTime().seconds
            if item.loadedTimeRanges.contains(where: {
                let range = $0.timeRangeValue
                return range.start.seconds <= now + 0.1 && range.end.seconds > now + 5
            }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.supply(request)
                }
                return
            }
        }
        let metadata = position < 4 * pageSize
        let offset = metadata ? position - position % pageSize : position
        let count = min(pageSize, (metadata ? length : end) - offset)
        if let bytes = prefix[offset] {
            let from = Int(position - offset)
            let to = min(bytes.count, Int(end - offset))
            data.respond(with: bytes.subdata(in: from..<to))
            guard data.currentOffset > position else {
                request.finishLoading(with: URLError(.cannotDecodeContentData))
                return
            }
            supply(request)
            return
        }
        let args = ["token": token, "offset": offset, "count": count]
        channel.invokeMethod("movieRead", arguments: args) { [weak self] reply in
            guard let self, !self.cancelled, !request.isCancelled, !request.isFinished else { return }
            guard let bytes = reply as? FlutterStandardTypedData, bytes.data.count == count else {
                request.finishLoading(with: URLError(.cannotDecodeContentData))
                return
            }
            if metadata {
                self.prefix[offset] = bytes.data
            } else {
                data.respond(with: bytes.data)
            }
            self.supply(request)
        }
    }
}
