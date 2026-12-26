import AVFoundation
import Flutter
import UIKit
import VideoToolbox
import os

/// Snapshot volatile resource signals when deciding whether to allocate or
/// keep a second player. Native tests can supply a deterministic snapshot.
struct StandbyPolicy {
    let total: UInt64
    let available: Int
    let lowPower: Bool
    let thermal: ProcessInfo.ThermalState
    let hardwareAVC: Bool
    #if targetEnvironment(simulator)
    private(set) var estimateHostMemory = false
    #endif

    private static let hasAVC = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)

    static func current() -> StandbyPolicy {
        let system = ProcessInfo.processInfo
        var snapshot = StandbyPolicy(total: system.physicalMemory, available: os_proc_available_memory(),
            lowPower: system.isLowPowerModeEnabled, thermal: system.thermalState, hardwareAVC: hasAVC)
        #if targetEnvironment(simulator)
        snapshot.estimateHostMemory = snapshot.available == 0
        #endif
        return snapshot
    }

    #if targetEnvironment(simulator)
    // Simulator processes can lack an iOS process limit. Estimate host
    // headroom from the VM counters for a picture or a seek preview. This
    // estimate never qualifies the simulator for a second player.
    private static func hostHeadroom() -> Int {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var bytes: vm_size_t = 0
        var counters = vm_statistics64_data_t()
        let length = MemoryLayout.size(ofValue: counters) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(length)
        let status = withUnsafeMutablePointer(to: &counters) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: length) { data in
                host_statistics64(host, HOST_VM_INFO64, data, &count)
            }
        }
        guard status == KERN_SUCCESS, host_page_size(host, &bytes) == KERN_SUCCESS else { return 0 }
        return (Int(counters.free_count) + Int(counters.inactive_count)) * Int(bytes)
    }
    #endif

    func allows(single: Bool, coolingDown: Bool) -> Bool {
        hardwareAVC && !single && !coolingDown && !lowPower && thermal == .nominal &&
            total >= 5_000_000_000 && available >= 512 * 1024 * 1024
    }

    var headroom: Int {
        #if targetEnvironment(simulator)
        if estimateHostMemory { return Self.hostHeadroom() }
        #endif
        return available
    }

    var allowsPreview: Bool {
        guard thermal == .nominal || thermal == .fair else { return false }
        return headroom >= 64 * 1024 * 1024
    }

    // Above padded 1080p, reserve room for eight 4:2:0 pictures and
    // 64 MiB for other allocations. AVPlayer's internal usage can vary.
    func allowsPicture(_ pixels: Double) -> Bool {
        guard pixels.isFinite, pixels >= 0 else { return false }
        if pixels <= 1920 * 1088 { return true }
        let required = pixels * 12 + 64 * 1024 * 1024
        return Double(headroom) >= required
    }
}

/// The shared native pool owns at most two players. AVURLAsset inspection and
/// the HTTP cache are independent of player admission.
final class FeedPool: NSObject {
    private let registrar: FlutterPluginRegistrar
    private let movieChannel: FlutterMethodChannel
    private let resources: () -> StandbyPolicy
    private let emit: ([String: Any]) -> Void
    private let cache = ClipCache()
    private let preview = FeedPreview()
    private var visible = true
    private var suppressStandby = false
    private var token: Int64 = 0
    private var active: FeedSlot?
    private var standby: FeedSlot?
    private var display: CADisplayLink?
    private var neighbors: [Clip] = []
    private var assets: [Clip: FeedAsset] = [:]
    private var preferenceSingle = true
    private var held = false
    private var closed = false
    private var preloading = false
    private var nextJob = 0
    private var warmHit = false
    private var cached = false
    private var warmTried = false
    private var blockedUntil: CFTimeInterval = 0
    private var lastReport: CFTimeInterval = 0
    private var changedAt: CFTimeInterval = 0
    private var standbyStarted: CFTimeInterval = 0
    private var reverseWindow: CFTimeInterval = 0.45
    private var idleAfter: CFTimeInterval = 0
    private let small = ProcessInfo.processInfo.physicalMemory < 4_000_000_000
    var metered = false

    init(registrar: FlutterPluginRegistrar,
         resources: @escaping () -> StandbyPolicy = StandbyPolicy.current,
         emit: @escaping ([String: Any]) -> Void) {
        self.registrar = registrar
        movieChannel = FlutterMethodChannel(name: "flutter_native_video_player",
                                            binaryMessenger: registrar.messenger())
        self.resources = resources
        self.emit = emit
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        link.isPaused = true
        display = link
    }

    private var secondAllowed: Bool {
        visible && !preview.busy && !suppressStandby &&
            resources().allows(single: preferenceSingle, coolingDown: CACurrentMediaTime() < blockedUntil)
    }

    func allowsPicture(_ info: VideoInfo) -> Bool {
        // Check again at activation even when metadata was preloaded.
        resources().allowsPicture(info.decodedPixels)
    }

    private func parseNeighbors(_ args: [String: Any], current: Clip) -> [Clip] {
        let list = args["neighbors"] as? [[String: Any]] ?? []
        var seen = Set([current.url])
        return Array(list.compactMap { Clip($0, registrar: registrar) }
            .filter { seen.insert($0.url).inserted }
            .prefix(metered && !current.url.isLocalMovie ? 1 : (small ? 2 : 3)))
    }

    private func updateAssets(_ clip: Clip) {
        nextJob += 1
        let keep = Set(neighbors + [clip])
        for old in Array(assets.keys) where !keep.contains(old) {
            assets.removeValue(forKey: old)?.cancel()
        }
        cache.restrict(to: Set(keep.map(\.url)))
        preloading = false
    }

    func activate(_ args: [String: Any]) throws {
        guard let data = args["item"] as? [String: Any],
              let target = Clip(data, registrar: registrar),
              let id = args["token"] as? NSNumber else { throw EngineFailure.corrupt }
        preview.cancel()
        visible = true
        suppressStandby = false
        token = id.int64Value
        preferenceSingle = args["single"] as? Bool ?? true
        reverseWindow = args["favorNext"] as? Bool == true ? 0.16 : 0.45
        let position = args["position"] as? Int ?? 0
        let resume = (args["resumeToken"] as? NSNumber)?.int64Value
        let fresh = args["fresh"] as? Bool == true
        held = false
        active?.pause()
        neighbors = parseNeighbors(args, current: target)
        let promote = !fresh && (position == 0 || standby?.ownsPicture(resume) == true) &&
            standby?.source?.clip == target &&
            standby?.info?.warmable == true && standby?.failed == false && secondAllowed
        let same = !fresh && (position == 0 || active?.ownsPicture(resume) == true) &&
            active?.source?.clip == target &&
            active?.hasSettledPicture == true && active?.failed == false
        warmHit = same || (promote && standby?.first == true)
        if case .success? = assets[target]?.result {
            cached = !fresh
        } else {
            cached = false
        }
        warmTried = false
        changedAt = CACurrentMediaTime()
        idleAfter = changedAt + 0.5
        lastReport = 0
        if same {
            active?.resetControls()
            if preferenceSingle || standby?.source?.clip != neighbors.first { discardStandby() }
        } else if promote {
            let old = active
            active = standby
            standby = nil
            if let old, let clip = old.source?.clip, neighbors.contains(clip),
               old.hasSettledPicture, !old.failed, old.info?.warmable == true {
                standby = old
                standbyStarted = changedAt
                old.park()
            } else {
                old?.close()
            }
        } else {
            discardStandby()
            if active?.player.status == .failed {
                active?.close()
                active = nil
            }
            if fresh {
                assets.removeValue(forKey: target)?.cancel()
                cache.discard(target.url)
            }
            let source = assets[target] ?? FeedAsset(target, cachedFile: cache.contains(target.url), channel: movieChannel)
            assets[target] = source
            let slot = active ?? FeedSlot(registry: registrar.textures(), owner: self)
            active = slot
            slot.load(source, position: position, warm: false)
        }
        updateAssets(target)
        active?.activate(token: token, loop: args["loop"] as? Bool ?? true,
                         volume: (args["volume"] as? NSNumber)?.floatValue ?? 1,
                         speed: (args["speed"] as? NSNumber)?.floatValue ?? 1,
                         play: args["play"] as? Bool ?? true)
        display?.isPaused = false
        report()
    }

    func control(_ name: String, _ args: [String: Any]) {
        if name == "trim" { trim(); return }
        guard let slot = active, !closed, token == (args["token"] as? NSNumber)?.int64Value else { return }
        if ["hold", "pause", "play", "seek"].contains(name) { preview.cancel() }
        switch name {
        case "hold":
            held = true
            nextJob += 1
            cache.cancel()
            slot.pause()
            display?.isPaused = true
        case "window":
            if let clip = slot.source?.clip {
                if args["single"] as? Bool == true { preferenceSingle = true }
                neighbors = parseNeighbors(args, current: clip)
                // A forward URL can arrive just after the last picture was
                // parked. Keep it for reversal until tryWarm recycles the slot.
                if let standby, preferenceSingle || standby.source.map({ neighbors.contains($0.clip) }) != true {
                    discardStandby()
                }
                warmTried = false
                updateAssets(clip)
            }
        case "play":
            display?.isPaused = !visible
            slot.resume()
        case "pause":
            slot.pause()
            discardStandby(rearm: true)
        case "volume": slot.setVolume((args["volume"] as? NSNumber)?.floatValue ?? 1)
        case "speed": slot.setSpeed((args["speed"] as? NSNumber)?.floatValue ?? 1)
        case "loop": slot.setLooping(args["loop"] as? Bool == true)
        case "visibility":
            visible = args["visible"] as? Bool == true && args["pip"] as? Bool != true
            if !visible {
                slot.suspendPictureClock()
                preview.cancel()
                discardStandby(rearm: true)
                nextJob += 1
                cache.cancel()
                preloading = false
            }
            if visible { didSeek(slot) } else { display?.isPaused = true }
        case "seek":
            display?.isPaused = !visible
            idleAfter = CACurrentMediaTime() + 0.5
            slot.seek(args["position"] as? Int ?? 0, serial: args["serial"] as? Int ?? 0)
        default: break
        }
        report()
    }

    func currentSlot(_ id: Int64) -> FeedSlot? {
        guard id == token, let active, current(active), !active.failed else { return nil }
        return active
    }

    func query(_ method: String, _ args: [String: Any], result: @escaping FlutterResult) {
        guard let id = (args["token"] as? NSNumber)?.int64Value,
              let slot = currentSlot(id), slot.first, visible,
              let output = slot.currentOutput else { result(nil); return }
        let reply: FlutterResult = { [weak self, weak slot, weak output] value in
            guard let self, let slot, let output, self.currentSlot(id) === slot,
                  slot.currentOutput === output else { result(nil); return }
            result(value)
        }
        switch method {
        case "position":
            reply(slot.positionMs)
        case "tracks":
            guard let menu = slot.trackMenu() else { reply(nil); return }
            menu.list { reply($0) }
        case "track":
            guard let type = args["type"] as? String else { reply(false); return }
            if type == "video" { discardStandby(rearm: true) }
            let key = args["key"] as? String
            let ok = slot.trackMenu()?.select(type: type, key: key) == true
            if ok && type == "video" { suppressStandby = key != nil }
            reply(ok)
        case "step", "reverse":
            discardStandby(rearm: true)
            let ok = method == "step" ? slot.step(args["direction"] as? Int ?? 0) :
                slot.reverse((args["speed"] as? NSNumber)?.floatValue ?? 1)
            if ok { didSeek(slot); report() }
            reply(ok)
        case "thumbnail":
            guard slot.seekable, !slot.reversing, let info = slot.info,
                  info.decodedPixels > 0, info.decodedPixels <= 1920 * 1088,
                  ["avc1", "avc3", "hvc1", "hev1"].contains(info.codec),
                  CACurrentMediaTime() >= blockedUntil, resources().allowsPreview,
                  let item = slot.player.currentItem,
                  let ms = (args["position"] as? NSNumber)?.int64Value else { reply(nil); return }
            if standby != nil {
                discardStandby(rearm: true)
                report()
            }
            let time = CMTime(value: max(0, ms), timescale: 1000)
            let size = max(32, min(512, args["size"] as? Int ?? 240))
            preview.request(item.asset, time: CMTimeMinimum(time, item.duration - CMTime(value: 1, timescale: 1000)),
                            size: size, reply: reply)
        default: reply(nil)
        }
    }

    func caption(_ slot: FeedSlot, _ text: String) {
        guard current(slot) else { return }
        emit(["token": token, "kind": "caption", "text": text])
    }

    func trim() {
        preview.cancel()
        blockedUntil = CACurrentMediaTime() + 60
        discardStandby()
        neighbors.removeAll()
        if let clip = active?.source?.clip { updateAssets(clip) }
        report()
    }

    func current(_ slot: FeedSlot) -> Bool {
        slot === active && !held && !closed
    }

    func changed(_ slot: FeedSlot) {
        if current(slot) || slot === standby { report() }
    }

    func didSeek(_ slot: FeedSlot) {
        guard current(slot), visible else { return }
        // A paused seek needs a few display ticks for its replacement pixel.
        idleAfter = CACurrentMediaTime() + 0.5
        display?.isPaused = false
    }

    func error(_ slot: FeedSlot, _ reason: EngineFailure) {
        guard !closed else { return }
        if slot === standby {
            discardStandby()
            if reason == .decoder { blockedUntil = CACurrentMediaTime() + 60 }
            report()
        } else if current(slot) {
            display?.isPaused = true
            discardStandby()
            let failedToken = token
            DispatchQueue.main.async { [weak self, weak slot] in
                guard let self, let slot, self.current(slot), self.token == failedToken else { return }
                let send: (EngineFailure) -> Void = { [weak self] issue in
                    guard let self, self.token == failedToken, !self.closed, !self.held else { return }
                    self.emit(["kind": "error", "token": failedToken, "failure": issue.rawValue])
                }
                if let url = slot.source?.clip.url, !url.isLocalMovie,
                   [.network, .corrupt, .unsupported].contains(reason) {
                    self.cache.checkStatus(url) { status in
                        if let status, [401, 403, 410].contains(status) { send(.expired) }
                        else if status == nil || (status ?? 0) >= 500 { send(.network) }
                        else { send(reason) }
                    }
                } else { send(reason) }
            }
        }
    }

    func interruption() {
        guard let active, current(active) else { return }
        active.pause()
        emit(["kind": "interrupted", "token": token])
    }

    private func preload(_ position: Int, job: Int) {
        guard !closed, !held, job == nextJob, position < neighbors.count else { return }
        let clip = neighbors[position]
        let prepared: (URL?) -> Void = { [weak self] file in
            guard let self, job == self.nextJob, !self.closed, !self.held else { return }
            let entry = self.assets[clip] ?? FeedAsset(clip, cachedFile: file)
            self.assets[clip] = entry
            entry.load { [weak self] _ in
                guard let self, job == self.nextJob, !self.closed, !self.held else { return }
                self.tryWarm()
                self.report()
                self.preload(position + 1, job: job)
            }
        }
        if assets[clip] == nil && !clip.url.isLocalMovie && position == 0 && !metered {
            cache.prefetch(clip.url, then: prepared)
        } else {
            prepared(cache.contains(clip.url))
        }
    }

    private func tryWarm() {
        guard !closed, !held, !warmTried, !preferenceSingle,
              let slot = active, !slot.failed, !slot.reversing, slot.phase == "playing",
              slot.first, slot.info?.warmable == true,
              let clip = neighbors.first, let entry = assets[clip],
              standby?.source?.clip != clip,
              standby == nil || CACurrentMediaTime() - changedAt >= reverseWindow,
              case let .success(info)? = entry.result, info.warmable, secondAllowed else { return }
        warmTried = true
        standbyStarted = CACurrentMediaTime()
        let next = standby ?? FeedSlot(registry: registrar.textures(), owner: self)
        standby = next
        next.load(entry, position: 0, warm: true)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let slot = active, current(slot), !slot.failed else { return }
        slot.tick(link.targetTimestamp)
        standby?.tick(link.targetTimestamp)
        if link.timestamp - lastReport < 0.24 { return }
        lastReport = link.timestamp
        if let next = standby, !secondAllowed ||
            (!next.first && link.timestamp - standbyStarted > 3) {
            discardStandby()
        }
        if visible && !preloading && slot.canPreload && link.timestamp - changedAt > 0.16 &&
            (slot.source?.asset.url.isLocalMovie == true ||
             slot.player.currentItem?.isPlaybackLikelyToKeepUp == true) {
            preloading = true
            preload(0, job: nextJob)
        }
        // A pause or short rebuffer can end after the asset callback.
        if preloading && !warmTried { tryWarm() }
        if slot.canSleep && link.timestamp >= idleAfter {
            // Replay can resume the same selection after a natural end.
            discardStandby(rearm: true)
            slot.armPausedPicture()
            display?.isPaused = true
        }
        report()
    }

    private func report() {
        guard let slot = active, current(slot), !slot.failed else { return }
        var data = slot.state
        data["kind"] = "state"
        data["token"] = token
        data["players"] = standby == nil ? 1 : 2
        data["warm"] = warmHit
        data["cached"] = cached
        data["preloaded"] = neighbors.compactMap { clip -> String? in
            if case .success? = assets[clip]?.result { return clip.id }
            return nil
        }
        if let next = standby, next.first, !next.failed {
            data["prepared"] = next.source?.clip.id
            data["preview"] = next.state.filter { ["texture", "width", "height", "rotation", "crop"].contains($0.key) }
        }
        emit(data)
    }

    private func discardStandby(rearm: Bool = false) {
        if rearm && standby != nil { warmTried = false }
        standby?.close()
        standby = nil
    }

    func close() {
        guard !closed else { return }
        closed = true
        preview.cancel()
        display?.invalidate()
        display = nil
        discardStandby()
        active?.close()
        active = nil
        assets.values.forEach { $0.cancel() }
        assets.removeAll()
        cache.close()
    }
}
