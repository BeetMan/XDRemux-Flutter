import Foundation
import XCTest
@testable import XDRemuxModel

/// In-memory file system: a set of existing paths plus a log of operations.
private final class FakeFS: ConversionFileSystem, @unchecked Sendable {
    let lock = NSLock()
    var files: Set<String> = []
    var dirs: Set<String> = []
    /// Symbolic links that point nowhere: `fileExists` is false, `entryExists` true.
    var danglingLinks: Set<String> = []
    var log: [String] = []
    var failMove = false

    func fileExists(_ url: URL) -> Bool { lock.withLock { files.contains(url.path) } }
    func entryExists(_ url: URL) -> Bool {
        lock.withLock { files.contains(url.path) || danglingLinks.contains(url.path) }
    }
    func createDirectory(_ url: URL) throws { lock.withLock { dirs.insert(url.path); log.append("mkdir \(url.lastPathComponent)") } }
    func moveItem(from: URL, to: URL) throws {
        try lock.withLock {
            if failMove { throw CocoaError(.fileWriteOutOfSpace) }
            guard files.remove(from.path) != nil else { throw CocoaError(.fileNoSuchFile) }
            files.insert(to.path); log.append("mv \(from.lastPathComponent) -> \(to.lastPathComponent)")
        }
    }
    func removeItem(_ url: URL) throws {
        lock.withLock {
            files.remove(url.path); dirs.remove(url.path)
            files = files.filter { !$0.hasPrefix(url.path + "/") }
            log.append("rm \(url.lastPathComponent)")
        }
    }
}

private struct FakeBackend: ConversionBackend {
    var outcome: ConversionOutcome
    var verifies = true
    var writesOutput = true
    let fs: FakeFS

    func convert(input: String, output: String, config: RustConvertConfig,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> ConversionOutcome {
        progress(0.5)
        if writesOutput && outcome.success { fs.lock.withLock { _ = fs.files.insert(output) } }
        return outcome
    }
    func verifyOutput(path: String, styles: Bool, portrait: Bool) async throws -> Bool {
        verifyCalls?.append("\(styles),\(portrait)")
        return verifies
    }
    var verifyCalls: Log?
}

private final class Log: @unchecked Sendable {
    let lock = NSLock()
    var lines: [String] = []
    func append(_ s: String) { lock.withLock { lines.append(s) } }
}

/// Fake that also records PS3 injections.
private struct FakeStylesBackend: ConversionBackend, Styles3Backend {
    let fs: FakeFS
    let injections = Progress()
    var injectionFails = false

    func convert(input: String, output: String, config: RustConvertConfig,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> ConversionOutcome {
        fs.lock.withLock { _ = fs.files.insert(output) }
        return ConversionOutcome(success: true, mode: "lhdr", family: "x7")
    }
    func verifyOutput(path: String, styles: Bool, portrait: Bool) async throws -> Bool { true }
    func injectStyles3(path: String, grainSeed: UInt64) async throws {
        if injectionFails { throw CocoaError(.fileWriteUnknown) }
        injections.record(Double(grainSeed))
    }
}

/// Fake that offers the one-call pipeline; `convert` / `verifyOutput` must
/// never be reached when it is present.
private struct FakePipelineBackend: ConversionBackend, PipelineBackend {
    let fs: FakeFS
    var stage = "done"
    var success = true
    var cancelled = false
    let calls = Log()

    func convert(input: String, output: String, config: RustConvertConfig,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> ConversionOutcome {
        XCTFail("convert must not be called when the pipeline is available"); return ConversionOutcome(success: false)
    }
    func verifyOutput(path: String, styles: Bool, portrait: Bool) async throws -> Bool {
        XCTFail("verifyOutput must not be called when the pipeline is available"); return false
    }
    func runPipeline(input: String, output: String, config: ConversionConfig,
                     progress: @escaping @Sendable (Double) -> Void) async throws -> PipelineOutcome {
        calls.append("pipeline \(config.outputMode.rawValue) styles3=\(config.applePhotographicStyles3)")
        if success { fs.lock.withLock { _ = fs.files.insert(output) } }
        progress(0.5)
        return PipelineOutcome(success: success, stage: stage, cancelled: cancelled, errorMessage: success ? nil : "stage \(stage)",
                               outcome: ConversionOutcome(success: success, mode: "uhdr", family: "x7", edrScale: 4.9),
                               outputValid: stage == "verify" ? false : nil, styles3Applied: config.applePhotographicStyles3)
    }
}

/// Fake whose conversion blocks until the task is cancelled, like the core
/// stopping at its next tile after `xdremux_progress_cancel`.
private struct SlowBackend: ConversionBackend {
    let fs: FakeFS
    func convert(input: String, output: String, config: RustConvertConfig,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> ConversionOutcome {
        fs.lock.withLock { _ = fs.files.insert(output) } // partial file
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return ConversionOutcome(success: false, errorMessage: "conversion cancelled")
    }
    func verifyOutput(path: String, styles: Bool, portrait: Bool) async throws -> Bool { true }
}

final class ConversionJobTests: XCTestCase {
    let scratch = URL(fileURLWithPath: "/scratch")
    let outRoot = URL(fileURLWithPath: "/out")
    let input = URL(fileURLWithPath: "/in/IMG0001.heic")

    func testAndroidJobRequiresMatchingConfirmationAndReceiptBeforePublishing() async throws {
        let fs = FakeFS()
        let existing = "/out/IMG0001_MP.jpg"
        fs.files.insert(existing)
        let backend = FakePipelineBackend(fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.androidMotion = .init(target: .honor, format: .jpeg)
        config.allowLossy = true
        config.allowMotionFallback = true
        let approved = AndroidMotionOutput(request: config.androidMotion, effectiveTarget: .standard,
            layout: "android-standard", container: .jpeg, lossy: true, jpegQuality: 95,
            requiresFallbackConfirmation: true)
        for quality in [nil, 85, 95] {
            config.jpegQuality = quality ?? 95
            do {
                _ = try await job.run(input: input, config: config, motionMode: .android,
                                      confirmedMotion: quality == nil ? nil : approved)
                XCTFail("The pipeline fake cannot attest to a Motion Photo")
            } catch ConversionJobError.verificationFailed {}
            XCTAssertEqual(backend.calls.lines.count, quality == 95 ? 1 : 0)
            XCTAssertEqual(fs.files, [existing])
        }
    }

    func testPipelineBackendIsPreferredAndPublishes() async throws {
        let fs = FakeFS()
        let backend = FakePipelineBackend(fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.outputMode = .apple; config.applePhotographicStyles3 = true
        let product = try await job.run(input: input, config: config)
        XCTAssertEqual(product.outputURL.path, "/out/IMG0001_iso.heic")
        XCTAssertEqual(product.outcome.family, "x7")
        XCTAssertEqual(backend.calls.lines, ["pipeline apple styles3=true"])
        XCTAssertTrue(fs.fileExists(product.outputURL))
    }

    func testPipelineStagesMapToJobErrors() async throws {
        for (stage, expected) in [("convert", "coreFailed"), ("verify", "verificationFailed"), ("styles3", "styles3Failed")] {
            let fs = FakeFS()
            var backend = FakePipelineBackend(fs: fs)
            backend.stage = stage; backend.success = false
            let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
            do {
                _ = try await job.run(input: input, config: ConversionConfig())
                XCTFail("expected failure for stage \(stage)")
            } catch let error as ConversionJobError {
                let name: String
                switch error {
                case .coreFailed: name = "coreFailed"
                case .verificationFailed: name = "verificationFailed"
                case .styles3Failed: name = "styles3Failed"
                default: name = String(describing: error)
                }
                XCTAssertEqual(name, expected, "stage \(stage)")
                XCTAssertTrue(fs.files.isEmpty, "nothing published for stage \(stage)")
            }
        }
        let fs = FakeFS()
        var backend = FakePipelineBackend(fs: fs)
        backend.cancelled = true; backend.success = false
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        do {
            _ = try await job.run(input: input, config: ConversionConfig())
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
    }

    func testVerifyFlagsFollowAppleOptions() async throws {
        let fs = FakeFS()
        var backend = FakeBackend(outcome: ConversionOutcome(success: true), fs: fs)
        let calls = Log()
        backend.verifyCalls = calls
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        _ = try await job.run(input: input, config: config)
        config.outputMode = .apple; config.applePhotographicStyles = true; config.applePortrait = true
        _ = try await job.run(input: input, config: config)
        config.outputMode = .oppo // styles/portrait are gated off in OPPO mode
        _ = try await job.run(input: input, config: config)
        XCTAssertEqual(calls.lines, ["false,false", "true,true", "false,false"])
    }

    func testStyles3InjectsAfterVerificationInAppleMode() async throws {
        let fs = FakeFS()
        let backend = FakeStylesBackend(fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.outputMode = .apple; config.applePhotographicStyles3 = true
        let product = try await job.run(input: input, config: config)
        XCTAssertTrue(fs.fileExists(product.outputURL))
        XCTAssertEqual(backend.injections.values, [Double(ConversionJob.grainSeed(for: "IMG0001.heic"))])
        // Same hash as the Dart `_grainSeedFor` for this name.
        XCTAssertEqual(ConversionJob.grainSeed(for: "IMG0001.heic"), 1130307681)
    }

    func testStyles3IsSkippedInOppoMode() async throws {
        let fs = FakeFS()
        let backend = FakeStylesBackend(fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.outputMode = .oppo; config.applePhotographicStyles3 = true
        _ = try await job.run(input: input, config: config)
        XCTAssertTrue(backend.injections.values.isEmpty)
    }

    func testStyles3FailurePublishesNothing() async throws {
        let fs = FakeFS()
        var backend = FakeStylesBackend(fs: fs)
        backend.injectionFails = true
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.outputMode = .apple; config.applePhotographicStyles3 = true
        do {
            _ = try await job.run(input: input, config: config)
            XCTFail("expected styles3Failed")
        } catch ConversionJobError.styles3Failed {
            XCTAssertFalse(fs.fileExists(URL(fileURLWithPath: "/out/IMG0001_iso.heic")))
            XCTAssertTrue(fs.files.isEmpty, "scratch cleaned: \(fs.files)")
        }
    }

    func testCancellationPublishesNothingAndCleansScratch() async throws {
        let fs = FakeFS()
        let job = ConversionJob(backend: SlowBackend(fs: fs), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let input = self.input
        let task = Task { try await job.run(input: input, config: ConversionConfig()) }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            XCTAssertTrue(fs.files.isEmpty, "partial output removed: \(fs.files)")
        }
    }

    func testSuccessPublishesVerifiedOutput() async throws {
        let fs = FakeFS()
        let backend = FakeBackend(outcome: ConversionOutcome(success: true, mode: "lhdr", family: "x7", edrScale: 2.5, gainMapMax: 3), fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let seen = Progress()
        let product = try await job.run(input: input, config: ConversionConfig()) { seen.record($0) }
        XCTAssertEqual(product.outputURL.path, "/out/IMG0001_iso.heic")
        XCTAssertEqual(product.outcome.family, "x7")
        XCTAssertTrue(fs.fileExists(product.outputURL))
        XCTAssertEqual(seen.values.last, 1)
        XCTAssertTrue(fs.log.contains { $0.hasPrefix("mv IMG0001_iso.heic") })
        XCTAssertTrue(fs.log.last?.hasPrefix("rm ") == true, "scratch dir cleaned up: \(fs.log)")
    }

    func testSourceNameDecidesPublishedName() async throws {
        let fs = FakeFS()
        let backend = FakeBackend(outcome: ConversionOutcome(success: true), fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let copy = URL(fileURLWithPath: "/in/5F3A-IMG0001.heic")
        let product = try await job.run(input: copy, sourceName: "IMG0001.heic", config: ConversionConfig())
        XCTAssertEqual(product.outputURL.lastPathComponent, "IMG0001_iso.heic")
    }

    func testCoreFailureLeavesNoOutput() async {
        let fs = FakeFS()
        let backend = FakeBackend(outcome: ConversionOutcome(success: false, errorMessage: "not ProXDR"), fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        do {
            _ = try await job.run(input: input, config: ConversionConfig())
            XCTFail("expected failure")
        } catch let e as ConversionJobError {
            XCTAssertEqual(e, .coreFailed("not ProXDR"))
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(fs.files.isEmpty)
    }

    func testVerificationFailureDiscardsFile() async {
        let fs = FakeFS()
        let backend = FakeBackend(outcome: ConversionOutcome(success: true), verifies: false, fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        do {
            _ = try await job.run(input: input, config: ConversionConfig())
            XCTFail("expected failure")
        } catch let e as ConversionJobError {
            XCTAssertEqual(e, .verificationFailed)
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(fs.files.isEmpty, "\(fs.files)")
    }

    func testSuccessWithoutFileIsMissingOutput() async {
        let fs = FakeFS()
        let backend = FakeBackend(outcome: ConversionOutcome(success: true), writesOutput: false, fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        do {
            _ = try await job.run(input: input, config: ConversionConfig())
            XCTFail("expected failure")
        } catch let e as ConversionJobError {
            XCTAssertEqual(e, .missingOutput)
        } catch { XCTFail("\(error)") }
    }

    func testSkipExistingOffAppendsCounter() async throws {
        let fs = FakeFS()
        fs.files.insert("/out/IMG0001_iso.heic")
        var config = ConversionConfig()
        config.skipExisting = false
        let backend = FakeBackend(outcome: ConversionOutcome(success: true), fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let product = try await job.run(input: input, config: config)
        XCTAssertEqual(product.outputURL.lastPathComponent, "IMG0001_iso (2).heic")
        XCTAssertTrue(fs.fileExists(URL(fileURLWithPath: "/out/IMG0001_iso.heic")), "original kept")
    }

    func testSkipExistingOnReplaces() async throws {
        let fs = FakeFS()
        fs.files.insert("/out/IMG0001_iso.heic")
        let backend = FakeBackend(outcome: ConversionOutcome(success: true), fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let product = try await job.run(input: input, config: ConversionConfig())
        XCTAssertEqual(product.outputURL.lastPathComponent, "IMG0001_iso.heic")
        XCTAssertEqual(fs.files.count, 1)
    }

    func testCategorizeByModeUsesModeFolder() async throws {
        let fs = FakeFS()
        var config = ConversionConfig()
        config.categorizeOutputByMode = true
        config.outputMode = .apple
        let backend = FakeBackend(outcome: ConversionOutcome(success: true), fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let product = try await job.run(input: input, config: config)
        XCTAssertEqual(product.outputURL.path, "/out/Apple 标准/IMG0001_iso.heic")
    }

    func testSamePathRefused() async {
        let fs = FakeFS()
        var config = ConversionConfig()
        config.fileNameSuffix = ""
        let backend = FakeBackend(outcome: ConversionOutcome(success: true), fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: URL(fileURLWithPath: "/in"), fileSystem: fs)
        do {
            _ = try await job.run(input: input, config: config)
            XCTFail("expected refusal")
        } catch let e as ConversionJobError {
            XCTAssertEqual(e, .samePath)
        } catch { XCTFail("\(error)") }
    }
}

final class OutputPlannerTests: XCTestCase {
    func testFileNameKeepsStemAndAddsSuffix() {
        XCTAssertEqual(OutputPlanner.publishedFileName(forInput: "IMG20260807.heic", config: ConversionConfig()), "IMG20260807_iso.heic")
        var c = ConversionConfig(); c.fileNameSuffix = "_hdr"
        XCTAssertEqual(OutputPlanner.publishedFileName(forInput: "photo.JPG", config: c), "photo_hdr.heic")
    }

    func testUniqueURLCounts() {
        let taken: Set<String> = ["/o/a.heic", "/o/a (2).heic"]
        let u = OutputPlanner.uniqueURL(URL(fileURLWithPath: "/o/a.heic")) { taken.contains($0.path) }
        XCTAssertEqual(u.lastPathComponent, "a (3).heic")
    }
}

final class SettingsStoreTests: XCTestCase {
    func testRoundTripAndFallback() throws {
        final class Box: @unchecked Sendable { var data: Data? }
        let box = Box()
        let store = SettingsStore(read: { box.data }, write: { box.data = $0 })
        XCTAssertEqual(store.load(), ConversionConfig())
        var c = ConversionConfig(); c.outputMode = .apple; c.applePortrait = true
        try store.save(c)
        XCTAssertEqual(store.load(), c)
        box.data = Data("garbage".utf8)
        XCTAssertEqual(store.load(), ConversionConfig())
    }
}

private final class Progress: @unchecked Sendable {
    let lock = NSLock()
    var values: [Double] = []
    func record(_ v: Double) { lock.withLock { values.append(v) } }
}

// MARK: - Motion Photo paths

/// Calls to the fake's `publishLivePhotoPair`, and a one-shot "another job
/// took this name" for the keep-both race.
private final class PublishLog: @unchecked Sendable {
    let lock = NSLock()
    var calls: [(still: String, replace: Bool)] = []
    var loseFirstRace = false
}

private struct FakeCoreError: LocalizedError {
    var text: String
    var errorDescription: String? { text }
}

private struct FakeMotionBackend: ConversionBackend, MotionPhotoBackend {
    let fs: FakeFS
    var isMotion = true
    /// false: the core refuses the composed pair (it checks it before writing).
    var pairValid = true
    /// Simulates the core's verified copy failing (it has already rolled back).
    var publishFails = false
    /// Optional explicit error thrown from `publishLivePhotoPair`.
    var customPublishError: (any Error & Sendable)?
    var publishes = PublishLog()

    func convert(input: String, output: String, config: RustConvertConfig,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> ConversionOutcome {
        fs.lock.withLock { _ = fs.files.insert(output) }
        return ConversionOutcome(success: true, mode: "lhdr", family: "x7")
    }
    func verifyOutput(path: String, styles: Bool, portrait: Bool) async throws -> Bool { true }
    func motionPhotoInfo(path: String) async throws -> MotionPhotoInfo? {
        isMotion ? MotionPhotoInfo(sourceKind: "oppoLpex", durationMs: 3000) : nil
    }
    func makeLivePhoto(source: String, still: String, outputDirectory: String) async throws -> LivePhotoFiles {
        guard pairValid else { throw ConversionJobError.livePhotoFailed("content identifiers differ; nothing was written") }
        let stem = ((source as NSString).lastPathComponent as NSString).deletingPathExtension
        let s = "\(outputDirectory)/\(stem).heic", v = "\(outputDirectory)/\(stem).mov"
        fs.lock.withLock { fs.files.insert(s); fs.files.insert(v) }
        return LivePhotoFiles(stillPath: s, videoPath: v, contentIdentifier: "ABC")
    }
    func publishLivePhotoPair(still: String, video: String, toStill: String, toVideo: String,
                              replace: Bool) async throws {
        let loseRace = publishes.lock.withLock {
            publishes.calls.append((toStill, replace))
            defer { publishes.loseFirstRace = false }
            return publishes.loseFirstRace
        }
        // Not a ConversionJobError: the job itself must turn it into one.
        if let customPublishError { throw customPublishError }
        if publishFails { throw FakeCoreError(text: "failed verification; rolled back") }
        try fs.lock.withLock {
            if loseRace { fs.files.insert(toStill) }   // another job got there first
            let taken = { (path: String) in fs.files.contains(path) || fs.danglingLinks.contains(path) }
            if !replace, taken(toStill) || taken(toVideo) {
                throw LivePhotoTargetExists(message: "\(toStill) already exists")
            }
            guard fs.files.contains(still), fs.files.contains(video) else { throw CocoaError(.fileNoSuchFile) }
            fs.files.insert(toStill); fs.files.insert(toVideo)
            fs.log.append("publish \(toStill) \(toVideo)")
        }
    }
    func splitMotionPhotoVideos(path: String, outputDirectory: String) async throws -> [String] {
        let v = "\(outputDirectory)/x.video.mp4", p = "\(outputDirectory)/x.primary.mp4"
        fs.lock.withLock { fs.files.insert(v); fs.files.insert(p) }
        return [v, p]
    }
}

final class MotionPhotoJobTests: XCTestCase {
    let scratch = URL(fileURLWithPath: "/scratch")
    let outRoot = URL(fileURLWithPath: "/out")
    let input = URL(fileURLWithPath: "/in/IMG_M.jpg")

    func testJPEGStillDoesNotEnterLiveCompositionAndCanSplitVideos() async throws {
        var config = ConversionConfig()
        config.outputTarget = .hdrJpeg
        XCTAssertEqual(config.effectiveMotionMode(nil), .still)
        for mode in [MotionPhotoMode.livePhotoPair, .stillAndVideo] {
            let fs = FakeFS()
            let job = ConversionJob(backend: FakeMotionBackend(fs: fs), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
            let product = try await job.run(input: input, config: config, motionMode: mode)
            XCTAssertEqual(product.outputURL.path, "/out/IMG_M_iso.jpg")
            XCTAssertNil(product.pairedVideoURL)
            XCTAssertEqual(product.extraVideoURLs.count, mode == .stillAndVideo ? 2 : 0)
        }
        config.outputTarget = .appleHeic
        XCTAssertEqual(config.effectiveMotionMode(nil), .livePhotoPair)
    }

    func testLivePhotoPairPublishesStillAndMov() async throws {
        let fs = FakeFS()
        let job = ConversionJob(backend: FakeMotionBackend(fs: fs), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let p = try await job.run(input: input, config: ConversionConfig(), motionMode: .livePhotoPair)
        XCTAssertEqual(p.outputURL.path, "/out/IMG_M_iso.heic")
        XCTAssertEqual(p.pairedVideoURL?.path, "/out/IMG_M_iso.mov")
        XCTAssertTrue(p.isLivePhoto)
        XCTAssertEqual(Set(fs.files), ["/out/IMG_M_iso.heic", "/out/IMG_M_iso.mov"], "scratch files gone: \(fs.files)")
    }

    func testInvalidPairFailsWithoutPublishing() async {
        let fs = FakeFS()
        let job = ConversionJob(backend: FakeMotionBackend(fs: fs, pairValid: false), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        do {
            _ = try await job.run(input: input, config: ConversionConfig(), motionMode: .livePhotoPair)
            XCTFail("expected failure")
        } catch let e as ConversionJobError {
            if case .livePhotoFailed = e {} else { XCTFail("\(e)") }
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(fs.files.isEmpty, "\(fs.files)")
    }

    func testFailedPairPublicationLeavesOutputFolderEmpty() async {
        let fs = FakeFS()
        let job = ConversionJob(backend: FakeMotionBackend(fs: fs, publishFails: true), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        do {
            _ = try await job.run(input: input, config: ConversionConfig(), motionMode: .livePhotoPair)
            XCTFail("expected failure")
        } catch let e as ConversionJobError {
            XCTAssertEqual(e, .livePhotoFailed("failed verification; rolled back"))
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(fs.files.isEmpty, "the job itself moves nothing into /out: \(fs.files)")
        XCTAssertFalse(fs.log.contains { $0.hasPrefix("mv ") }, "\(fs.log)")
    }

    func testOverwriteModeReplacesThePlannedNames() async throws {
        let fs = FakeFS()
        fs.files = ["/out/IMG_M_iso.heic", "/out/IMG_M_iso.mov"]
        let backend = FakeMotionBackend(fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.skipExisting = true
        let p = try await job.run(input: input, config: config, motionMode: .livePhotoPair)
        XCTAssertEqual(p.outputURL.path, "/out/IMG_M_iso.heic")
        XCTAssertEqual(backend.publishes.calls.map { $0.replace }, [true])
    }

    func testKeepBothSkipsANameWhoseMovIsTaken() async throws {
        let fs = FakeFS()
        fs.files = ["/out/IMG_M_iso.mov"]
        let backend = FakeMotionBackend(fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.skipExisting = false
        let p = try await job.run(input: input, config: config, motionMode: .livePhotoPair)
        XCTAssertEqual(p.outputURL.path, "/out/IMG_M_iso (2).heic")
        XCTAssertEqual(p.pairedVideoURL?.path, "/out/IMG_M_iso (2).mov")
        XCTAssertEqual(backend.publishes.calls.map { $0.replace }, [false])
        XCTAssertTrue(fs.files.contains("/out/IMG_M_iso.mov"), "the other MOV is kept")
    }

    func testKeepBothTakesTheNextNameWhenAnotherJobWinsTheRace() async throws {
        let fs = FakeFS()
        let backend = FakeMotionBackend(fs: fs)
        backend.publishes.loseFirstRace = true
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.skipExisting = false
        let p = try await job.run(input: input, config: config, motionMode: .livePhotoPair)
        XCTAssertEqual(backend.publishes.calls.map { $0.still }, ["/out/IMG_M_iso.heic", "/out/IMG_M_iso (2).heic"])
        XCTAssertEqual(p.outputURL.path, "/out/IMG_M_iso (2).heic")
        XCTAssertTrue(fs.files.contains("/out/IMG_M_iso.heic"), "the winner's still is kept")
    }

    func testKeepBothSkipsANameTakenByADanglingLink() async throws {
        let fs = FakeFS()
        fs.danglingLinks = ["/out/IMG_M_iso.heic"]
        let backend = FakeMotionBackend(fs: fs)
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.skipExisting = false
        let p = try await job.run(input: input, config: config, motionMode: .livePhotoPair)
        XCTAssertEqual(p.outputURL.path, "/out/IMG_M_iso (2).heic")
        XCTAssertEqual(backend.publishes.calls.count, 1, "no attempt at the taken name")
    }

    func testStillOnlyKeepsAnExistingOutputWhenNotOverwriting() async throws {
        let fs = FakeFS()
        fs.files = ["/out/IMG_M_iso.heic"]
        let job = ConversionJob(backend: FakeMotionBackend(fs: fs), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.skipExisting = false
        let p = try await job.run(input: input, config: config, motionMode: .still)
        XCTAssertEqual(p.outputURL.path, "/out/IMG_M_iso (2).heic")
        XCTAssertEqual(fs.files, ["/out/IMG_M_iso.heic", "/out/IMG_M_iso (2).heic"])
    }

    func testStillOnlyIgnoresVideo() async throws {
        let fs = FakeFS()
        let job = ConversionJob(backend: FakeMotionBackend(fs: fs), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let p = try await job.run(input: input, config: ConversionConfig(), motionMode: .still)
        XCTAssertNil(p.pairedVideoURL)
        XCTAssertEqual(fs.files, ["/out/IMG_M_iso.heic"])
    }

    func testStillAndVideoExportsClips() async throws {
        let fs = FakeFS()
        let job = ConversionJob(backend: FakeMotionBackend(fs: fs), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let p = try await job.run(input: input, config: ConversionConfig(), motionMode: .stillAndVideo)
        XCTAssertEqual(Set(p.extraVideoURLs.map(\.lastPathComponent)), ["IMG_M_iso.motion.mp4", "IMG_M_iso.primary.mp4"])
        XCTAssertEqual(p.allFiles.count, 3)
    }

    func testNonMotionPhotoIgnoresMode() async throws {
        let fs = FakeFS()
        let job = ConversionJob(backend: FakeMotionBackend(fs: fs, isMotion: false), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let p = try await job.run(input: input, config: ConversionConfig(), motionMode: .livePhotoPair)
        XCTAssertNil(p.pairedVideoURL)
        XCTAssertEqual(fs.files, ["/out/IMG_M_iso.heic"])
    }

    func testPublishPassesThroughConversionJobError() async {
        let fs = FakeFS()
        let backend = FakeMotionBackend(fs: fs, customPublishError: ConversionJobError.coreFailed("custom core"))
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        do {
            _ = try await job.run(input: input, config: ConversionConfig(), motionMode: .livePhotoPair)
            XCTFail("expected failure")
        } catch let e as ConversionJobError {
            XCTAssertEqual(e, .coreFailed("custom core"))
        } catch { XCTFail("\(error)") }
    }

    func testReplaceModeMapsTargetExistsToLivePhotoFailedWithoutRetrying() async {
        let fs = FakeFS()
        let backend = FakeMotionBackend(fs: fs, customPublishError: LivePhotoTargetExists(message: "msg"))
        let job = ConversionJob(backend: backend, scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.skipExisting = true
        do {
            _ = try await job.run(input: input, config: config, motionMode: .livePhotoPair)
            XCTFail("expected failure")
        } catch let e as ConversionJobError {
            XCTAssertEqual(e, .livePhotoFailed("msg"))
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(backend.publishes.calls.count, 1)
    }

    func testStillOnlySkipsDanglingLinkWhenNotOverwriting() async throws {
        let fs = FakeFS()
        fs.danglingLinks = ["/out/IMG_M_iso.heic"]
        let job = ConversionJob(backend: FakeMotionBackend(fs: fs), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        var config = ConversionConfig()
        config.skipExisting = false
        let p = try await job.run(input: input, config: config, motionMode: .still)
        XCTAssertEqual(p.outputURL.path, "/out/IMG_M_iso (2).heic")
    }

    func testStillAndVideoSkipsDanglingClipLink() async throws {
        let fs = FakeFS()
        fs.danglingLinks = ["/out/IMG_M_iso.motion.mp4"]
        let job = ConversionJob(backend: FakeMotionBackend(fs: fs), scratchRoot: scratch, outputRoot: outRoot, fileSystem: fs)
        let p = try await job.run(input: input, config: ConversionConfig(), motionMode: .stillAndVideo)
        XCTAssertEqual(Set(p.extraVideoURLs.map(\.lastPathComponent)), ["IMG_M_iso.motion (2).mp4", "IMG_M_iso.primary.mp4"])
    }
}

final class DefaultConversionFileSystemTests: XCTestCase {
    func testEntryExistsDetectsDanglingSymlinkButFileExistsDoesNot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xdremux-fs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let link = dir.appendingPathComponent("dangling.heic")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/target.heic")
        let fs = DefaultConversionFileSystem()
        XCTAssertTrue(fs.entryExists(link))
        XCTAssertFalse(fs.fileExists(link))
    }

    func testSameFileDetectsSymlinkLinkedDirAndCaseVariants() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xdremux-same-\(UUID().uuidString)")
        let src = dir.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orig = src.appendingPathComponent("IMG_1.HEIC")
        try Data("orig".utf8).write(to: orig)
        let link = dir.appendingPathComponent("queued.heic")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: orig)
        let outDirLink = dir.appendingPathComponent("out")
        try FileManager.default.createSymbolicLink(at: outDirLink, withDestinationURL: src)

        let fs = DefaultConversionFileSystem()
        XCTAssertTrue(fs.sameFile(link, orig))
        XCTAssertTrue(fs.sameFile(orig, link))
        XCTAssertTrue(fs.sameFile(orig, outDirLink.appendingPathComponent("IMG_1.HEIC")))

        let lower = src.appendingPathComponent("IMG_1.heic")
        let caseInsensitive = FileManager.default.fileExists(atPath: lower.path)
        XCTAssertEqual(fs.sameFile(orig, lower), caseInsensitive)
        if !caseInsensitive {
            try Data("other".utf8).write(to: lower)
            XCTAssertFalse(fs.sameFile(orig, lower))
        }
    }
}

// MARK: - Round trip

private struct FakeWriteback: WritebackBackend {
    let fs: FakeFS
    var report: WritebackReport
    var writes = true
    func writebackReturnedPhoto(original: String?, returned: String, output: String,
                                outputMode: OutputMode, restoreWatermark: Bool) async throws -> WritebackReport {
        if writes { fs.lock.withLock { _ = fs.files.insert(output) } }
        return report
    }
}

final class ExportCopyTests: XCTestCase {
    func testSaveOverSamePackageAndReplaceOtherPackage() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let package = folder.appendingPathComponent("A.pvt", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        let movie = package.appendingPathComponent("A.mov")
        let fs = DefaultConversionFileSystem()
        try Data([1]).write(to: movie)
        try fs.saveCopies([package], to: folder, primaryName: "A.pvt")
        XCTAssertEqual(try Data(contentsOf: movie), Data([1]))
        try fs.saveCopies([package], to: folder, primaryName: "B.pvt")
        try Data([2]).write(to: movie)
        try fs.saveCopies([package], to: folder, primaryName: "B.pvt")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("B.pvt/A.mov")), Data([2]))
        XCTAssertEqual(try Data(contentsOf: movie), Data([2]))
    }

    func testFolderSelectionDoesNotOverwriteOneMemberOfPair() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let target = folder.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let pair = ["A.heic", "A.mov"].map { folder.appendingPathComponent($0) }
        for file in pair { try Data([1]).write(to: file) }
        let movie = target.appendingPathComponent("A.mov")
        try Data([2]).write(to: movie)
        let fs = DefaultConversionFileSystem()
        try fs.saveCopies(pair, to: folder)
        XCTAssertThrowsError(try fs.saveCopies(pair, to: target))
        XCTAssertEqual(try Data(contentsOf: movie), Data([2]))
        XCTAssertFalse(fm.fileExists(atPath: target.appendingPathComponent("A.heic").path))
        for file in pair { XCTAssertEqual(try Data(contentsOf: file), Data([1])) }
    }
}

final class RoundTripTests: XCTestCase {
    let out = URL(fileURLWithPath: "/out"), scratch = URL(fileURLWithPath: "/scratch")
    let returned = URL(fileURLWithPath: "/in/IMG_1234.HEIC"), donor = URL(fileURLWithPath: "/in/IMG20260802.heic")

    func testEditCopyConfigForcesAppleStyles() {
        var base = ConversionConfig()
        base.outputTarget = .hdrJpeg
        base.applePortrait = true
        base.fileNameSuffix = "_x"
        let c = RoundTrip.editCopyConfig(base: base)
        XCTAssertEqual(c.outputTarget, .appleHeic)
        XCTAssertEqual(c.rustConfig, RustConvertConfig(oppoCompat: 0, oppoCameraTail: 0, strictTmap: 0, applePhotographicStyles: 1, applePortrait: 0))
        XCTAssertEqual(OutputPlanner.publishedFileName(forInput: "IMG20260802.heic", config: c), "IMG20260802.apple-edit.heic")
    }

    func testFinalURLNaming() {
        XCTAssertEqual(RoundTrip.finalURL(returnedName: "IMG_1234.HEIC", outputMode: .oppo, outputRoot: out).lastPathComponent, "IMG_1234.oppo-final.heic")
        XCTAssertEqual(RoundTrip.finalURL(returnedName: "IMG_1234.HEIC", outputMode: .apple, outputRoot: out).lastPathComponent, "IMG_1234.apple-final.heic")
    }

    func testOppoWritebackNeedsDonor() async {
        let fs = FakeFS()
        do {
            _ = try await RoundTrip.writeback(donor: nil, returned: returned, outputMode: .oppo, restoreWatermark: false,
                                              outputRoot: out, scratchRoot: scratch,
                                              backend: FakeWriteback(fs: fs, report: WritebackReport(success: true)), fileSystem: fs)
            XCTFail()
        } catch { XCTAssertEqual(error as? RoundTripError, .donorRequired) }
    }

    func testUsableReportPublishes() async throws {
        let fs = FakeFS()
        let report = WritebackReport(success: true, outputValid: true, rasterWatermarkRestored: true, restoredOppoEntries: ["oplus"])
        let (url, r) = try await RoundTrip.writeback(donor: donor, returned: returned, outputMode: .oppo, restoreWatermark: true,
                                                     outputRoot: out, scratchRoot: scratch,
                                                     backend: FakeWriteback(fs: fs, report: report), fileSystem: fs)
        XCTAssertEqual(url.path, "/out/IMG_1234.oppo-final.heic")
        XCTAssertEqual(r.restoredOppoEntries, ["oplus"])
        XCTAssertEqual(fs.files, ["/out/IMG_1234.oppo-final.heic"])
    }

    func testWritebackRejectsPublishedDonorAsTarget() async {
        let fs = FakeFS()
        let existing = RoundTrip.finalURL(returnedName: returned.lastPathComponent, outputMode: .oppo, outputRoot: out)
        fs.files = [existing.path]
        do {
            _ = try await RoundTrip.writeback(donor: existing, returned: returned, outputMode: .oppo, restoreWatermark: true,
                                              outputRoot: out, scratchRoot: scratch,
                                              backend: FakeWriteback(fs: fs, report: WritebackReport(success: true)), fileSystem: fs)
            XCTFail()
        } catch { XCTAssertEqual(error as? ConversionJobError, .samePath) }
        XCTAssertEqual(fs.files, [existing.path])
        XCTAssertTrue(fs.log.isEmpty)
    }

    func testFailedPublicationKeepsPreviousResultForRetry() async throws {
        let fs = FakeFS()
        let existing = RoundTrip.finalURL(returnedName: returned.lastPathComponent, outputMode: .apple, outputRoot: out)
        fs.files = [existing.path]
        let backend = FakeWriteback(fs: fs, report: WritebackReport(success: true, outputValid: true))
        fs.failMove = true
        do {
            _ = try await RoundTrip.writeback(donor: nil, returned: returned, outputMode: .apple, restoreWatermark: false,
                                              outputRoot: out, scratchRoot: scratch, backend: backend, fileSystem: fs)
            XCTFail()
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace) }
        XCTAssertEqual(fs.files, [existing.path])
        fs.failMove = false
        let (url, _) = try await RoundTrip.writeback(donor: nil, returned: returned, outputMode: .apple, restoreWatermark: false,
                                                    outputRoot: out, scratchRoot: scratch, backend: backend, fileSystem: fs)
        XCTAssertEqual(url, existing)
        XCTAssertEqual(fs.files, [existing.path])
    }

    func testInvalidOutputIsRejected() async {
        let fs = FakeFS()
        do {
            _ = try await RoundTrip.writeback(donor: donor, returned: returned, outputMode: .apple, restoreWatermark: false,
                                              outputRoot: out, scratchRoot: scratch,
                                              backend: FakeWriteback(fs: fs, report: WritebackReport(success: true, outputValid: false)), fileSystem: fs)
            XCTFail()
        } catch {
            if case .writebackFailed = error as? RoundTripError {} else { XCTFail("\(error)") }
        }
        XCTAssertTrue(fs.files.isEmpty)
    }
}
