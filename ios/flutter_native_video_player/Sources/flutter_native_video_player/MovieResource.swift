import AVFoundation
import Flutter

extension URL {
    var isLocalMovie: Bool { isFileURL || scheme == "feedmovie" }
}

/// AVFoundation may discard a request as soon as a seek supersedes it.
/// Respond in bounded pages on the delegate queue, checking ownership
/// again when the reader completes. The asset owns this delegate.
final class MovieResource: NSObject, AVAssetResourceLoaderDelegate {
    private typealias Reader = (Int64, Int, @escaping (Data?) -> Void) -> Void
    private var read: Reader?
    private let length: Int64
    private var cancelled = false
    weak var item: AVPlayerItem?
    var hasPicture = false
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
        length = size
        read = { offset, count, completion in
            let args = ["token": id, "offset": offset, "count": Int64(count)]
            channel.invokeMethod("movieRead", arguments: args) { reply in
                completion((reply as? FlutterStandardTypedData)?.data)
            }
        }
    }

    init(file: LocalMP4File) {
        length = file.length
        let queue = DispatchQueue(label: "nativevideo.avc", qos: .userInitiated)
        read = { offset, count, completion in
            queue.async {
                let page = file.read(offset, count)
                DispatchQueue.main.async { completion(page) }
            }
        }
    }

    func cancel() {
        cancelled = true
        read = nil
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
        // AVFoundation can report the whole timeline as buffered from the
        // index alone. Never throttle an explicit frame range, or the first
        // picture after opening or seeking. UHD keyframes can exceed 1 MiB.
        if hasPicture, end == length, position - start >= 1024 * 1024, let item {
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
        read?(offset, Int(count)) { [weak self] page in
            guard let self, !self.cancelled, !request.isCancelled, !request.isFinished else { return }
            guard let page, page.count == count else {
                request.finishLoading(with: URLError(.cannotDecodeContentData))
                return
            }
            if metadata {
                self.prefix[offset] = page
            } else {
                data.respond(with: page)
            }
            self.supply(request)
        }
    }
}
