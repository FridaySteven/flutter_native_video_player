import AVFoundation
import Flutter
import Network
import UIKit

public final class FlutterNativeVideoPlayerPlugin: NSObject, FlutterPlugin {
    private let registrar: FlutterPluginRegistrar
    private let channel: FlutterMethodChannel
    private let network = NWPathMonitor()
    private var pool: FeedPool?
    private var system: FeedSystemControls?
    private var lastToken: Int64 = 0
    private var metered = false
    private var offline = false
    private var notices: [NSObjectProtocol] = []

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = FlutterNativeVideoPlayerPlugin(registrar)
        registrar.addMethodCallDelegate(instance, channel: instance.channel)
        registrar.publish(instance)
    }

    private init(_ registrar: FlutterPluginRegistrar) {
        self.registrar = registrar
        channel = FlutterMethodChannel(name: "flutter_native_video_player",
                                       binaryMessenger: registrar.messenger())
        super.init()
        network.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.metered = path.isExpensive || path.isConstrained
            self.pool?.metered = self.metered
            if self.offline && path.status == .satisfied {
                self.channel.invokeMethod("event", arguments: ["kind": "online", "token": self.lastToken])
            }
            self.offline = path.status != .satisfied
        }
        network.start(queue: .main)
        let center = NotificationCenter.default
        notices.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { [weak self] _ in self?.pool?.trim() })
        notices.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] notice in
            if notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ==
                AVAudioSession.InterruptionType.began.rawValue {
                self?.pool?.interruption()
            }
        })
        notices.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main) { [weak self] notice in
            if notice.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ==
                AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                self?.pool?.interruption()
            }
        })
        notices.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil, queue: .main) { [weak self] _ in
            guard let self, self.pool != nil else { return }
            self.channel.invokeMethod("event", arguments: [
                "kind": "error", "token": self.lastToken, "failure": "decoder"
            ])
        })
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any], let id = args["token"] as? NSNumber else {
            result(FlutterError(code: "invalid", message: "Missing playback token", details: nil))
            return
        }
        switch call.method {
        case "resources":
            let attributes = try? FileManager.default.attributesOfFileSystem(forPath: NSTemporaryDirectory())
            let free = (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            let budget = StandbyPolicy.current()
            let hot = budget.thermal == .serious || budget.thermal == .critical
            let available = budget.headroom
            result(["freeBytes": free, "hot": hot, "availableMemory": available,
                    "constrained": hot || available < 64 * 1024 * 1024])
            return
        case "activate":
            closeSystem()
            lastToken = id.int64Value
            if pool == nil {
                pool = FeedPool(registrar: registrar) { [weak self] event in
                    self?.channel.invokeMethod("event", arguments: event)
                }
            }
            pool?.metered = metered
            do { try pool?.activate(args) }
            catch {
                let reason = (error as? EngineFailure) ?? .platform
                channel.invokeMethod("event", arguments: [
                    "kind": "error", "token": lastToken, "failure": reason.rawValue
                ])
            }
        case "release":
            closeSystem()
            pool?.close()
            pool = nil
        case "position", "tracks", "track", "step", "thumbnail", "reverse":
            guard let pool else { result(nil); return }
            pool.query(call.method, args, result: result)
            return
        case "backgroundAudio", "pipSupported", "enterPip", "exitPip":
            let token = id.int64Value
            guard let slot = pool?.currentSlot(token) else { result(false); return }
            let controls = system ?? FeedSystemControls(slot: slot, viewController: registrar.viewController) {
                [weak self, weak slot] event in
                guard let self, let slot, self.pool?.currentSlot(token) === slot else { return }
                var message = event
                message["token"] = token
                self.channel.invokeMethod("event", arguments: message)
            }
            system = controls
            switch call.method {
            case "enterPip": controls.enter(result)
            case "exitPip": result(controls.exit())
            case "pipSupported": result(controls.supportsPip)
            default: result(controls.background(args["enabled"] as? Bool == true))
            }
            return
        case "hold":
            if lastToken == id.int64Value { closeSystem() }
            pool?.control(call.method, args)
        case "window", "pause", "play", "volume", "speed", "trim", "seek", "loop", "visibility":
            pool?.control(call.method, args)
        default:
            result(FlutterMethodNotImplemented)
            return
        }
        result(nil)
    }

    private func closeSystem() {
        system?.close()
        system = nil
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        closeSystem()
        pool?.close()
        pool = nil
        network.cancel()
        notices.forEach(NotificationCenter.default.removeObserver)
        notices.removeAll()
    }
}
