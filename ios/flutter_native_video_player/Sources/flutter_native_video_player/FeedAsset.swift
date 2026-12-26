import AVFoundation
import Flutter

struct Clip: Hashable {
    let id: String
    let url: URL
    let fileInput: Bool

    init?(_ map: [String: Any], registrar: FlutterPluginRegistrar) {
        guard let id = map["id"] as? String, let uri = map["uri"] as? String,
              let original = URL(string: uri) else { return nil }
        self.id = id
        fileInput = original.isFileURL
        if original.scheme == "asset" {
            let key = registrar.lookupKey(forAsset: String(original.path.dropFirst()))
            guard let path = Bundle.main.path(forResource: key, ofType: nil) else { return nil }
            url = URL(fileURLWithPath: path)
        } else {
            url = original
        }
    }
}

enum EngineFailure: String, Error {
    case unsupported, corrupt, decoder, memoryPressure, rendering, network, expired, platform

    static func classify(_ error: Error?, remote: Bool) -> Self {
        var current = error as NSError?
        for _ in 0..<6 {
            guard let e = current else { break }
            if e.domain == NSURLErrorDomain {
                if e.code == NSURLErrorUserAuthenticationRequired { return .expired }
                if e.code == NSURLErrorFileDoesNotExist { return .corrupt }
                return .network
            }
            if e.domain == AVFoundationErrorDomain {
                switch AVError.Code(rawValue: e.code) {
                case .decoderNotFound, .operationNotSupportedForAsset, .fileFormatNotRecognized:
                    return .unsupported
                case .decodeFailed, .decoderTemporarilyUnavailable, .mediaServicesWereReset:
                    return .decoder
                case .fileFailedToParse: return .corrupt
                default: break
                }
            }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return remote ? .network : .corrupt
    }
}

struct VideoInfo {
    let rotation: Int
    let fps: Float
    let warmable: Bool
    let codec: String
    var displayAspect: CGFloat?
    var aperture: PictureAperture?
    var noPictureDeadline: Double?
    var largeAVC = false
    var audioUnsupported = false
    var decodedPixels: Double = 0
    // Very large pictures compete with metadata loading and file IO. Wait
    // for a stable run of active frames before spending resources on a neighbor.
    func allowsPreload(frames: Int, dropped: Int) -> Bool {
        decodedPixels <= 4096 * 2304 || (frames >= 24 && dropped <= frames / 10)
    }

    func isLate(clock: Double, picture: Double) -> Bool {
        largeAVC && fps >= 15 && clock < 1 && picture >= 0 &&
            (clock - picture) * Double(fps) >= 2
    }

    func needsTimeCorrection(clock: Double, lastPicture: Double, duration: Double) -> Bool {
        largeAVC && fps >= 15 && lastPicture >= 0 && duration.isFinite &&
            clock - lastPicture > max(0.28, 8 / Double(fps)) && clock + 0.25 < duration
    }

    static let streaming = VideoInfo(rotation: 0, fps: 0, warmable: false, codec: "adaptive")

    static func invalidHEVC(_ configuration: Data?) -> Bool {
        // In an HEVCDecoderConfigurationRecord the level follows the
        // 1-byte version, 1-byte profile, 4-byte flags and 6-byte constraints.
        guard let data = configuration, data.count >= 13 else { return false }
        return data.first == 0 || data[data.startIndex + 12] == 0
    }

    // Some AVC High 10, 4:2:2 and 4:4:4 tracks report decodable with
    // enabled video, then advance to the end without a single pixel.
    // Still try the original. Allow at least six frame intervals of actual
    // video time after any leading empty edit before declaring a blank output.
    static func monitorAVC(_ configuration: Data?) -> Bool {
        guard let data = configuration, data.count >= 4, data.first == 1 else { return false }
        return [110, 122, 244].contains(Int(data[data.startIndex + 1]))
    }

    static func pictureDeadline(start: Double, fps: Float) -> Double? {
        guard start.isFinite, start >= 0, fps.isFinite, fps > 0 else { return nil }
        return start + max(0.6, 6 / Double(fps))
    }

    static func needsScheduledStart(size: CGSize, codec: FourCharCode, fps: Float) -> Bool {
        let pixels = size.width * size.height
        return codec == kCMVideoCodecType_H264 && pixels.isFinite && min(size.width, size.height) > 0 &&
            pixels > 4096 * 2304 && fps > 0 && fps <= 30.1
    }

    // A long preroll can signal contention on a cold high-resolution decoder.
    // Give it more time to fill the first pictures before its audio clock
    // advances. Keep the added delay bounded even if the request times out.
    static func clockLead(preroll: CFTimeInterval) -> CFTimeInterval {
        guard preroll.isFinite else { return 0.12 }
        return min(0.25, max(0.12, preroll - 0.08))
    }

    static func displaySize(_ size: CGSize, encodedWidth: Int, encodedHeight: Int,
                            aspect: CGFloat?, rotation: Int) -> (Int, Int) {
        let valid = size.width.isFinite && size.height.isFinite &&
            min(size.width, size.height) >= 1 && max(size.width, size.height) < 100_000
        let h = valid ? Int(size.height.rounded()) : encodedHeight
        let targetWidth = (aspect ?? 0) * CGFloat(h)
        let w = targetWidth.isFinite && targetWidth >= 1 && targetWidth < 100_000
            ? Int(targetWidth.rounded()) : (valid ? Int(size.width.rounded()) : encodedWidth)
        return rotation == 90 || rotation == 270 ? (h, w) : (w, h)
    }
}

/// Loading tracks does not create an AVPlayer or allocate a video decoder.
/// All state and callbacks are confined to the platform main queue.
final class FeedAsset {
    let clip: Clip
    let asset: AVURLAsset
    private var corrected: AVURLAsset?
    var playbackAsset: AVURLAsset { corrected ?? asset }
    let cachedFile: URL?
    private(set) var resource: MovieResource?
    private(set) var result: Result<VideoInfo, EngineFailure>?
    private var completion: ((Result<VideoInfo, EngineFailure>) -> Void)?
    private var requested = false
    private var cancelled = false

    init(_ clip: Clip, cachedFile: URL? = nil, channel: FlutterMethodChannel? = nil) {
        self.clip = clip
        self.cachedFile = cachedFile
        asset = AVURLAsset(url: cachedFile ?? clip.url)
        if let channel, let reader = MovieResource(clip.url, channel: channel) {
            resource = reader
            asset.resourceLoader.setDelegate(reader, queue: .main)
        }
    }

    func load(_ callback: @escaping (Result<VideoInfo, EngineFailure>) -> Void) {
        if let result { callback(result); return }
        completion = callback
        guard !requested else { return }
        requested = true
        if clip.url.pathExtension.lowercased() == "m3u8" {
            // Let AVPlayer select variants. HLS tracks need not exist before playback.
            finish(.success(.streaming))
            return
        }
        let asset = self.asset
        let localInput = clip.fileInput
        asset.loadValuesAsynchronously(forKeys: ["playable", "tracks"]) { [weak self] in
            var error: NSError?
            guard asset.statusOfValue(forKey: "playable", error: &error) == .loaded,
                  asset.statusOfValue(forKey: "tracks", error: &error) == .loaded else {
                let issue = EngineFailure.classify(error, remote: !asset.url.isLocalMovie)
                DispatchQueue.main.async { self?.finish(.failure(issue)) }
                return
            }
            guard asset.isPlayable, let track = asset.tracks(withMediaType: .video).first else {
                DispatchQueue.main.async { self?.finish(.failure(.unsupported)) }
                return
            }
            let keys = ["decodable", "naturalSize", "nominalFrameRate",
                        "preferredTransform", "formatDescriptions"]
            track.loadValuesAsynchronously(forKeys: keys) { [weak self] in
                let result = Self.inspect(track)
                guard case .success(var info) = result, asset.url.isLocalMovie else {
                    DispatchQueue.main.async { self?.finish(result) }
                    return
                }
                let audio = asset.tracks(withMediaType: .audio)
                info.audioUnsupported = !audio.isEmpty && audio.allSatisfy { !$0.isDecodable }
                let inspectSound = audio.isEmpty && localInput
                let aperture = info.codec == "avc1" && info.aperture?.visible.origin != .zero ? info.aperture : nil
                guard asset.url.isFileURL && (inspectSound || aperture != nil) else {
                    DispatchQueue.main.async { [weak self, info] in self?.finish(.success(info)) }
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async { [weak self, info] in
                    var inspected = info
                    if inspectSound && LocalMP4File.hasOmittedAudio(asset) { inspected.audioUnsupported = true }
                    let file = aperture.flatMap { LocalMP4File(asset: asset, track: track, aperture: $0) }
                    DispatchQueue.main.async { [weak self, inspected] in
                        guard let self, !self.cancelled else { return }
                        if let file, let url = URL(string: "feedmovie://avc/\(UUID().uuidString).mp4") {
                            let output = AVURLAsset(url: url)
                            let reader = MovieResource(file: file)
                            output.resourceLoader.setDelegate(reader, queue: .main)
                            self.resource = reader
                            self.corrected = output
                        }
                        self.finish(.success(inspected))
                    }
                }
            }
        }
    }

    private static func inspect(_ track: AVAssetTrack) -> Result<VideoInfo, EngineFailure> {
        if track.statusOfValue(forKey: "decodable", error: nil) == .loaded && !track.isDecodable {
            return .failure(.unsupported)
        }
        let transform = track.preferredTransform
        let size = track.naturalSize
        guard transform.a.isFinite, transform.b.isFinite, size.width.isFinite,
              size.height.isFinite else { return .failure(.corrupt) }
        let angle = Int((atan2(transform.b, transform.a) / (.pi / 2)).rounded()) * 90
        let formats = track.formatDescriptions as? [CMFormatDescription] ?? []
        let codec = formats.first.map(CMFormatDescriptionGetMediaSubType) ?? 0
        if codec == kCMVideoCodecType_HEVC && formats.contains(where: { format in
            let atoms = CMFormatDescriptionGetExtension(format,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            return VideoInfo.invalidHEVC((atoms as? [String: Any])?["hvcC"] as? Data)
        }) { return .failure(.unsupported) }
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: codec >> $0) }
        let fps = track.nominalFrameRate.isFinite ? track.nominalFrameRate : 0
        let monitor = codec == kCMVideoCodecType_H264 && formats.contains { format in
            let atoms = CMFormatDescriptionGetExtension(format,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            return VideoInfo.monitorAVC((atoms as? [String: Any])?["avcC"] as? Data)
        }
        let light = codec == kCMVideoCodecType_H264 && !monitor &&
            max(size.width, size.height) <= 1920 && min(size.width, size.height) <= 1080 &&
            min(size.width, size.height) > 0 && fps > 0 && fps <= 30.1
        var info = VideoInfo(rotation: (angle + 360) % 360, fps: fps,
                             warmable: light, codec: String(decoding: bytes, as: UTF8.self))
        info.largeAVC = !monitor && VideoInfo.needsScheduledStart(size: size, codec: codec, fps: fps)
        info.decodedPixels = formats.reduce(Double(size.width) * Double(size.height)) { previous, format in
            guard CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video else { return previous }
            let pixels = CMVideoFormatDescriptionGetDimensions(format)
            return max(previous, Double(pixels.width) * Double(pixels.height))
        }
        if monitor, let segment = track.segments.first(where: { !$0.isEmpty }) {
            info.noPictureDeadline = VideoInfo.pictureDeadline(
                start: segment.timeMapping.target.start.seconds, fps: fps)
        }
        if let format = formats.first, CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video {
            let dimensions = CMVideoFormatDescriptionGetPresentationDimensions(
                format, usePixelAspectRatio: true, useCleanAperture: true)
            if dimensions.height > 0 { info.displayAspect = dimensions.width / dimensions.height }
            if formats.count == 1, let aperture = PictureAperture(format) {
                info.aperture = aperture
                info.displayAspect = aperture.aspect
                info.decodedPixels = max(info.decodedPixels,
                    Double(aperture.encoded.width * aperture.encoded.height))
            }
        }
        return .success(info)
    }

    private func finish(_ outcome: Result<VideoInfo, EngineFailure>) {
        guard !cancelled else { return }
        result = outcome
        let callback = completion
        completion = nil
        callback?(outcome)
    }

    func cancel() {
        cancelled = true
        completion = nil
        resource?.cancel()
        corrected?.cancelLoading()
        asset.cancelLoading()
    }
}
