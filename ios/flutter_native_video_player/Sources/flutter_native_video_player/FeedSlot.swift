import AVFoundation
import Flutter

/// Only this tiny handoff crosses the platform / raster thread boundary.
/// Keep the latest buffer until Flutter has sampled it, including during pause.
private final class FrameTexture: NSObject, FlutterTexture {
    private let lock = NSLock()
    private var frame: CVPixelBuffer?

    func replace(_ pixel: CVPixelBuffer?) {
        lock.lock()
        let previous = frame
        frame = pixel
        lock.unlock()
        // Let a large IOSurface return to its pool outside the raster lock.
        withExtendedLifetime(previous) {}
    }

    func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        lock.lock()
        defer { lock.unlock() }
        return frame.map { Unmanaged.passRetained($0) }
    }
}

private extension CMTime {
    var ms: Int {
        let time = seconds
        return time.isFinite && time > 0 && time < 1e10 ? Int(time * 1000) : 0
    }
}

/// One reusable player and Flutter texture. AVPlayer and its observations
/// remain on the main queue. Replaced items cannot publish frames or errors.
final class FeedSlot {
    weak var owner: FeedPool?
    let player = AVPlayer()
    private let registry: FlutterTextureRegistry
    private let texture = FrameTexture()
    private let textureID: Int64
    private var output: AVPlayerItemVideoOutput?
    private var observation: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []
    private var closed = false
    private(set) var source: FeedAsset?
    private(set) var info: VideoInfo?
    private(set) var first = false
    private(set) var failed = false
    private var loading = false
    private var playing = false
    private var loop = false
    private var ended = false
    private var speculative = false
    private var selection: Int64?
    private var speed: Float = 1
    private var volume: Float = 0
    private var frames = 0
    private var width = 0
    private var height = 0
    private var rotation = 0
    private var crop: [Double]?
    private var bufferSize = CGSize.zero
    private var cleanRect = CGRect.zero
    private var start = 0
    private var epoch = 0
    private var seeking = false
    private var seekEpoch = 0
    private var pausedPicture: PausedPicture? {
        didSet { oldValue?.cancel() }
    }
    private var playEpoch = 0
    private var priming = false
    private var lastFrameTime = -1.0
    private var missed = 0
    private var fallingBehind = false
    private var resynchronized = false
    private var tracks: FeedTracks?
    private var seekSerial = 0
    private var initialSeekSerial = 0
    private var reverseRate: Float = 0
    private var nativeReverse = false
    private var reverseOrigin = 0
    private var reverseStarted: CFTimeInterval = 0
    private var lastReverse: CFTimeInterval = 0
    private var reverseProgressAt: CFTimeInterval = 0
    private var lastReversePosition = 0
    var reversing: Bool { reverseRate > 0 }
    var seekable: Bool {
        guard let item = player.currentItem, item.status == .readyToPlay, item.duration.ms > 0 else { return false }
        return source?.asset.url.isLocalMovie == true || !item.seekableTimeRanges.isEmpty
    }
    var currentOutput: AVPlayerItemVideoOutput? { output }
    var positionMs: Int? {
        guard !seeking, pausedPicture?.recovering != true,
              player.currentItem?.status == .readyToPlay else { return nil }
        let time = player.currentTime()
        return time.isNumeric ? time.ms : nil
    }
    var externalTransport: String? {
        guard !seeking, !loading, !priming, !reversing, !ended else { return nil }
        if playing && player.timeControlStatus == .paused && player.rate == 0 { return "pause" }
        if !playing && player.rate > 0 { return "play" }
        return nil
    }

    init(registry: FlutterTextureRegistry, owner: FeedPool) {
        self.owner = owner
        self.registry = registry
        textureID = registry.register(texture)
        player.isMuted = true
        player.actionAtItemEnd = .pause
    }

    func load(_ source: FeedAsset, position: Int, warm: Bool) {
        reset()
        self.source = source
        speculative = warm
        start = position
        loading = true
        let session = epoch
        source.load { [weak self] result in
            guard let self, !self.closed, self.epoch == session else { return }
            switch result {
            case .failure(let reason): self.fail(reason)
            case .success(let info): self.prepare(info)
            }
        }
    }

    private var scheduleStart: Bool {
        info?.largeAVC == true && source?.asset.url.isLocalMovie == true
    }

    private var shortBuffer: Bool {
        scheduleStart || (source?.resource != nil && info?.codec == "mp4v")
    }

    private func prepare(_ info: VideoInfo) {
        guard let source else { return }
        guard owner?.allowsPicture(info) == true else {
            fail(.memoryPressure)
            return
        }
        self.info = info
        let item = AVPlayerItem(asset: source.playbackAsset)
        source.resource?.hasPicture = false
        source.resource?.item = item
        player.automaticallyWaitsToMinimizeStalling = !scheduleStart && source.resource == nil
        item.preferredForwardBufferDuration = shortBuffer || speculative ? 0.7 : 3
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        out.suppressesPlayerRendering = scheduleStart
        item.add(out)
        output = out
        // The legible output must be attached before AVPlayer prepares
        // an item. Late attachment can select a language but lose its cues.
        if info.codec == "adaptive" || source.asset.tracks.contains(where: {
            [.text, .subtitle, .closedCaption].contains($0.mediaType)
        }) {
            tracks = makeMenu(item, out)
            tracks?.attach()
        }
        let session = epoch
        observation = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.epoch == session else { return }
                self.statusChanged()
            }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item,
                                              queue: .main) { [weak self] _ in
            guard let self, self.epoch == session else { return }
            // AVPlayer may deliver the end notification one display tick
            // after reverse playback has already stopped at the beginning.
            if self.reversing || self.player.currentTime().ms == 0 && self.first && !self.playing {
                self.pause()
                self.ended = false
                self.owner?.changed(self)
            } else if self.loop && self.playing && self.first {
                self.seek(0)
            } else {
                self.ended = true
                self.playing = false
                self.owner?.changed(self)
            }
        })
        observers.append(center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item,
                                              queue: .main) { [weak self] note in
            guard let self, self.epoch == session else { return }
            self.itemFailed(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
        })
        player.replaceCurrentItem(with: item)
    }

    private func statusChanged() {
        guard let item = player.currentItem, !failed else { return }
        if item.status == .failed || player.status == .failed {
            itemFailed(item.error ?? player.error)
        } else if item.status == .readyToPlay && loading {
            loading = false
            if start > 0 || initialSeekSerial != 0 {
                seek(start, serial: initialSeekSerial)
                initialSeekSerial = 0
            } else if playing {
                begin()
            } else if player.status == .readyToPlay && player.rate == 0 {
                player.preroll(atRate: 1) { _ in }
            }
        }
        owner?.changed(self)
    }

    private func itemFailed(_ error: Error?) {
        let status = player.currentItem?.errorLog()?.events.last?.errorStatusCode
        if let status, [401, 403, 410].contains(status) {
            fail(.expired)
        } else {
            fail(.classify(error, remote: source?.asset.url.isLocalMovie == false))
        }
    }

    private func fail(_ failure: EngineFailure) {
        guard !failed && !closed else { return }
        failed = true
        player.isMuted = true
        player.pause()
        owner?.error(self, failure)
    }

    var hasSettledPicture: Bool {
        first && output != nil && !seeking && pausedPicture == nil && !ended
    }

    func ownsPicture(_ token: Int64?) -> Bool {
        token != nil && selection == token && hasSettledPicture
    }

    func activate(token: Int64, loop: Bool, volume: Float, speed: Float, play: Bool) {
        selection = token
        speculative = false
        self.loop = loop
        self.speed = speed
        player.currentItem?.preferredForwardBufferDuration = shortBuffer ? 0.7 : 3
        setVolume(volume)
        play ? resume() : pause()
        if first { registry.textureFrameAvailable(textureID) }
    }

    func setVolume(_ level: Float) {
        volume = level
        player.volume = level
        player.isMuted = !first || speculative || reversing || level == 0
    }

    func setLooping(_ enabled: Bool) { loop = enabled }

    // The gap while Flutter's display link is suspended is intentional.
    func suspendPictureClock() {
        restorePausedTime()
        lastFrameTime = -1
    }

    func trackMenu() -> FeedTracks? {
        guard let item = player.currentItem, let output else { return nil }
        if let tracks { return tracks }
        let menu = makeMenu(item, output)
        tracks = menu
        return menu
    }

    private func makeMenu(_ item: AVPlayerItem, _ output: AVPlayerItemVideoOutput) -> FeedTracks {
        FeedTracks(item) { [weak self, weak item, weak output] text in
            guard let self, let item, let output, self.output === output,
                  self.player.currentItem === item, !self.reversing, !self.failed,
                  self.pausedPicture?.recovering != true else { return }
            self.owner?.caption(self, text)
        }
    }

    func resetControls() {
        pausedPicture = nil
        tracks?.resetSelections()
        seekSerial = 0
    }

    func step(_ direction: Int) -> Bool {
        guard seekable, let item = player.currentItem, !seeking, pausedPicture?.recovering != true,
              direction == -1 || direction == 1 else { return false }
        let position = player.currentTime().ms
        if direction < 0 && position == 0 || direction > 0 && position >= item.duration.ms { return false }
        pause()
        pausedPicture = nil
        ended = false
        lastFrameTime = -1
        if direction > 0 ? item.canStepForward : item.canStepBackward {
            item.step(byCount: direction)
            owner?.didSeek(self)
        } else if let fps = info?.fps, fps > 0 && fps <= 240 {
            let target = position + Int((1000 / fps).rounded()) * direction
            guard target >= 0 && target < item.duration.ms else { return false }
            seek(target)
        } else { return false }
        return true
    }

    func reverse(_ rate: Float) -> Bool {
        guard seekable, let item = player.currentItem, !seeking, pausedPicture?.recovering != true,
              (0.25...3).contains(rate), player.currentTime().ms > 0 else { return false }
        pause()
        pausedPicture = nil
        ended = false
        player.isMuted = true
        reverseRate = rate
        reverseOrigin = player.currentTime().ms
        reverseStarted = CACurrentMediaTime()
        lastReverse = reverseStarted
        reverseProgressAt = reverseStarted
        lastReversePosition = reverseOrigin
        nativeReverse = rate == 1 ? item.canPlayReverse :
            (rate < 1 ? item.canPlaySlowReverse : item.canPlayFastReverse)
        if nativeReverse { player.rate = -rate }
        return true
    }

    private func rewind(_ timestamp: CFTimeInterval) {
        guard reversing else { return }
        let position = player.currentTime().ms
        if position == 0 { pause(); owner?.changed(self); return }
        if position < lastReversePosition {
            lastReversePosition = position
            reverseProgressAt = timestamp
        } else if timestamp - reverseProgressAt >= 2.5 {
            // An advertised negative rate or a remote seek can stall. Keep
            // the existing picture and leave normal play and swipes usable.
            pause()
            if seeking {
                seekEpoch += 1
                seeking = false
                player.currentItem?.cancelPendingSeeks()
            }
            owner?.changed(self)
            return
        }
        if nativeReverse {
            if player.rate < 0 || timestamp - reverseStarted < 0.35 { return }
            nativeReverse = false
            reverseOrigin = position
            reverseStarted = timestamp
        }
        // Some assets cannot run at a negative rate. Wait for the previous
        // seek to complete and keep a single timeline, even for HLS.
        guard !seeking, timestamp - lastReverse >= 0.066 else { return }
        lastReverse = timestamp
        let target = max(0, reverseOrigin - Int((timestamp - reverseStarted) * Double(reverseRate) * 1000))
        if target == 0 { pause() }
        seek(target, rewinding: true)
    }

    func setSpeed(_ value: Float) {
        speed = value
        if playing && player.rate > 0 { player.rate = value }
    }

    func pause() {
        restorePausedTime()
        playing = false
        if reversing {
            reverseRate = 0
            nativeReverse = false
            setVolume(volume)
        }
        cancelPreroll()
        player.pause()
    }

    func park() {
        resetControls()
        speculative = true
        player.isMuted = true
        player.currentItem?.preferredForwardBufferDuration = 0.7
        pause()
    }

    func resume() {
        restorePausedTime()
        pausedPicture = nil
        if reversing { pause() }
        playing = true
        if ended { seek(0) } else { begin() }
    }

    private func begin() {
        guard !loading, !seeking, !failed, !closed, playing, !speculative,
              player.currentItem?.status == .readyToPlay else { return }
        cancelPreroll()
        // A cold local AVC above 4K can miss frames while the decoder starts.
        // Let AVPlayer prime its pipeline without blocking a new selection.
        if scheduleStart && !first && start == 0 && speed == 1 &&
            player.status == .readyToPlay && player.rate == 0 {
            let request = playEpoch
            // Prime a little faster than normal playback, without consuming
            // the opening buffer or changing the user's playback speed.
            priming = true
            let began = CACurrentMediaTime()
            player.preroll(atRate: 1.25) { [weak self] primed in
                DispatchQueue.main.async {
                    self?.finishPreroll(request, primed: primed, elapsed: CACurrentMediaTime() - began)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                self?.finishPreroll(request, primed: false)
            }
        } else {
            player.playImmediately(atRate: speed)
        }
    }

    private func cancelPreroll() {
        playEpoch += 1
        priming = false
        player.cancelPendingPrerolls()
    }

    private func finishPreroll(_ request: Int, primed: Bool, elapsed: CFTimeInterval = 0) {
        guard playEpoch == request, !loading, !seeking, !failed, !closed, playing,
              !speculative, player.currentItem?.status == .readyToPlay else { return }
        playEpoch += 1
        priming = false
        if !primed {
            // Starting a clock on an unprimed high-cost decoder can lose
            // most of a GOP. Let AVPlayer wait for enough data instead.
            player.cancelPendingPrerolls()
            player.automaticallyWaitsToMinimizeStalling = true
            player.rate = speed
        } else if !player.automaticallyWaitsToMinimizeStalling && speed == 1 &&
            player.status == .readyToPlay && player.rate == 0 {
            let lead = CMTime(seconds: VideoInfo.clockLead(preroll: elapsed), preferredTimescale: 1000)
            let host = CMClockGetTime(CMClockGetHostTimeClock()) + lead
            player.setRate(speed, time: .invalid, atHostTime: host)
        } else {
            player.playImmediately(atRate: speed)
        }
    }

    func seek(_ position: Int, serial: Int = 0, rewinding: Bool = false) {
        pausedPicture = nil
        if reversing && !rewinding { pause() }
        let target = max(0, position)
        if loading {
            start = target
            initialSeekSerial = serial
            return
        }
        if !first { start = target }
        guard let item = player.currentItem else { return }
        let duration = item.duration.ms
        let ms = duration > 0 ? min(duration, target) : target
        let time = CMTime(value: Int64(ms), timescale: 1000)
        seekEpoch += 1
        let id = seekEpoch
        let token = selection
        seeking = true
        source?.resource?.hasPicture = false
        lastFrameTime = -1
        ended = false
        cancelPreroll()
        item.cancelPendingSeeks()
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] finished in
            DispatchQueue.main.async {
                guard let self, self.seekEpoch == id, let item,
                      self.player.currentItem === item, !self.closed, !self.failed else { return }
                self.seeking = false
                self.seekSerial = serial
                if finished, !self.playing, !self.reversing, !self.ended,
                   let output = self.output, let token, self.owner?.currentSlot(token) === self {
                    let request = duration > 0 && ms == duration
                        ? CMTime(value: Int64(duration - 1), timescale: 1000) : time
                    let localHEVC = self.source?.asset.url.isLocalMovie == true &&
                        (self.info?.codec == "hvc1" || self.info?.codec == "hev1") && ms < duration
                    self.pausedPicture = PausedPicture(
                        time: request, output: output, localHEVCFrameRate: localHEVC ? self.info?.fps : nil,
                        ownsSelection: { [weak self, weak output, weak item] in
                            guard let self, let output, self.output === output, let item,
                                  self.player.currentItem === item, self.seekEpoch == id,
                                  self.owner?.currentSlot(token) === self else { return false }
                            return !self.playing && !self.reversing && !self.ended
                        }
                    ) { [weak self] in
                        guard let self else { return }
                        self.owner?.didSeek(self)
                    }
                }
                if finished, serial > 0, !self.reversing, self.owner?.current(self) == true {
                    self.tracks?.refreshCaption()
                }
                self.owner?.didSeek(self)
                self.begin()
                self.owner?.changed(self)
            }
        }
    }

    /// AVPlayer may finish a paused seek while its output still returns the
    /// previous scene indefinitely. Prime the same player from a few frames
    /// earlier and pull at the requested time. Never publish the lead-in.
    private func recoverPausedPicture(at now: CFTimeInterval) {
        guard let picture = pausedPicture, player.rate == 0, player.status == .readyToPlay,
              let lead = picture.startRecovery(at: now) else { return }
        player.seek(to: lead, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak picture] ok in
            DispatchQueue.main.async {
                guard let self, let picture, picture.recovering, picture.current else { return }
                guard ok, self.player.rate == 0, self.player.status == .readyToPlay else {
                    self.restorePausedTime()
                    return
                }
                self.player.preroll(atRate: 1) { _ in }
            }
        }
        // Even a damaged track must release the internal seek and let the
        // display link sleep. A new selection or seek invalidates this job.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self, weak picture] in
            guard let self, let picture, picture.recovering, picture.current else { return }
            self.restorePausedTime()
            self.owner?.didSeek(self)
        }
    }

    private func restorePausedTime() {
        guard let picture = pausedPicture, picture.recovering, picture.current else { return }
        picture.finishRecovery()
        player.cancelPendingPrerolls()
        player.seek(to: picture.time, toleranceBefore: .zero, toleranceAfter: .zero)
        tracks?.refreshCaption()
    }

    /// Called by one display link shared by both slots. No pixel data or
    /// per-frame method calls are sent through the Dart channel.
    func tick(_ timestamp: CFTimeInterval) {
        // Video output can offer the opening frame while an initial seek is
        // pending. Publishing it would reveal the wrong picture and count the
        // jump to the saved position as a burst of dropped frames.
        guard !closed && !failed && !loading && !priming, let output, let info else { return }
        if reversing { rewind(timestamp) }
        guard !seeking else { return }
        if player.status == .failed { fail(.decoder); return }
        if speculative && first { return }
        // While paused, a delayed host-time mapping can still reference the
        // previous scene. Pull the completed seek's exact item time instead.
        let hostTime = pausedPicture?.time ?? (playing || reversing ?
            output.itemTime(forHostTime: timestamp) : player.currentTime())
        let time = hostTime.isNumeric ? hostTime : player.currentTime()
        var pts = CMTime.invalid
        let fresh = output.hasNewPixelBuffer(forItemTime: time)
        guard (pausedPicture != nil || fresh),
              let pixel = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &pts) else {
            if pausedPicture != nil { recoverPausedPicture(at: timestamp); return }
            if scheduleStart && speed == 1 && !resynchronized && first && playing && !ended &&
                player.timeControlStatus == .playing &&
                time.isNumeric && info.needsTimeCorrection(clock: time.seconds,
                    lastPicture: lastFrameTime, duration: player.currentItem?.duration.seconds ?? 0) {
                // The media clock has outrun a late high-resolution decoder.
                // Reposition once on the current timeline while retaining the
                // visible texture. No replacement player or second decoder.
                resynchronized = true
                fallingBehind = true
                let now = player.currentTime().ms
                player.pause()
                seek(now)
                owner?.changed(self)
                return
            }
            if !first, !speculative, playing, start == 0,
               let deadline = info.noPictureDeadline, player.timeControlStatus == .playing,
               time.isNumeric, time.seconds >= deadline {
                fail(.rendering)
            }
            return
        }
        if let picture = pausedPicture {
            guard picture.accepts(pts, fresh: fresh) else {
                recoverPausedPicture(at: timestamp)
                return
            }
            restorePausedTime()
            pausedPicture = nil
        }
        // Starting the clock after preroll can offer the zero-time frame
        // again. It must not count as progress or replace an identical buffer.
        // Explicit seeks and loops reset lastFrameTime before the next tick.
        if first && lastFrameTime >= 0 && pts.seconds == lastFrameTime { return }
        if scheduleStart && !fallingBehind && playing && speed == 1 &&
            time.isNumeric && pts.isNumeric && info.isLate(clock: time.seconds, picture: pts.seconds) {
            fallingBehind = true
            player.automaticallyWaitsToMinimizeStalling = true
        }
        texture.replace(pixel)
        source?.resource?.hasPicture = true
        frames += 1
        if lastFrameTime >= 0, pts.seconds.isFinite, info.fps > 0 {
            let delta = (pts.seconds - lastFrameTime) * Double(info.fps)
            if delta > 1.5 && delta < 600 { missed += Int(delta.rounded()) - 1 }
        }
        lastFrameTime = pts.seconds.isFinite ? pts.seconds : -1
        registry.textureFrameAvailable(textureID)
        let buffer = CGSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
        let clean = CVImageBufferGetCleanRect(pixel)
        var sourceCrop = crop
        if buffer != bufferSize || clean != cleanRect {
            sourceCrop = info.aperture?.crop(buffer: buffer) ??
                PictureAperture.fromBuffer(buffer, clean: clean)?.crop(buffer: buffer)
            bufferSize = buffer
            cleanRect = clean
        }
        var display = CVImageBufferGetDisplaySize(pixel)
        if let aperture = info.aperture, aperture.matches(buffer) { display = aperture.visible.size }
        let (displayWidth, displayHeight) = VideoInfo.displaySize(
            display, encodedWidth: CVPixelBufferGetWidth(pixel),
            encodedHeight: CVPixelBufferGetHeight(pixel), aspect: info.displayAspect,
            rotation: info.rotation)
        if !first || displayWidth != width || displayHeight != height || sourceCrop != crop {
            crop = sourceCrop
            width = displayWidth
            height = displayHeight
            rotation = info.rotation
            first = true
            if !speculative && owner?.current(self) == true { player.isMuted = reversing || volume == 0 }
            owner?.changed(self)
        }
    }

    var buffered: Int {
        let time = player.currentTime()
        for range in player.currentItem?.loadedTimeRanges ?? [] {
            if CMTimeRangeContainsTime(range.timeRangeValue, time: time) {
                return CMTimeRangeGetEnd(range.timeRangeValue).ms
            }
        }
        return time.ms
    }

    var canSleep: Bool {
        first && !playing && !seeking && !loading && !reversing && pausedPicture?.recovering != true
    }
    func armPausedPicture() { pausedPicture?.arm() }
    var canPreload: Bool {
        first && !reversing && !fallingBehind && info?.allowsPreload(frames: frames, dropped: missed) == true
    }

    var phase: String {
        if reversing { return "playing" }
        if ended { return "ended" }
        if loading || player.currentItem == nil { return "preparing" }
        if !playing { return "paused" }
        if seeking || player.timeControlStatus == .waitingToPlayAtSpecifiedRate { return "buffering" }
        return "playing"
    }

    var state: [String: Any] {
        // The short internal preroll is never a change in viewing position.
        let position = pausedPicture?.recovering == true ? pausedPicture?.time.ms : nil
        var data: [String: Any] = [
            "phase": phase, "width": width, "height": height,
            "seekable": seekable, "reverse": reversing, "seekSerial": seekSerial,
            "rotation": rotation, "position": position ?? player.currentTime().ms,
            "duration": player.currentItem?.duration.ms ?? 0,
            "buffered": buffered, "frames": frames, "dropped": missed,
        ]
        if first { data["texture"] = textureID }
        if let item = player.currentItem, item.status == .readyToPlay {
            data["audioUnsupported"] = info?.audioUnsupported == true
            data["audioSelected"] = item.tracks.contains {
                $0.isEnabled && $0.assetTrack?.mediaType == .audio
            }
        }
        if first, let crop { data["crop"] = crop }
        if let info { data["decoder"] = "AVPlayer/" + info.codec }
        return data
    }

    private func reset() {
        crop = nil
        bufferSize = .zero
        cleanRect = .zero
        pausedPicture = nil
        selection = nil
        epoch += 1
        seekEpoch += 1
        observation = nil
        tracks?.close()
        tracks = nil
        seekSerial = 0
        initialSeekSerial = 0
        reverseRate = 0
        nativeReverse = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        player.isMuted = true
        player.pause()
        cancelPreroll()
        player.currentItem?.cancelPendingSeeks()
        if let output { player.currentItem?.remove(output) }
        player.replaceCurrentItem(with: nil)
        output = nil
        texture.replace(nil)
        first = false
        failed = false
        ended = false
        playing = false
        seeking = false
        start = 0
        lastFrameTime = -1
        frames = 0
        width = 0
        height = 0
        rotation = 0
        missed = 0
        fallingBehind = false
        resynchronized = false
        info = nil
        source = nil
    }

    func close() {
        guard !closed else { return }
        closed = true
        reset()
        registry.unregisterTexture(textureID)
    }
}
