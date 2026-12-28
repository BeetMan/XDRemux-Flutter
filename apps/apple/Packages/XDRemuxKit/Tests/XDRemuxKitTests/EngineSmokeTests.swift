import Foundation
import XCTest
@testable import XDRemuxKit
import XDRemuxCoreC
import XDRemuxModel

/// P0 acceptance (docs/plans/apple-native.md §3): the Swift wrapper reaches the
/// Rust core, releases what it allocates, and survives bad input. No private
/// photos are needed; conversions on real samples are opt-in via
/// `XDREMUX_SAMPLE_DIR`, like the Rust `local_samples` test.
final class EngineSmokeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdremux-kit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testCoreVersionMatchesCargoToml() throws {
        let cargo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // XDRemuxKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // XDRemuxKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // apple
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("xdremux/rust/Cargo.toml")
        let toml = try String(contentsOf: cargo, encoding: .utf8)
        let line = try XCTUnwrap(toml.split(separator: "\n").first { $0.hasPrefix("version") })
        let expected = line.split(separator: "\"")[1]
        XCTAssertEqual(XDRemuxEngine.coreVersion(), String(expected))
    }

    func testCodecCapabilitiesIsJSON() async throws {
        let report = try await XDRemuxEngine.shared.codecCapabilities()
        let object = try JSONSerialization.jsonObject(with: Data(report.raw.utf8))
        XCTAssertTrue(object is [String: Any], report.raw)
    }

    func testClassifyMissingFileDoesNotCrash() async throws {
        let result = try await XDRemuxEngine.shared.classify(path: tempDir.appendingPathComponent("missing.heic").path)
        XCTAssertNotNil(result.status)
        XCTAssertNil(result.hdrKind)
    }

    func testClassifyGarbageFile() async throws {
        let garbage = tempDir.appendingPathComponent("garbage.heic")
        try Data(repeating: 0x42, count: 4096).write(to: garbage)
        let result = try await XDRemuxEngine.shared.classify(path: garbage.path)
        XCTAssertNotNil(result.status)
        XCTAssertNil(result.family)
    }

    func testInspectMissingFileReportsFailure() async throws {
        let report = try await XDRemuxEngine.shared.inspect(path: tempDir.appendingPathComponent("missing.heic").path)
        XCTAssertFalse(report.success)
        XCTAssertNotNil(report.errorMessage)
        XCTAssertThrowsError(try report.checked())
    }

    /// Rust reports unreadable EXIF as an empty-but-successful details record
    /// (it is a summary, not a validation); a missing file is a failure.
    func testPhotoDetailsEnvelope() async throws {
        struct Envelope: Decodable { let success: Bool; let errorMessage: String? }
        let garbage = tempDir.appendingPathComponent("garbage.jpg")
        try Data(repeating: 0xFF, count: 64).write(to: garbage)
        let onGarbage: Envelope = try await XDRemuxEngine.shared.photoDetails(path: garbage.path).decode()
        XCTAssertTrue(onGarbage.success, onGarbage.errorMessage ?? "")

        let missing = try await XDRemuxEngine.shared.photoDetails(path: tempDir.appendingPathComponent("nope.jpg").path)
        XCTAssertThrowsError(try missing.checked())
    }

    func testConvertSamePathIsRefused() async throws {
        let garbage = tempDir.appendingPathComponent("same.heic")
        try Data(repeating: 0, count: 16).write(to: garbage)
        let report = try await XDRemuxEngine.shared.convert(
            input: garbage.path, output: garbage.path, config: ConversionConfig().rustConfig)
        XCTAssertFalse(report.success)
        XCTAssertNotNil(report.errorMessage)
    }

    func testProgressHandleRoundTrip() {
        let handle = xdremux_progress_begin()
        XCTAssertNotEqual(handle, 0)
        xdremux_progress_report(handle, 3, 10)
        let p = XDRemuxEngine.readProgress(handle)
        XCTAssertEqual(p.current, 3)
        XCTAssertEqual(p.total, 10)
        XCTAssertEqual(p.tileRatio, 0.3, accuracy: 1e-9)
        xdremux_progress_end(handle)
    }

    /// Leak / crash soak: 500 allocate-and-free cycles across the string and
    /// struct ownership paths. Run under Instruments Leaks for the P0 record.
    func testRepeatedCallsDoNotCrash() async throws {
        let garbage = tempDir.appendingPathComponent("soak.heic")
        try Data(repeating: 0x00, count: 1024).write(to: garbage)
        for _ in 0..<500 {
            _ = XDRemuxEngine.coreVersion()
            _ = try await XDRemuxEngine.shared.classify(path: garbage.path)
            _ = try await XDRemuxEngine.shared.inspect(path: garbage.path)
        }
    }

    /// Opt-in: converts the first .heic in `XDREMUX_SAMPLE_DIR` and verifies
    /// the output, with progress observed at least once.
    func testConvertRealSampleIfProvided() async throws {
        guard let dir = ProcessInfo.processInfo.environment["XDREMUX_SAMPLE_DIR"] else {
            throw XCTSkip("set XDREMUX_SAMPLE_DIR to a folder of ProXDR .heic files")
        }
        let inputs = try FileManager.default.contentsOfDirectory(atPath: dir)
            .filter { $0.lowercased().hasSuffix(".heic") }.sorted()
        let input = try XCTUnwrap(inputs.first, "no .heic in \(dir)")
        let output = tempDir.appendingPathComponent("out_iso.heic").path

        let seen = Seen()
        let report = try await XDRemuxEngine.shared.convert(
            input: (dir as NSString).appendingPathComponent(input),
            output: output,
            config: ConversionConfig().rustConfig,
            progress: { (_: ConversionProgress) in seen.mark() })
        try report.checked()
        XCTAssertTrue(seen.value)
        let ok = try await XDRemuxEngine.shared.verifyOutput(path: output)
        XCTAssertTrue(ok)
    }
}

extension EngineSmokeTests {
    /// Opt-in end-to-end through the model's `ConversionJob` with the real
    /// engine: temp output, verification, publish; the input's bytes are
    /// untouched (plan §3 P1 acceptance).
    func testConversionJobEndToEndIfSampleProvided() async throws {
        guard let dir = ProcessInfo.processInfo.environment["XDREMUX_SAMPLE_DIR"] else {
            throw XCTSkip("set XDREMUX_SAMPLE_DIR to a folder of ProXDR .heic files")
        }
        let inputs = try FileManager.default.contentsOfDirectory(atPath: dir)
            .filter { $0.lowercased().hasSuffix(".heic") }.sorted()
        let name = try XCTUnwrap(inputs.first, "no .heic in \(dir)")
        let input = tempDir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: dir).appendingPathComponent(name), to: input)
        let before = try Data(contentsOf: input)

        var config = ConversionConfig()
        config.outputMode = .apple
        let job = ConversionJob(backend: XDRemuxEngine.shared,
                                scratchRoot: tempDir.appendingPathComponent("scratch"),
                                outputRoot: tempDir.appendingPathComponent("out"))
        let product = try await job.run(input: input, config: config)
        XCTAssertEqual(product.outputURL.lastPathComponent, (name as NSString).deletingPathExtension + "_iso.heic")
        XCTAssertTrue(FileManager.default.fileExists(atPath: product.outputURL.path))
        XCTAssertEqual(try Data(contentsOf: input), before, "input bytes unchanged")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("scratch").path)
                       && (try? FileManager.default.contentsOfDirectory(atPath: tempDir.appendingPathComponent("scratch").path))?.isEmpty == false,
                       "scratch cleaned")
        let details: PhotoDetails = try await XDRemuxEngine.shared.decodedPhotoDetails(path: product.outputURL.path)
        XCTAssertTrue(details.success)
        XCTAssertNotNil(details.width)
    }
}

extension EngineSmokeTests {
    /// Opt-in: cancelling the task mid-conversion makes the core stop at its
    /// next tile (`xdremux_progress_cancel`); the call throws
    /// `CancellationError` well before a full conversion would finish.
    func testCancelStopsRealConversionIfSampleProvided() async throws {
        guard let dir = ProcessInfo.processInfo.environment["XDREMUX_SAMPLE_DIR"] else {
            throw XCTSkip("set XDREMUX_SAMPLE_DIR to a folder of ProXDR .heic files")
        }
        // The largest sample, so the gain-map tile loop is long enough to
        // be interrupted; a small LHDR file converts in under 300 ms.
        let inputs = try FileManager.default.contentsOfDirectory(atPath: dir)
            .filter { $0.lowercased().hasSuffix(".heic") }
            .map { (dir as NSString).appendingPathComponent($0) }
            .sorted { a, b in
                let sa = (try? FileManager.default.attributesOfItem(atPath: a)[.size] as? Int) ?? 0
                let sb = (try? FileManager.default.attributesOfItem(atPath: b)[.size] as? Int) ?? 0
                return sa > sb
            }
        let input = try XCTUnwrap(inputs.first)
        let output = tempDir.appendingPathComponent("cancelled_iso.heic").path
        let config = ConversionConfig().rustConfig
        let started = ContinuousClock.now
        let task = Task {
            try await XDRemuxEngine.shared.convert(input: input, output: output, config: config,
                                                   progress: { (_: ConversionProgress) in })
        }
        try await Task.sleep(for: .milliseconds(40))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        let elapsed = ContinuousClock.now - started
        XCTAssertLessThan(elapsed, .seconds(5), "core stopped promptly: \(elapsed)")
        try? FileManager.default.removeItem(atPath: output)
    }

    #if os(macOS)
    func testPortableStillJobAndModelReportIfProvided() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["XDREMUX_PORTABLE_MODELS_DIR"], let path = env["XDREMUX_PORTABLE_STILL"] else {
            throw XCTSkip("Set XDREMUX_PORTABLE_MODELS_DIR and XDREMUX_PORTABLE_STILL to a standard pack and ISO still")
        }
        let engine = XDRemuxEngine.shared
        let list = try await engine.modelsReport(directory: directory)
        XCTAssertTrue(try list.checked().decode(ModelInventory.self).profiles.contains { $0.name == "standard" })
        let checked = try await engine.modelsReport(directory: directory, profile: "standard")
        let verification = try checked.checked().decode(ModelVerification.self)
        XCTAssertTrue(verification.missingStylesRoles.isEmpty)
        XCTAssertTrue(verification.yuNetRan)
        let input = URL(fileURLWithPath: path)
        let job = ConversionJob(backend: engine, scratchRoot: tempDir, outputRoot: tempDir)
        var defaults = ConversionConfig()
        defaults.androidMotion = .init(target: .vivo, format: .jpeg)
        defaults.motionPhotoDefaultMode = .android
        var item = PhotoOptions(from: defaults)
        item.outputTarget = .appleHeic
        item.applePhotographicStyles3 = true
        item.inferenceBackend = "portable"
        item.modelsDir = directory
        item.modelProfile = "standard"
        let output = try await job.run(input: input, config: defaults.applying(item))
        XCTAssertEqual(output.outcome.styles3Inference, "portable")
        XCTAssertNil(output.outcome.androidMotion)
        let valid = try await engine.verifyStyles3Output(path: output.outputURL.path)
        XCTAssertTrue(valid)
        let admission = try await engine.outputAdmission(path: output.outputURL.path)
        XCTAssertNil(admission.reason(for: defaults.applying(item), sourceStyles: 3))
        let redo = try await job.run(input: output.outputURL, config: defaults.applying(item), sourceStyles: 3)
        XCTAssertEqual(redo.outcome.styles3Mode, "redo")
        let redoValid = try await engine.verifyStyles3Output(path: redo.outputURL.path)
        XCTAssertTrue(redoValid)
        let original = try Data(contentsOf: output.outputURL)
        let staged = tempDir.appendingPathComponent("\(UUID().uuidString)-\(input.lastPathComponent)")
        try FileManager.default.copyItem(at: input, to: staged)
        let imported = try await job.run(input: staged, sourceName: input.lastPathComponent, config: defaults.applying(item))
        XCTAssertNil(imported.config.grainSourceName)
        XCTAssertEqual(try Data(contentsOf: imported.outputURL), original)
        item.modelsDir = tempDir.appendingPathComponent("missing").path
        do {
            _ = try await job.run(input: input, config: defaults.applying(item))
            XCTFail("Missing weights must fail without replacing the Portable output")
        } catch is ConversionJobError {}
        XCTAssertEqual(try Data(contentsOf: output.outputURL), original)
    }
    #endif

    /// Styles 3 through the Apple conversion job must pass the structural check.
    func testStyles3EndToEndIfSampleProvided() async throws {
        guard let dir = ProcessInfo.processInfo.environment["XDREMUX_SAMPLE_DIR"] else {
            throw XCTSkip("set XDREMUX_SAMPLE_DIR to a folder of ProXDR .heic files")
        }
        let inputs = try FileManager.default.contentsOfDirectory(atPath: dir)
            .filter { $0.lowercased().hasSuffix(".heic") }.sorted()
        let name = try XCTUnwrap(inputs.first)
        let input = tempDir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: dir).appendingPathComponent(name), to: input)
        var config = ConversionConfig()
        config.outputMode = .apple
        config.applePhotographicStyles = true
        config.applePhotographicStyles3 = true
        let job = ConversionJob(backend: XDRemuxEngine.shared,
                                scratchRoot: tempDir.appendingPathComponent("scratch"),
                                outputRoot: tempDir.appendingPathComponent("out"))
        let product = try await job.run(input: input, config: config)
        let styled = try await XDRemuxEngine.shared.verifyStylesOutput(path: product.outputURL.path)
        XCTAssertTrue(styled, "styles scaffold present after PS3 injection")
        let plain = try await XDRemuxEngine.shared.verifyOutput(path: product.outputURL.path)
        XCTAssertTrue(plain)
    }
}

extension EngineSmokeTests {
    /// Huawei inspection is read-only and never throws on non-Huawei input:
    /// garbage yields a report with no Huawei markers, and an OPPO sample
    /// (opt-in) yields no policy input at all.
    func testHuaweiInspectIsReadOnlyAndNilForNonHuawei() async throws {
        let garbage = tempDir.appendingPathComponent("garbage.heic")
        try Data((0..<4096).map { _ in UInt8.random(in: 0...255) }).write(to: garbage)
        let report = try await XDRemuxEngine.shared.huaweiReport(path: garbage.path)
        XCTAssertNotEqual(report.isHuaweiHdr, true)
        XCTAssertNil(report.info)
        let jpegInfo = await XDRemuxEngine.shared.huaweiPhotoInfo(path: "/nowhere/x.jpg")
        XCTAssertNil(jpegInfo, "JPEG is never Huawei HDR")
        if let dir = ProcessInfo.processInfo.environment["XDREMUX_SAMPLE_DIR"],
           let name = try FileManager.default.contentsOfDirectory(atPath: dir).first(where: { $0.lowercased().hasSuffix(".heic") }) {
            let sample = URL(fileURLWithPath: dir).appendingPathComponent(name)
            let before = try Data(contentsOf: sample)
            let oppoInfo = await XDRemuxEngine.shared.huaweiPhotoInfo(path: sample.path)
            XCTAssertNil(oppoInfo)
            XCTAssertEqual(try Data(contentsOf: sample), before, "input untouched")
        }
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func mark() { lock.withLock { flag = true } }
}

extension EngineSmokeTests {
    /// A pair the core cannot verify is refused before anything at the
    /// destination moves: the still there stays, no MOV appears, the inputs
    /// are untouched.
    func testInvalidLivePhotoPairIsRefusedBeforeWriting() async throws {
        let staging = tempDir.appendingPathComponent("staging")
        let out = tempDir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let still = staging.appendingPathComponent("IMG_1.heic")
        let video = staging.appendingPathComponent("IMG_1.mov")
        try Data("not a paired still".utf8).write(to: still)
        try Data("not a paired movie".utf8).write(to: video)
        let published = out.appendingPathComponent("IMG_1_iso.heic")
        try Data("converted still".utf8).write(to: published)

        for replace in [true, false] {
            do {
                _ = try await XDRemuxEngine.shared.publishLivePhotoPairFiles(
                    still: still.path, video: video.path,
                    toStill: published.path, toVideo: out.appendingPathComponent("IMG_1_iso.mov").path,
                    replace: replace)
                XCTFail("expected the pair check to fail")
            } catch XDRemuxError.coreFailure(let message) {
                XCTAssertTrue(message?.contains("nothing was written") == true, message ?? "")
            }
        }
        XCTAssertEqual(try Data(contentsOf: published), Data("converted still".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), ["IMG_1_iso.heic"])
        XCTAssertEqual(try Data(contentsOf: still), Data("not a paired still".utf8))
        XCTAssertEqual(try Data(contentsOf: video), Data("not a paired movie".utf8))
    }

    /// The engine's `MotionPhotoBackend` reports core failures as plain
    /// messages, not `coreFailure(message: Optional(…))`.
    func testLivePhotoFailuresReachTheJobAsReadableMessages() async throws {
        let missing = tempDir.appendingPathComponent("missing.heic").path
        do {
            try await XDRemuxEngine.shared.publishLivePhotoPair(
                still: missing, video: missing + ".mov",
                toStill: tempDir.appendingPathComponent("a.heic").path,
                toVideo: tempDir.appendingPathComponent("a.mov").path, replace: false)
            XCTFail("expected failure")
        } catch ConversionJobError.livePhotoFailed(let message) {
            XCTAssertTrue(message?.hasPrefix("cannot read still") == true, message ?? "")
        }
    }

    /// The engine's other Motion Photo calls report core failures the same
    /// way: make as `livePhotoFailed`, split as `coreFailed`.
    func testMakeAndSplitFailuresReachTheJobAsReadableMessages() async throws {
        let missing = tempDir.appendingPathComponent("missing.jpg").path
        do {
            _ = try await XDRemuxEngine.shared.makeLivePhoto(
                source: missing, still: missing + ".heic",
                outputDirectory: tempDir.appendingPathComponent("live").path)
            XCTFail("expected failure")
        } catch ConversionJobError.livePhotoFailed(let message) {
            XCTAssertTrue(message?.hasPrefix("cannot read source") == true, message ?? "")
        }
        do {
            _ = try await XDRemuxEngine.shared.splitMotionPhotoVideos(
                path: missing, outputDirectory: tempDir.appendingPathComponent("split").path)
            XCTFail("expected failure")
        } catch ConversionJobError.coreFailed(let message) {
            XCTAssertTrue(message?.hasPrefix("cannot read photo") == true, message ?? "")
        }
    }

    func testInjectStyles3MissingFileFailsCleanly() async throws {
        let missing = tempDir.appendingPathComponent("missing.heic").path
        do {
            try await XDRemuxEngine.shared.injectStyles3(path: missing, grainSeed: 42)
            XCTFail("expected failure")
        } catch let err as XDRemuxError {
            if case .coreFailure(let msg) = err {
                XCTAssertTrue(msg?.contains("read input") == true, msg ?? "")
            } else {
                XCTFail("unexpected error: \(err)")
            }
        }
    }

    func testCoreErrorsDescribeThemselves() {
        XCTAssertEqual(XDRemuxError.coreFailure(message: "cannot read photo").localizedDescription, "cannot read photo")
        XCTAssertFalse(XDRemuxError.nullResult.localizedDescription.contains("XDRemuxError"))
        XCTAssertTrue(XDRemuxError.malformedReport("eof").localizedDescription.hasSuffix("eof"))
    }

    /// `.pvt` whole-bundle validation checks XML version-1 metadata.plist via the
    /// C ABI without changing `livePhotoPairValid` or repairing bytes in place.
    func testLivePhotoBundleMetadataValidation() async throws {
        let fm = FileManager.default
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // XDRemuxKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // XDRemuxKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // apple
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // repo root
        let sampleRoot = ProcessInfo.processInfo.environment["XDREMUX_PVT_SAMPLE_DIR"]
            .map { URL(fileURLWithPath: $0) }
            ?? repoRoot.appendingPathComponent("test-media/p0-2-verify/out")
        let sampleBundle = sampleRoot.appendingPathComponent("IMG_3715_iso.pvt")
        let samplePlist = sampleBundle.appendingPathComponent("metadata.plist")
        guard fm.fileExists(atPath: samplePlist.path) else {
            throw XCTSkip("IMG_3715_iso.pvt sample not present at \(samplePlist.path)")
        }
        let engine = XDRemuxEngine.shared
        for mode in ["valid", "version2", "truncated", "missing"] {
            let copy = tempDir.appendingPathComponent("\(mode).pvt")
            try fm.copyItem(at: sampleBundle, to: copy)
            let plist = copy.appendingPathComponent("metadata.plist")
            let original = try Data(contentsOf: samplePlist)
            switch mode {
            case "version2":
                let text = String(decoding: original, as: UTF8.self)
                    .replacingOccurrences(of: "<string>1</string>", with: "<string>2</string>")
                try Data(text.utf8).write(to: plist)
            case "truncated":
                let xml = String(decoding: original, as: UTF8.self)
                let cut = xml.range(of: "</key>")!.upperBound
                try Data(xml[xml.startIndex..<cut].utf8).write(to: plist)
            case "missing":
                try fm.removeItem(at: plist)
            default:
                break
            }
            let valid = try await engine.livePhotoBundleValid(bundle: copy.path)
            XCTAssertEqual(valid, mode == "valid", "mode=\(mode)")
            if mode == "missing" {
                XCTAssertFalse(fm.fileExists(atPath: plist.path))
            } else {
                let xml = String(decoding: original, as: UTF8.self)
                let expected: String
                switch mode {
                case "version2":
                    expected = xml.replacingOccurrences(of: "<string>1</string>", with: "<string>2</string>")
                case "truncated":
                    expected = String(xml[..<xml.range(of: "</key>")!.upperBound])
                default:
                    expected = xml
                }
                XCTAssertEqual(
                    try Data(contentsOf: plist), Data(expected.utf8),
                    "validator must not repair/alter plist bytes")
            }
            let heic = copy.appendingPathComponent("IMG_3715_iso.heic")
            let mov = copy.appendingPathComponent("IMG_3715_iso.mov")
            let pairValid = try await engine.livePhotoPairValid(still: heic.path, video: mov.path)
            XCTAssertTrue(pairValid, "pair check stays pair-only; mode=\(mode)")
        }
        let bogus = try await engine.livePhotoBundleValid(
            bundle: tempDir.appendingPathComponent("absent.pvt").path)
        XCTAssertFalse(bogus)
    }

    private func copyMotionPhotoSample() async throws -> URL {
        guard let dir = ProcessInfo.processInfo.environment["XDREMUX_MOTION_SAMPLE_DIR"] else {
            throw XCTSkip("set XDREMUX_MOTION_SAMPLE_DIR to a folder of OPPO Motion Photo .jpg files")
        }
        let candidates = try FileManager.default.contentsOfDirectory(atPath: dir)
            .filter { $0.lowercased().hasSuffix(".jpg") && !$0.contains("_iso") }.sorted()
        var picked: String?
        for name in candidates {
            let report = try await XDRemuxEngine.shared.motionPhotoReport(path: (dir as NSString).appendingPathComponent(name))
            if report.isMotionPhoto { picked = name; break }
        }
        let name = try XCTUnwrap(picked, "no Motion Photo in \(dir)")
        let input = tempDir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: dir).appendingPathComponent(name), to: input)
        return input
    }

    func testPerRunFieldsReachThePipelineButStayOutOfSettings() throws {
        var config = ConversionConfig()
        config.allowMotionFallback = true
        config.allowLossy = true
        let encoders = HEVCEncoders(available: ["system"], defaultName: "system")
        let accepted = try XDRemuxEngine.configJSON(config, encoders: encoders)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(accepted.utf8)) as? [String: Any])
        XCTAssertEqual(wire["allowMotionFallback"] as? Bool, true)
        XCTAssertEqual(wire["allowLossy"] as? Bool, true)
        let saved = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(ConversionConfig.self, from: saved), ConversionConfig())

        config = config.conversionRequest(motion: nil)
        config.outputTarget = .appleHeic
        config.applePhotographicStyles3 = true
        config.grainSourceName = "Original.HEIC"
        let staged = try XDRemuxEngine.configJSON(config, encoders: encoders)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(staged.utf8)) as? [String: Any])
        XCTAssertEqual(payload["grainSourceName"] as? String, "Original.HEIC")
        XCTAssertNil(payload["allowMotionFallback"])
        XCTAssertNil(payload["allowLossy"])
        XCTAssertNil(try JSONDecoder().decode(ConversionConfig.self, from: JSONEncoder().encode(config)).grainSourceName)
    }

    func testEmbeddedAndroidMotionReceiptMatchesPlanIfSampleProvided() async throws {
        let engine = XDRemuxEngine.shared
        let input = try await copyMotionPhotoSample()
        let source = try await engine.motionPhotoReport(path: input.path)
        var config = ConversionConfig()
        config.motionFormat = "source"
        for target in ["oppo", "vivo", "samsung", "huawei", "honor"] {
            config.androidMotionTarget = target
            let fallback = target == "huawei" || target == "honor"
            config.allowMotionFallback = false
            if fallback {
                let refused = try await engine.planOutput(path: input.path, config: config)
                XCTAssertEqual(refused.convertible, false)
                XCTAssertTrue(refused.convertError?.contains("--allow-fallback") == true)
                config.allowMotionFallback = true
            }
            let plan = try await engine.planOutput(path: input.path, config: config)
            let output = tempDir.appendingPathComponent(target).appendingPathComponent(try XCTUnwrap(plan.output?.fileName))
            let result = try await engine.convertPipeline(input: input.path, output: output.path, config: config)
            XCTAssertTrue(result.success, result.errorMessage ?? "")
            XCTAssertEqual(result.motion, plan.motion)
            let motion = try XCTUnwrap(result.motion)
            XCTAssertEqual(motion.target, target)
            XCTAssertEqual(motion.effectiveTarget, fallback ? "android-standard" : target)
            XCTAssertEqual(motion.requiresFallbackConfirmation, fallback)
            XCTAssertEqual(motion.layout, ["vivo": "vivo-combined", "oppo": "oppo"][target] ?? "android-standard")
            XCTAssertEqual(motion.vivoImageTime != nil, target == "vivo")
            XCTAssertEqual(result.lossy, false)
            let exported = try await engine.motionPhotoReport(path: output.path)
            XCTAssertTrue(exported.isMotionPhoto)
            XCTAssertEqual(exported.presentationTimestampUs, source.presentationTimestampUs)
        }
    }

    func testAndroidJobPublishesConfirmedSingleFileIfSampleProvided() async throws {
        guard let root = ProcessInfo.processInfo.environment["XDREMUX_ANDROID_MOTION_FIXTURES"] else {
            throw XCTSkip("Set XDREMUX_ANDROID_MOTION_FIXTURES to the Motion Photo samples")
        }
        let engine = XDRemuxEngine.shared
        let input = URL(fileURLWithPath: root).appendingPathComponent("samsung/heif-ultrahdr-01.heic")
        let job = ConversionJob(backend: engine, scratchRoot: tempDir, outputRoot: tempDir)
        var config = ConversionConfig()
        config.outputTarget = .appleHeic
        config.applePhotographicStyles3 = true
        config.inferenceBackend = "portable"
        config.gainMap444 = true
        config.skipExisting = false
        config.jpegQuality = 90
        for target in AndroidMotionTarget.allCases {
            config.androidMotion = .init(target: target, format: .jpeg)
            let plan = try await engine.planAndroidMotion(path: input.path, config: config)
            XCTAssertEqual(plan.requiresFallbackConfirmation, [.huawei, .honor].contains(target))
            XCTAssertTrue(plan.lossy)
            XCTAssertEqual(plan.jpegGainMap, true)
            XCTAssertEqual(plan.omittedResources, ["samsungSEF", "samsungAutoPlayVideo"])
            XCTAssertEqual(plan.jpegQuality, 90)
            let file = try await job.run(input: input, sourceName: "Gallery_MP.HEIC", config: config,
                                         motionMode: .android, confirmedMotion: plan)
            XCTAssertEqual(file.outcome.androidMotion, plan)
            XCTAssertEqual(file.config.outputContainer, .jpeg)
            XCTAssertNil(file.config.allowLossy)
            XCTAssertNil(file.config.allowMotionFallback)
            XCTAssertTrue(file.outputURL.lastPathComponent.hasSuffix("_MP.jpg"))
            XCTAssertEqual(file.allFiles, [file.outputURL])
            if #available(macOS 15, iOS 18, *) {
                XCTAssertTrue(ImageLoading.hasGainMap(at: file.outputURL), target.rawValue)
            }
            let actual = try await engine.motionPhotoReport(path: file.outputURL.path)
            XCTAssertTrue(actual.isMotionPhoto)
            XCTAssertEqual(actual.presentationTimestampUs.map(Int64.init), plan.presentationTimestampUs)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).count, 7)
    }

    func testAndroidReplacementIsLimitedToTheReviewedDestinationIfSampleProvided() async throws {
        guard let root = ProcessInfo.processInfo.environment["XDREMUX_ANDROID_MOTION_FIXTURES"] else {
            throw XCTSkip("Set XDREMUX_ANDROID_MOTION_FIXTURES to the Motion Photo samples")
        }
        let input = URL(fileURLWithPath: root).appendingPathComponent("samsung/heif-ultrahdr-01.heic")
        let job = ConversionJob(backend: XDRemuxEngine.shared, scratchRoot: tempDir, outputRoot: tempDir)
        var config = ConversionConfig()
        config.skipExisting = true
        config.androidMotion = .init(target: .samsung, format: .jpeg)
        let plan = try await XDRemuxEngine.shared.planAndroidMotion(path: input.path, config: config)
        let destination = tempDir.appendingPathComponent("Gallery_MP.jpg")
        let original = Data("Arrived while reviewing JPEG quality".utf8)
        try original.write(to: destination)

        for approval in [nil, tempDir.appendingPathComponent("Other_MP.jpg")] {
            do {
                _ = try await job.run(input: input, config: config, motionMode: .android, confirmedMotion: plan,
                                      confirmedMotionReplacement: approval, plannedStill: destination)
                XCTFail("Only the reviewed path may be replaced")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileWriteFileExists)
            }
            XCTAssertEqual(try Data(contentsOf: destination), original)
        }

        let product = try await job.run(input: input, config: config, motionMode: .android, confirmedMotion: plan,
                                        confirmedMotionReplacement: destination, plannedStill: destination)
        XCTAssertEqual(product.outputURL, destination)
        let report = try await XDRemuxEngine.shared.motionPhotoReport(path: destination.path)
        XCTAssertTrue(report.isMotionPhoto)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path), ["Gallery_MP.jpg"])
    }

    func testSamsungHEICAndGalleryExportProduceAppleLivePhotosIfSampleProvided() async throws {
        guard let root = ProcessInfo.processInfo.environment["XDREMUX_ANDROID_MOTION_FIXTURES"] else {
            throw XCTSkip("Set XDREMUX_ANDROID_MOTION_FIXTURES to the Motion Photo samples")
        }
        let engine = XDRemuxEngine.shared
        let input = URL(fileURLWithPath: root).appendingPathComponent("samsung/heif-ultrahdr-01.heic")
        let job = ConversionJob(backend: engine, scratchRoot: tempDir, outputRoot: tempDir)
        var config = ConversionConfig()
        config.outputTarget = .appleHeic
        config.androidMotion = .init(target: .samsung, format: .source)
        let plan = try await engine.planAndroidMotion(path: input.path, config: config)
        let gallery = try await job.run(input: input, config: config, motionMode: .android, confirmedMotion: plan)

        // The camera puts mdat before meta. The gallery export retains trailing free space.
        for source in [input, gallery.outputURL] {
            let pair = try await job.run(input: source, config: config, motionMode: .livePhotoPair)
            let movie = try XCTUnwrap(pair.pairedVideoURL)
            let verified = try await engine.verifyAppleLivePair(still: pair.outputURL.path, movie: movie.path)
            XCTAssertTrue(verified.paired, verified.errorMessage ?? source.lastPathComponent)
            let hdr = try await engine.verifyOutput(path: pair.outputURL.path)
            XCTAssertTrue(hdr)
            let still = try await engine.motionPhotoReport(path: pair.outputURL.path)
            XCTAssertFalse(still.isMotionPhoto)
            XCTAssertNil(still.errorMessage)
            let live = try await engine.discoverAppleLiveMovie(still: pair.outputURL.path)
            let cover = try XCTUnwrap(live.presentationTimestampUs)
            let original = try XCTUnwrap(plan.presentationTimestampUs)
            XCTAssertEqual(Int64(cover), original, accuracy: 33_334)
        }
    }

    func testLivePhotoPairEndToEndIfSampleProvided() async throws {
        let input = try await copyMotionPhotoSample()
        var config = ConversionConfig()
        config.outputMode = .apple
        let job = ConversionJob(backend: XDRemuxEngine.shared,
                                scratchRoot: tempDir.appendingPathComponent("scratch"),
                                outputRoot: tempDir.appendingPathComponent("out"))
        let product = try await job.run(input: input, config: config, motionMode: .livePhotoPair)
        let mov = try XCTUnwrap(product.pairedVideoURL)
        XCTAssertEqual(mov.deletingPathExtension().lastPathComponent, product.outputURL.deletingPathExtension().lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mov.path))
        let valid = try await XDRemuxEngine.shared.livePhotoPairValid(still: product.outputURL.path, video: mov.path)
        XCTAssertTrue(valid)
        let ok = try await XDRemuxEngine.shared.verifyOutput(path: product.outputURL.path)
        XCTAssertTrue(ok)

        let clips = try await ConversionJob(backend: XDRemuxEngine.shared,
                                            scratchRoot: tempDir.appendingPathComponent("scratch2"),
                                            outputRoot: tempDir.appendingPathComponent("out2"))
            .run(input: input, config: config, motionMode: .stillAndVideo)
        XCTAssertFalse(clips.extraVideoURLs.isEmpty)
    }
}
