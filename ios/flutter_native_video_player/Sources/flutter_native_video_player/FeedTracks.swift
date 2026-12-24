import AVFoundation
import Flutter

/// Lazily inspect the active item. Track menus and captions are Flutter UI.
final class FeedTracks: NSObject, AVPlayerItemLegibleOutputPushDelegate, @unchecked Sendable {
    private enum Choice {
        case option(AVMediaSelectionGroup, AVMediaSelectionOption)
        case track(AVPlayerItemTrack)
        case limit(CGSize, Double)
    }

    private weak var item: AVPlayerItem?
    private var choices: [String: Choice] = [:]
    private var legible: AVPlayerItemLegibleOutput?
    private var selected: [String: String] = [:]
    private var originalAudio: [AVPlayerItemTrack]?
    private let caption: (String) -> Void

    init(_ item: AVPlayerItem, caption: @escaping (String) -> Void) {
        self.item = item
        self.caption = caption
    }

    func list(_ reply: @escaping ([[String: Any]]?) -> Void) {
        guard let item, let asset = item.asset as? AVURLAsset else { reply(nil); return }
        var keys = ["availableMediaCharacteristicsWithMediaSelectionOptions"]
        if #available(iOS 15, *), asset.url.pathExtension.lowercased() == "m3u8" {
            keys.append("variants")
        }
        asset.loadValuesAsynchronously(forKeys: keys) { [weak self, weak item] in
            DispatchQueue.main.async {
                guard let self, let item, self.item === item else { reply(nil); return }
                reply(self.describe(item, asset))
            }
        }
    }

    private func describe(_ item: AVPlayerItem, _ asset: AVURLAsset) -> [[String: Any]] {
        var result = [[String: Any]]()
        choices.removeAll()
        for (type, characteristic) in [("audio", AVMediaCharacteristic.audible), ("subtitle", .legible)] {
            let group = asset.statusOfValue(forKey: "availableMediaCharacteristicsWithMediaSelectionOptions",
                                             error: nil) == .loaded
                ? asset.mediaSelectionGroup(forMediaCharacteristic: characteristic) : nil
            if let group, !group.options.isEmpty {
                let current = item.currentMediaSelection.selectedMediaOption(in: group)
                for (index, option) in group.options.prefix(48).enumerated() where option.isPlayable {
                    // For tx3g AVFoundation can synthesize a second forced-only
                    // view of a language. The full track includes those cues.
                    if type == "subtitle", option.hasMediaCharacteristic(.containsOnlyForcedSubtitles),
                       group.options.contains(where: {
                           $0.locale == option.locale && !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
                       }) { continue }
                    let key = "\(type):group:\(index)"
                    choices[key] = .option(group, option)
                    var row: [String: Any] = [
                        "key": key, "type": type, "label": String(option.displayName.prefix(128)),
                        "selected": type == "subtitle" ? selected[type] == key : option == current
                    ]
                    row["language"] = option.extendedLanguageTag ?? option.locale?.identifier
                    result.append(row)
                }
            } else {
                // Some local containers expose parallel tracks without a group.
                for track in item.tracks.prefix(64) {
                    guard let source = track.assetTrack else { continue }
                    let audio = type == "audio"
                    guard audio ? source.mediaType == .audio :
                        [.text, .subtitle, .closedCaption].contains(source.mediaType) else { continue }
                    let key = "\(type):track:\(source.trackID)"
                    choices[key] = .track(track)
                    let language = source.extendedLanguageTag ?? source.languageCode
                    var row: [String: Any] = [
                        "key": key, "type": type, "label": language ?? "\(type) \(source.trackID)",
                        "selected": audio ? track.isEnabled : selected[type] == key
                    ]
                    row["language"] = language
                    result.append(row)
                }
            }
        }
        if #available(iOS 15, *), asset.url.pathExtension.lowercased() == "m3u8",
           asset.statusOfValue(forKey: "variants", error: nil) == .loaded, asset.variants.count > 1 {
            for variant in asset.variants.prefix(64) {
                guard let size = variant.videoAttributes?.presentationSize,
                      size.width > 0, size.height > 0, max(size.width, size.height) < 100_000,
                      let peak = variant.peakBitRate, peak.isFinite, peak > 0, peak < 1e12,
                      StandbyPolicy.current().allowsPicture(Double(size.width * size.height)) else { continue }
                let rate = Int(peak.rounded())
                let key = "video:\(Int(size.width)):\(Int(size.height)):\(rate)"
                guard choices[key] == nil else { continue }
                choices[key] = .limit(size, peak)
                result.append(["key": key, "type": "video", "label": "\(Int(size.width)) × \(Int(size.height))",
                               "width": Int(size.width), "height": Int(size.height), "bitrate": rate,
                               "limit": true, "selected": selected["video"] == key])
            }
        }
        return result
    }

    func select(type: String, key: String?) -> Bool {
        guard let item, ["video", "audio", "subtitle"].contains(type) else { return false }
        let value = key.flatMap { choices[$0] }
        if let key, (!key.hasPrefix(type + ":") || value == nil) { return false }
        if type == "video" {
            if case let .limit(size, rate) = value {
                guard StandbyPolicy.current().allowsPicture(Double(size.width * size.height)) else { return false }
                item.preferredMaximumResolution = size
                item.preferredPeakBitRate = rate
            } else {
                item.preferredMaximumResolution = .zero
                item.preferredPeakBitRate = 0
            }
        } else {
            if type == "subtitle" && key != nil { attach() }
            let options = choices.filter { $0.key.hasPrefix(type + ":") }.map(\.value)
            if case let .option(group, option) = value {
                if type == "subtitle" && canRefresh(item, group) { item.select(nil, in: group) }
                item.select(option, in: group)
            } else if case let .option(group, _) = options.first {
                if type == "audio" { item.selectMediaOptionAutomatically(in: group) }
                else if group.allowsEmptySelection { item.select(nil, in: group) }
            } else {
                let tracks = options.compactMap { choice -> AVPlayerItemTrack? in
                    if case let .track(track) = choice { return track }
                    return nil
                }
                if type == "audio" && originalAudio == nil { originalAudio = tracks.filter(\.isEnabled) }
                for track in tracks {
                    if case let .track(target) = value { track.isEnabled = track === target }
                    else { track.isEnabled = type == "audio" && originalAudio?.contains(track) == true }
                }
            }
        }
        selected[type] = key
        return true
    }

    // After changing audio while paused, AVPlayer can keep the previous
    // legible selection's interval and deliver only the *next* cue. A seek
    // inside a cue can do the same, even though Flutter cleared its old text.
    // Re-select only the explicit local text option. Leave HLS selection alone.
    private func canRefresh(_ item: AVPlayerItem, _ group: AVMediaSelectionGroup) -> Bool {
        guard group.allowsEmptySelection, let url = (item.asset as? AVURLAsset)?.url else { return false }
        return url.isLocalMovie && url.pathExtension.lowercased() != "m3u8"
    }

    func refreshCaption() {
        guard let item, let key = selected["subtitle"],
              case let .option(group, option) = choices[key], canRefresh(item, group) else { return }
        item.select(nil, in: group)
        item.select(option, in: group)
    }

    func attach() {
        guard let item, legible == nil else { return }
        let output = AVPlayerItemLegibleOutput()
        output.suppressesPlayerRendering = true
        output.setDelegate(self, queue: .main)
        item.add(output)
        legible = output
    }

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
        guard output === legible, selected["subtitle"] != nil else { return }
        caption(String(strings.prefix(16).map { String($0.string.prefix(2048)) }
            .joined(separator: "\n").prefix(4096)))
    }

    private func removeOutput() {
        if let legible {
            legible.setDelegate(nil, queue: nil)
            item?.remove(legible)
        }
        legible = nil
    }

    func resetSelections() {
        for type in Array(selected.keys) { _ = select(type: type, key: nil) }
    }

    func close() {
        removeOutput()
        choices.removeAll()
        item = nil
    }
}
