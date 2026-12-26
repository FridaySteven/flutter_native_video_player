import AVFoundation
import Flutter
import UIKit
import XCTest
@testable import flutter_native_video_player

final class RunnerTests: XCTestCase {
    func testAVCSizeCorrectionRequiresOneMatchingUnprotectedSampleTable() throws {
        func box(_ type: String, _ data: Data) -> Data {
            var count = UInt32(8 + data.count).bigEndian
            return withUnsafeBytes(of: &count) { Data($0) } + Data(type.utf8) + data
        }
        let config = Data([1, 66, 0, 31, 255])
        let size = CGSize(width: 710, height: 1100)
        var entry = Data(repeating: 0, count: 78)
        entry.replaceSubrange(24..<28, with: [2, 198, 4, 76])
        let description = box("avc1", entry + box("avcC", config))
        let table = box("stsd", Data([0, 0, 0, 0, 0, 0, 0, 1]) + description)
        let track = box("trak", box("mdia", box("minf", box("stbl", table))))
        let movie = box("moov", track)
        let offset = try XCTUnwrap(LocalMP4File.dimensionOffset(movie, config: config, size: size))
        XCTAssertEqual(movie[offset..<(offset + 4)], Data([2, 198, 4, 76]))
        XCTAssertNil(LocalMP4File.dimensionOffset(movie, config: Data([1]), size: size))
        XCTAssertNil(LocalMP4File.dimensionOffset(movie, config: config, size: .zero))
        for invalid in [box("moov", track + track), box("moov", box("mvex", Data()) + track),
                        box("moov", box("pssh", Data()) + track), box("moov", box("free", track)),
                        Data(movie.dropLast())] {
            XCTAssertNil(LocalMP4File.dimensionOffset(invalid, config: config, size: size))
        }
    }

    func testOffsetInAVCAndHEVCParameterSets() {
        // Generated 720 by 1104 inputs, with ten columns and four rows
        // of padding before the picture. The HEVC record contains escapes.
        let avc: [UInt8] = [0x67, 0x42, 0xc0, 0x1f, 0xda, 0x02, 0xd0, 0x22, 0xf3, 0x5f, 1, 16]
        let hevc: [UInt8] = [
            0x42, 1, 1, 1, 0x60, 0, 0, 3, 0, 0x90, 0, 0, 3, 0, 0, 3,
            0, 0x5d, 0xa0, 5, 0xa2, 0, 0x45, 0x19, 0xaf, 0x96
        ]
        for (bytes, isAVC) in [(avc, true), (hevc, false)] {
            XCTAssertEqual(SPSWindow.read(bytes, avc: isAVC)?.coded, CGSize(width: 720, height: 1104))
            XCTAssertEqual(SPSWindow.read(bytes, avc: isAVC)?.rect,
                           CGRect(x: 10, y: 4, width: 710, height: 1100))
            for n in 0...6 {
                XCTAssertNil(SPSWindow.read(Array(bytes.prefix(n)), avc: isAVC))
            }
            XCTAssertNil(SPSWindow.read([UInt8](repeating: 0, count: 128), avc: isAVC))
        }
    }

    func testPictureCropOnlyAppliesToPaddedOutput() throws {
        let encoded = CGSize(width: 720, height: 1104)
        let visible = CGRect(x: 0, y: 0, width: 706, height: 1096)
        let picture = try XCTUnwrap(PictureAperture(encoded: encoded, visible: visible, pixelAspect: 1))
        XCTAssertEqual(picture.aspect, 706.0 / 1096, accuracy: 0.00001)
        let rect = try XCTUnwrap(picture.crop(buffer: encoded))
        XCTAssertEqual(rect[0], 0)
        XCTAssertEqual(rect[1], 0)
        XCTAssertLessThan(rect[2], 706.0 / 720)
        XCTAssertLessThan(rect[3], 1096.0 / 1104)
        XCTAssertNil(picture.crop(buffer: visible.size))
        let horizontal = try XCTUnwrap(picture.crop(buffer: CGSize(width: 720, height: 1096)))
        XCTAssertEqual(horizontal, [0, 0, rect[2], 1])
        let vertical = try XCTUnwrap(picture.crop(buffer: CGSize(width: 706, height: 1104)))
        XCTAssertEqual(vertical, [0, 0, 1, rect[3]])
        XCTAssertNil(picture.crop(buffer: CGSize(width: 1280, height: 720)))
        XCTAssertNil(PictureAperture(encoded: encoded, visible: .zero, pixelAspect: 1))
        XCTAssertNil(PictureAperture(encoded: encoded, visible: visible, pixelAspect: .nan))
        XCTAssertNil(PictureAperture(encoded: encoded, visible: visible.offsetBy(dx: 32, dy: 0), pixelAspect: 1))
        let bottomPadding = CGRect(x: 0, y: 8, width: 706, height: 1096)
        XCTAssertEqual(PictureAperture.fromBuffer(encoded, clean: bottomPadding)?.visible, visible)
        XCTAssertNil(PictureAperture.fromBuffer(encoded, clean: CGRect(origin: .zero, size: encoded)))
        XCTAssertNil(PictureAperture.fromBuffer(encoded, clean: .zero))
    }

    @MainActor
    func testPausedPictureOnlyWakesForItsOwnPendingOutput() {
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        let other = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        var wakes = 0
        let request = PausedPicture(time: CMTime(value: 311500, timescale: 1000),
                                    output: output, localHEVCFrameRate: nil, ownsSelection: { true }) {
            wakes += 1
        }
        XCTAssertNil(request.startRecovery(at: 1))
        XCTAssertNil(request.startRecovery(at: 2))
        request.arm()
        request.outputMediaDataWillChange(other)
        XCTAssertEqual(wakes, 0)
        request.outputMediaDataWillChange(output)
        request.outputMediaDataWillChange(output)
        XCTAssertEqual(wakes, 1)
        request.arm()
        request.cancel()
        request.outputMediaDataWillChange(output)
        XCTAssertEqual(wakes, 1)
        XCTAssertNil(output.delegate)
    }

    @MainActor
    func testPausedHEVCPrerollAcceptsTheTargetOnceAndRejectsStaleOrEarlyPictures() throws {
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        let time = CMTime(value: 311713, timescale: 1000)
        let picture = PausedPicture(time: time, output: output,
                                    localHEVCFrameRate: 24, ownsSelection: { true }) {}
        let previous = CMTime(value: 547542, timescale: 1000)
        let earlier = CMTime(value: 145542, timescale: 1000)
        XCTAssertFalse(picture.accepts(previous, fresh: false))
        XCTAssertFalse(picture.accepts(earlier, fresh: false))
        XCTAssertNil(picture.startRecovery(at: 2))
        XCTAssertNil(picture.startRecovery(at: 2.025))
        let lead = try XCTUnwrap(picture.startRecovery(at: 2.06))
        XCTAssertEqual(lead.seconds, 311.38, accuracy: 0.001)
        XCTAssertTrue(picture.recovering)
        XCTAssertFalse(picture.accepts(lead, fresh: true))
        XCTAssertFalse(picture.accepts(CMTime(value: 311667, timescale: 1000), fresh: true))
        XCTAssertTrue(picture.accepts(CMTime(value: 311708, timescale: 1000), fresh: true))
        picture.finishRecovery()
        XCTAssertFalse(picture.recovering)
        XCTAssertFalse(picture.accepts(lead, fresh: true))
        XCTAssertNil(picture.startRecovery(at: 3))
        picture.cancel()
        XCTAssertFalse(picture.accepts(time, fresh: true))
    }

    @MainActor
    func testRevokedPausedSeekCannotPrimeOrWakeTheNextSelection() {
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        var active = true
        let time = CMTime(value: 750, timescale: 1000)
        let picture = PausedPicture(time: time, output: output, localHEVCFrameRate: 24,
                                    ownsSelection: { active }) { XCTFail("Obsolete seek woke player") }
        picture.arm()
        XCTAssertNil(picture.startRecovery(at: 5))
        active = false
        XCTAssertNil(picture.startRecovery(at: 5.1))
        XCTAssertFalse(picture.accepts(time, fresh: true))
        picture.outputMediaDataWillChange(output)
        picture.cancel()
    }

    func testMalformedHEVCRecordNeedsRepair() {
        var record = Data(repeating: 0, count: 23)
        XCTAssertTrue(VideoInfo.invalidHEVC(record))
        record[0] = 1
        XCTAssertTrue(VideoInfo.invalidHEVC(record))
        record[12] = 120
        XCTAssertFalse(VideoInfo.invalidHEVC(record))
        XCTAssertFalse(VideoInfo.invalidHEVC(nil))
        XCTAssertFalse(VideoInfo.invalidHEVC(Data([1, 2])))
    }

    func testSlowPrerollAddsBoundedClockLead() {
        XCTAssertEqual(VideoInfo.clockLead(preroll: 0.1), 0.12)
        XCTAssertEqual(VideoInfo.clockLead(preroll: 0.26), 0.18, accuracy: 0.001)
        XCTAssertEqual(VideoInfo.clockLead(preroll: 0.8), 0.25)
        XCTAssertEqual(VideoInfo.clockLead(preroll: .nan), 0.12)
    }

    func testTimeCorrectionIsLimitedToLateHighRateLargeAVC() {
        var info = VideoInfo(rotation: 0, fps: 30, warmable: false, codec: "avc1")
        XCTAssertFalse(info.isLate(clock: 0.4, picture: 0.3))
        XCTAssertFalse(info.needsTimeCorrection(clock: 1.3, lastPicture: 1, duration: 2.4))
        info.largeAVC = true
        XCTAssertTrue(info.isLate(clock: 0.4, picture: 0.3))
        XCTAssertFalse(info.isLate(clock: 0.35, picture: 0.3))
        XCTAssertFalse(info.isLate(clock: 1.1, picture: 1))
        XCTAssertFalse(info.isLate(clock: 0.4, picture: .nan))
        XCTAssertTrue(info.needsTimeCorrection(clock: 1.3, lastPicture: 1, duration: 2.4))
        XCTAssertFalse(info.needsTimeCorrection(clock: 1.25, lastPicture: 1, duration: 2.4))
        XCTAssertFalse(info.needsTimeCorrection(clock: 1.3, lastPicture: -1, duration: 2.4))
        XCTAssertFalse(info.needsTimeCorrection(clock: 1.3, lastPicture: 1, duration: .infinity))
        XCTAssertFalse(info.needsTimeCorrection(clock: 2.2, lastPicture: 1, duration: 2.4))
        let sparse = VideoInfo(rotation: 0, fps: 2, warmable: false,
                               codec: "avc1", largeAVC: true)
        XCTAssertFalse(sparse.isLate(clock: 0.7, picture: 0))
        XCTAssertFalse(sparse.needsTimeCorrection(clock: 1.4, lastPicture: 1, duration: 2.4))
    }

    func testLargePreloadWaitsForStableFrames() {
        var info = VideoInfo(rotation: 0, fps: 30, warmable: false, codec: "avc1")
        info.decodedPixels = 3840 * 2160
        XCTAssertTrue(info.allowsPreload(frames: 1, dropped: 0))
        info.decodedPixels = 7680 * 4320
        XCTAssertFalse(info.allowsPreload(frames: 23, dropped: 0))
        XCTAssertTrue(info.allowsPreload(frames: 24, dropped: 2))
        XCTAssertFalse(info.allowsPreload(frames: 24, dropped: 3))
        XCTAssertTrue(info.allowsPreload(frames: 40, dropped: 3))
    }

    func testLargePictureBudgetSeparatesPlaybackFromStandbyAdmission() {
        func budget(_ mib: Int) -> StandbyPolicy {
            StandbyPolicy(total: 4_000_000_000, available: mib * 1024 * 1024, lowPower: false,
                          thermal: .nominal, hardwareAVC: false)
        }
        XCTAssertTrue(budget(40).allowsPicture(1080 * 1920))
        XCTAssertFalse(budget(0).allowsPicture(3840 * 2160))
        XCTAssertFalse(budget(128).allowsPicture(2160 * 3840))
        XCTAssertTrue(budget(192).allowsPicture(3840 * 2160))
        XCTAssertFalse(budget(384).allowsPicture(7680 * 4320))
        XCTAssertTrue(budget(512).allowsPicture(7680 * 4320))
        XCTAssertFalse(budget(512).allowsPicture(.infinity))
    }

    func testOnlyHealthyConditionsAdmitStandby() {
        for mask in 0..<128 {
            let system = StandbyPolicy(
                total: mask & 2 == 0 ? 6_000_000_000 : 3_000_000_000,
                available: mask & 4 == 0 ? 900_000_000 : 0,
                lowPower: mask & 8 != 0,
                thermal: mask & 16 == 0 ? .nominal : .fair,
                hardwareAVC: mask & 64 == 0)
            let permitted = system.allows(single: mask & 1 != 0, coolingDown: mask & 32 != 0)
            XCTAssertEqual(permitted, mask == 0, "Unexpected standby decision for mask \(mask)")
        }
    }

    func testPreviewPreservesMemoryAndThermalHeadroom() {
        func budget(_ mib: Int, _ thermal: ProcessInfo.ThermalState) -> StandbyPolicy {
            StandbyPolicy(total: 3_000_000_000, available: mib * 1024 * 1024,
                          lowPower: false, thermal: thermal, hardwareAVC: true)
        }
        XCTAssertTrue(budget(64, .nominal).allowsPreview)
        XCTAssertTrue(budget(80, .fair).allowsPreview)
        XCTAssertFalse(budget(63, .nominal).allowsPreview)
        XCTAssertFalse(budget(512, .serious).allowsPreview)
        XCTAssertFalse(budget(512, .critical).allowsPreview)
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testBackgroundAudioPreservesNewHostMixingOptions() throws {
        let root = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }.compactMap { $0.rootViewController as? FlutterViewController }.first
        let registrar = try XCTUnwrap(root?.registrar(forPlugin: "AudioSessionTests"))
        let session = AVAudioSession.sharedInstance()
        let original = (session.category, session.mode, session.categoryOptions)
        defer { try? session.setCategory(original.0, mode: original.1, options: original.2) }
        let playing = expectation(description: "Audible video is playing")
        var confirmed = false
        let pool = FeedPool(registrar: registrar) { event in
            if !confirmed, event["phase"] as? String == "playing", event["texture"] != nil {
                confirmed = true
                playing.fulfill()
            }
        }
        defer { pool.close() }
        try pool.activate(["token": 1, "item": ["id": "test", "uri": "asset:///assets/portrait.mp4"],
                           "neighbors": [], "single": true, "volume": 0.001, "play": true])
        wait(for: [playing], timeout: 6)
        let controls = FeedSystemControls(slot: try XCTUnwrap(pool.currentSlot(1)),
                                          viewController: root) { _ in }
        defer { controls.close() }
        XCTAssertTrue(controls.background(true))
        try session.setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)
        XCTAssertTrue(controls.background(false))
        XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
    }

    @MainActor
    func testEarlySeeksAndPreviewOwnership() throws {
        let root = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }.compactMap { $0.rootViewController as? FlutterViewController }.first
        let registrar = try XCTUnwrap(root?.registrar(forPlugin: "ControllerPoolTests"))
        let ready = expectation(description: "Latest requested position presented")
        var completed = false
        let pool = FeedPool(registrar: registrar) { event in
            XCTAssertNotEqual(event["kind"] as? String, "error", "\(event)")
            if !completed, event["texture"] != nil, event["seekSerial"] as? Int == 2 {
                completed = true
                XCTAssertEqual(event["position"] as? Int, 900)
                ready.fulfill()
            }
        }
        defer { pool.close() }
        try pool.activate(["token": 7, "item": ["id": "test", "uri": "asset:///assets/controls.mp4"],
                           "neighbors": [], "single": true, "volume": 0, "play": false])
        pool.control("seek", ["token": 7, "serial": 1, "position": 200])
        pool.control("seek", ["token": 7, "serial": 2, "position": 900])
        wait(for: [ready], timeout: 6)
        let clock = expectation(description: "Only the selected output can report its clock")
        clock.expectedFulfillmentCount = 2
        pool.query("position", ["token": 7]) {
            XCTAssertEqual($0 as? Int, 900)
            clock.fulfill()
        }
        pool.query("position", ["token": 6]) {
            XCTAssertNil($0)
            clock.fulfill()
        }
        wait(for: [clock], timeout: 1)
        let refused = expectation(description: "No stale or unsafe results")
        refused.expectedFulfillmentCount = 4
        pool.query("step", ["token": 6, "direction": 1]) {
            XCTAssertNil($0)
            refused.fulfill()
        }
        pool.query("step", ["token": 7, "direction": Int.min]) {
            XCTAssertEqual($0 as? Bool, false)
            refused.fulfill()
        }
        let request = ["token": 7, "position": 700, "size": 64]
        pool.query("thumbnail", request) { XCTAssertNil($0); refused.fulfill() }
        pool.trim()
        pool.query("thumbnail", request) { XCTAssertNil($0); refused.fulfill() }
        wait(for: [refused], timeout: 3)
        XCTAssertNotNil(pool.currentSlot(7)?.currentOutput)
    }

    @MainActor
    func testIdlePausedSeeksReplaceThePictureWithoutRestartingPlayback() throws {
        let root = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }.compactMap { $0.rootViewController as? FlutterViewController }.first
        let registrar = try XCTUnwrap(root?.registrar(forPlugin: "PausedSeekTests"))
        var observe: (([String: Any]) -> Void)?
        let pool = FeedPool(registrar: registrar) { event in
            XCTAssertNotEqual(event["kind"] as? String, "error", "\(event)")
            observe?(event)
        }
        defer { pool.close() }
        let ready = expectation(description: "Initial paused frame")
        observe = { event in
            if event["texture"] != nil { observe = nil; ready.fulfill() }
        }
        try pool.activate(["token": 9, "item": ["id": "paused", "uri": "asset:///assets/controls.mp4"],
                           "neighbors": [], "single": true, "volume": 0, "play": false])
        wait(for: [ready], timeout: 8)
        let slot = try XCTUnwrap(pool.currentSlot(9))
        let output = try XCTUnwrap(slot.currentOutput)
        for (i, target) in [2700, 750, 1600, 2548, 713].enumerated() {
            let next = expectation(description: "New paused frame at \(target)")
            let count = try XCTUnwrap(slot.state["frames"] as? Int)
            let serial = i + 1
            observe = { event in
                if event["seekSerial"] as? Int == serial && (event["frames"] as? Int ?? 0) > count {
                    observe = nil
                    XCTAssertEqual(event["phase"] as? String, "paused")
                    XCTAssertEqual(event["position"] as? Int, target)
                    XCTAssertTrue(pool.currentSlot(9)?.currentOutput === output)
                    next.fulfill()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                pool.control("seek", ["token": 9, "serial": serial, "position": target])
            }
            wait(for: [next], timeout: 8)
        }
    }

    /// The simulator normally declines standby. Model an eligible device for
    /// this test only, keeping actual AVPlayers and Flutter texture handling.
    @MainActor
    func testStandbyPromotionReversalAndPressure() throws {
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .compactMap { $0.rootViewController as? FlutterViewController }
            .first
        let registrar = try XCTUnwrap(root?.registrar(forPlugin: "StandbyPoolTests"))
        var available = 900_000_000
        var latest = [String: Any]()
        var observe: (([String: Any]) -> Void)?
        let pool = FeedPool(registrar: registrar, resources: {
            StandbyPolicy(total: 6_000_000_000, available: available, lowPower: false,
                          thermal: .nominal, hardwareAVC: true)
        }) { event in
            XCTAssertNotEqual(event["kind"] as? String, "error", "\(event)")
            latest = event
            observe?(event)
        }
        defer { pool.close() }
        func until(_ label: String, _ predicate: @escaping ([String: Any]) -> Bool) {
            if predicate(latest) { return }
            let ready = expectation(description: label)
            observe = { event in
                if predicate(event) { observe = nil; ready.fulfill() }
            }
            wait(for: [ready], timeout: 6)
            observe = nil
        }
        func item(_ name: String) -> [String: String] {
            ["id": name, "uri": "asset:///assets/\(name).mp4"]
        }
        var token = 0
        func select(_ name: String, neighbors: [String], position: Int = 0, resume: Int? = nil) throws {
            token += 1
            var args: [String: Any] = ["token": token, "item": item(name), "neighbors": neighbors.map(item),
                                       "volume": 0, "play": true, "single": false, "loop": true,
                                       "position": position]
            args["resumeToken"] = resume
            try pool.activate(args)
        }
        try select("portrait", neighbors: ["landscape", "square"])
        until("next frame loaded") {
            $0["prepared"] as? String == "landscape" && ($0["position"] as? Int ?? 0) >= 500
        }
        let savedPosition = try XCTUnwrap(latest["position"] as? Int)
        let savedToken = token
        let first = try XCTUnwrap(latest["texture"] as? Int64)
        let preview = try XCTUnwrap(latest["preview"] as? [String: Any])
        let second = try XCTUnwrap(preview["texture"] as? Int64)
        XCTAssertNotEqual(first, second)
        pool.control("hold", ["token": token])
        try select("landscape", neighbors: ["portrait"])
        XCTAssertEqual(latest["texture"] as? Int64, second)
        XCTAssertEqual(latest["prepared"] as? String, "portrait")
        pool.control("window", ["token": token, "neighbors": ["square", "portrait"].map(item)])
        XCTAssertEqual(latest["prepared"] as? String, "portrait")
        pool.control("hold", ["token": token])
        try select("portrait", neighbors: ["landscape"], position: savedPosition, resume: savedToken)
        XCTAssertEqual(latest["warm"] as? Bool, true)
        XCTAssertEqual(latest["texture"] as? Int64, first)
        XCTAssertGreaterThanOrEqual(latest["position"] as? Int ?? 0, savedPosition)
        try select("landscape", neighbors: ["square", "portrait"])
        until("reverse slot recycled for the next clip") { $0["prepared"] as? String == "square" }
        for step in 0..<100 {
            let toSquare = step.isMultiple(of: 2)
            try select(toSquare ? "square" : "landscape",
                       neighbors: [toSquare ? "landscape" : "square"])
            XCTAssertEqual(latest["warm"] as? Bool, true)
            XCTAssertEqual(latest["players"] as? Int, 2)
            XCTAssertEqual(latest["texture"] as? Int64, toSquare ? first : second)
            XCTAssertEqual(latest["width"] as? Int, toSquare ? 400 : 640)
        }
        pool.control("pause", ["token": token])
        XCTAssertEqual(latest["players"] as? Int, 1)
        let image = expectation(description: "Paused preview")
        pool.query("thumbnail", ["token": token, "position": 1000, "size": 120]) { result in
            XCTAssertTrue(result is FlutterStandardTypedData)
            image.fulfill()
        }
        wait(for: [image], timeout: 5)
        pool.control("play", ["token": token])
        until("resume re-admits standby after a preview") { $0["prepared"] as? String == "square" }
        XCTAssertEqual(latest["texture"] as? Int64, second)
        XCTAssertEqual(latest["players"] as? Int, 2)
        let duration = try XCTUnwrap(latest["duration"] as? Int)
        pool.control("loop", ["token": token, "loop": false])
        pool.control("seek", ["token": token, "position": duration - 600])
        until("end releases the standby") {
            $0["phase"] as? String == "ended" && $0["players"] as? Int == 1
        }
        pool.control("play", ["token": token])
        until("replay restores standby") { $0["prepared"] as? String == "square" }
        XCTAssertEqual(latest["texture"] as? Int64, second)
        XCTAssertEqual(latest["players"] as? Int, 2)
        available = 128 * 1024 * 1024
        until("pressure removes spare and active video progresses") {
            $0["players"] as? Int == 1 && ($0["frames"] as? Int ?? 0) > 10
        }
        XCTAssertNil(latest["preview"])
        XCTAssertEqual(latest["texture"] as? Int64, second)
    }
    #endif

    func testNonSquarePixelsAndRotation() {
        let size = VideoInfo.displaySize(CGSize(width: 720, height: 480),
            encodedWidth: 720, encodedHeight: 480, aspect: 4.0 / 3.0, rotation: 90)
        XCTAssertEqual(size.0, 480)
        XCTAssertEqual(size.1, 640)
    }

    func testNoPictureGuardUsesAVCProfileAndTheFirstVideoSegment() {
        for profile in [110, 122, 244] {
            XCTAssertTrue(VideoInfo.monitorAVC(Data([1, UInt8(profile), 0, 31])))
        }
        for profile in [66, 77, 100] {
            XCTAssertFalse(VideoInfo.monitorAVC(Data([1, UInt8(profile), 0, 31])))
        }
        XCTAssertFalse(VideoInfo.monitorAVC(nil))
        XCTAssertFalse(VideoInfo.monitorAVC(Data([1, 110])))
        XCTAssertFalse(VideoInfo.monitorAVC(Data([0, 122, 0, 31])))
        XCTAssertEqual(VideoInfo.pictureDeadline(start: 2, fps: 30), 2.6)
        XCTAssertEqual(VideoInfo.pictureDeadline(start: 0, fps: 2), 3)
        XCTAssertNil(VideoInfo.pictureDeadline(start: .nan, fps: 24))
        XCTAssertNil(VideoInfo.pictureDeadline(start: 0, fps: 0))
    }

    func testScheduledStartIsLimitedToLargeStandardRateAVC() {
        let large = CGSize(width: 7680, height: 4320)
        XCTAssertTrue(VideoInfo.needsScheduledStart(size: large, codec: kCMVideoCodecType_H264, fps: 30))
        XCTAssertFalse(VideoInfo.needsScheduledStart(size: large, codec: kCMVideoCodecType_HEVC, fps: 30))
        XCTAssertFalse(VideoInfo.needsScheduledStart(size: large, codec: kCMVideoCodecType_H264, fps: 60))
        XCTAssertFalse(VideoInfo.needsScheduledStart(size: large, codec: kCMVideoCodecType_H264, fps: .nan))
        XCTAssertFalse(VideoInfo.needsScheduledStart(size: CGSize(width: 2160, height: 3840),
            codec: kCMVideoCodecType_H264, fps: 30))
    }

    func testInvalidMetadataUsesActualBufferSize() {
        let size = VideoInfo.displaySize(CGSize(width: CGFloat.nan, height: 0),
            encodedWidth: 270, encodedHeight: 480, aspect: .infinity, rotation: 0)
        XCTAssertEqual(size.0, 270)
        XCTAssertEqual(size.1, 480)
    }

    func testErrorClassification() {
        XCTAssertEqual(EngineFailure.classify(AVError(.decoderTemporarilyUnavailable), remote: false), .decoder)
        XCTAssertEqual(EngineFailure.classify(AVError(.fileFormatNotRecognized), remote: false), .unsupported)
        XCTAssertEqual(EngineFailure.classify(URLError(.timedOut), remote: true), .network)
        XCTAssertEqual(EngineFailure.classify(URLError(.userAuthenticationRequired), remote: true), .expired)
    }
}
