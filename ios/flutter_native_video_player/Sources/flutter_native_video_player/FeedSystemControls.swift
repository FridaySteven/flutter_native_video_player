import AVFoundation
import AVKit
import Flutter
import MediaPlayer
import UIKit

/// AVKit resolves the scene and transition frame from a layer-backed view.
private final class PictureSourceView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// Owns only the current selection's OS integration. Flutter continues to
/// draw the in-app surface, gestures and captions. PiP uses the same AVPlayer.
final class FeedSystemControls: NSObject, AVPictureInPictureControllerDelegate {
    private weak var slot: FeedSlot?
    private weak var viewController: UIViewController?
    private let emit: ([String: Any]) -> Void
    private var pip: AVPictureInPictureController?
    private var sourceView: PictureSourceView?
    private var observingRate: NSKeyValueObservation?
    private var reply: FlutterResult?
    private var active = false
    private var starting = false
    private var audio = false
    private var closed = false
    private var suppressed = false
    private var original: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var playbackOptions: AVAudioSession.CategoryOptions = []
    private var commands: [(MPRemoteCommand, Any)] = []

    init(slot: FeedSlot, viewController: UIViewController?, emit: @escaping ([String: Any]) -> Void) {
        self.slot = slot
        self.viewController = viewController
        self.emit = emit
    }

    private var configured: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("audio") == true
    }

    var supportsPip: Bool {
        configured && AVPictureInPictureController.isPictureInPictureSupported() &&
            viewController?.viewIfLoaded?.window != nil
    }

    private func enablePlayback() -> Bool {
        guard configured, let slot, !closed else { return false }
        if original != nil { return true }
        let session = AVAudioSession.sharedInstance()
        let previous = (session.category, session.mode, session.categoryOptions)
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
            original = previous
            playbackOptions = session.categoryOptions
            if #available(iOS 15, *) {
                slot.player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            }
            return true
        } catch {
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
            return false
        }
    }

    private func restoreIfIdle() {
        guard !audio, pip == nil, let previous = original else { return }
        original = nil
        if #available(iOS 15, *) { slot?.player.audiovisualBackgroundPlaybackPolicy = .automatic }
        let session = AVAudioSession.sharedInstance()
        // Leave a host change made during playback alone.
        if session.category == .playback && session.mode == .moviePlayback &&
            session.categoryOptions == playbackOptions {
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
        }
    }

    func background(_ enabled: Bool) -> Bool {
        if enabled == audio { return true }
        if enabled {
            guard let slot, slot.phase == "playing", !slot.player.isMuted, !slot.reversing,
                  enablePlayback() else { return false }
            audio = true
            let center = MPRemoteCommandCenter.shared()
            for (command, name) in [(center.playCommand, "play"), (center.pauseCommand, "pause"),
                                    (center.stopCommand, "stop")] {
                let handle = command.addTarget { [weak self] _ in
                    DispatchQueue.main.async {
                        guard let self, self.audio, !self.closed else { return }
                        self.emit(["kind": "remote", "command": name])
                    }
                    return .success
                }
                commands.append((command, handle))
            }
        } else {
            audio = false
            for (command, handle) in commands { command.removeTarget(handle) }
            commands.removeAll()
            restoreIfIdle()
        }
        return true
    }

    func enter(_ reply: @escaping FlutterResult) {
        guard supportsPip, pip == nil, let slot, slot.first, !slot.reversing,
              let window = viewController?.viewIfLoaded?.window, enablePlayback() else {
            reply(false)
            return
        }
        let host = PictureSourceView(frame: window.bounds)
        host.isUserInteractionEnabled = false
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let source = host.playerLayer
        source.player = slot.player
        source.videoGravity = .resizeAspect
        // A source layer in the same scene is required by AVKit. It is
        // behind the Flutter content and never supplies in-app controls.
        window.insertSubview(host, at: 0)
        sourceView = host
        suppressed = slot.currentOutput?.suppressesPlayerRendering ?? false
        slot.currentOutput?.suppressesPlayerRendering = false
        self.reply = reply
        guard let controller = AVPictureInPictureController(playerLayer: source) else {
            finish()
            return
        }
        pip = controller
        controller.delegate = self
        startWhenReady(controller)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak controller] in
            guard let self, let controller, self.pip === controller, !self.active else { return }
            self.finish()
        }
    }

    private func startWhenReady(_ controller: AVPictureInPictureController) {
        guard controller === pip, !closed, !starting, !active else { return }
        if sourceView?.playerLayer.isReadyForDisplay == true && controller.isPictureInPicturePossible {
            starting = true
            controller.startPictureInPicture()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) { [weak self, weak controller] in
                if let controller { self?.startWhenReady(controller) }
            }
        }
    }

    func exit() -> Bool {
        guard let pip else { return false }
        if active { pip.stopPictureInPicture() } else { finish() }
        return true
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pip, !closed else { return }
        active = true
        let callback = reply
        reply = nil
        emit(["kind": "pip", "active": true])
        callback?(true)
        observingRate = slot?.player.observe(\.rate, options: [.new]) { [weak self] player, _ in
            DispatchQueue.main.async {
                guard let self, self.active, let slot = self.slot, slot.player === player,
                      !slot.failed, let command = slot.externalTransport else { return }
                self.emit(["kind": "remote", "command": command])
            }
        }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        if controller === pip { finish() }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        if controller === pip { finish() }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
        completion(controller === pip && viewController?.viewIfLoaded?.window != nil)
    }

    private func finish() {
        observingRate = nil
        pip?.delegate = nil
        if pip?.isPictureInPictureActive == true { pip?.stopPictureInPicture() }
        pip = nil
        sourceView?.playerLayer.player = nil
        sourceView?.removeFromSuperview()
        if sourceView != nil { slot?.currentOutput?.suppressesPlayerRendering = suppressed }
        sourceView = nil
        starting = false
        restoreIfIdle()
        let callback = reply
        reply = nil
        callback?(false)
        if active && !closed { emit(["kind": "pip", "active": false]) }
        active = false
    }

    func close() {
        closed = true
        _ = background(false)
        finish()
    }
}
