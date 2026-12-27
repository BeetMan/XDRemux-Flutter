import Foundation
import XCTest
import XDRemuxModel
import XDRemuxKit

final class AppleOutputTests: XCTestCase {
    #if os(macOS)
    func testPortableRebuildsStyles3ForStillAndStillOnlyLiveExport() throws {
        let admission = try JSONDecoder().decode(OutputAdmission.self, from: Data(#"{"styles3":"existing texture","portrait":"no depth"}"#.utf8))
        var settings = ConversionConfig()
        settings.outputTarget = .appleHeic
        settings.applePhotographicStyles3 = true
        XCTAssertEqual(admission.reason(for: settings, sourceStyles: 3), "existing texture")
        settings.inferenceBackend = "portable"
        let still = settings.livePhotoRequest(mode: .stillOnly, sourceStyles: 3, sourcePortrait: false)
        XCTAssertTrue(still.usesPortableStyles3)
        XCTAssertNil(admission.reason(for: still, sourceStyles: 3))
        XCTAssertEqual(admission.reason(for: settings, sourceStyles: 2), "existing texture")
        settings.applePortrait = true
        XCTAssertEqual(admission.reason(for: settings, sourceStyles: 3), "no depth")
    }
    #endif

    func testSettingsAndCheckpoint() throws {
        let decoder = JSONDecoder()
        var config = try decoder.decode(ConversionConfig.self, from: Data("{}".utf8))
        XCTAssertEqual(config, ConversionConfig())
        XCTAssertEqual(OutputPlanner.publishedFileName(forInput: "A.jpg", config: config), "A_iso.heic")
        config.outputTarget = .hdrJpeg
        config.jpegQuality = 70
        config.appleLivePhotoDefaultPolicy = .googleJpeg
        config.categorizeOutputByMode = true
        XCTAssertEqual(try decoder.decode(ConversionConfig.self, from: JSONEncoder().encode(config)), config)
        let path = OutputPlanner.publishedURL(forInput: "A.heic", config: config, outputRoot: URL(fileURLWithPath: "/tmp"))
        XCTAssertTrue(path.path.hasSuffix("/HDR JPEG/A_iso.jpg"))
        var record = QueueJournal.Record(sourceName: "A.heic", inputPath: "/A.heic")
        record.sourceStyles = 3
        record.sourcePortrait = false
        record.appleLiveMoviePath = "/A.mov"
        let cp = FlutterCheckpoint.from(journal: QueueJournal(records: [record]), config: config, appVersion: "test")
        let restored = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: cp.jsonl())?.journalRecords().first)
        XCTAssertEqual(restored.sourceStyles, 3)
        XCTAssertEqual(restored.sourcePortrait, false)
        XCTAssertEqual(restored.appleLivePhotoMode, .googleJpeg)
    }

    func testGoogleJPEGUsesStillAdmissionButHEICKeepsTheOriginal() throws {
        let admission = try JSONDecoder().decode(OutputAdmission.self, from: Data(#"{"jpeg":"no HDR detail"}"#.utf8))
        var settings = ConversionConfig()
        settings.outputTarget = .hdrJpeg
        XCTAssertNotNil(admission.reason(for: settings))
        XCTAssertNotNil(admission.reason(for: settings, liveMode: .googleJpeg))
        XCTAssertNil(admission.reason(for: settings, liveMode: .googleHeic))
        let bad = try JSONDecoder().decode(OutputAdmission.self, from: Data(#"{"unusable":"broken"}"#.utf8))
        XCTAssertEqual(bad.reason(for: settings, liveMode: .googleHeic), "broken")
    }

    private func sample(_ name: String) throws -> URL {
        guard let folder = ProcessInfo.processInfo.environment["XDREMUX_APPLE_SAMPLE_DIR"] else {
            throw XCTSkip("Set XDREMUX_APPLE_SAMPLE_DIR to the Apple and ProXDR fixtures directory")
        }
        let url = URL(fileURLWithPath: folder).appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip(name) }
        return url
    }

    func testCachedAdmissionMatchesIndividualPlans() async throws {
        let engine = XDRemuxEngine()
        for name in ["IMG20260807144352.heic", "IMG_0015.HEIC", "IMG_3715.HEIC"] {
            let path = try sample(name).path
            let options = try await engine.outputAdmission(path: path)
            for target in OutputTarget.allCases {
                for style in (target == .appleHeic ? [0, 2, 3] : [0]) {
                    for portrait in (target == .appleHeic ? [false, true] : [false]) {
                        var config = ConversionConfig()
                        config.outputTarget = target
                        config.applePhotographicStyles = style == 2
                        config.applePhotographicStyles3 = style == 3
                        config.applePortrait = portrait
                        let plan = try await engine.planOutput(path: path, config: config)
                        XCTAssertEqual(options.reason(for: config), plan.policy?.reason ?? plan.convertError, name)
                    }
                }
            }
            let restored = try JSONDecoder().decode(OutputAdmission.self, from: JSONEncoder().encode(options))
            XCTAssertEqual(restored, options)
            XCTAssertNil(restored.reason(for: ConversionConfig(), liveMode: .googleHeic))
        }
    }

    func testAppleDetails() async throws {
        let engine = XDRemuxEngine()
        for name in ["IMG_0015.HEIC", "IMG_3715.HEIC"] {
            let details = try await engine.decodedPhotoDetails(path: sample(name).path)
            XCTAssertEqual(details.hdrKind, "iso")
            XCTAssertGreaterThan(try XCTUnwrap(details.edrScale), 1)
            XCTAssertGreaterThan(try XCTUnwrap(details.gainMapMax), 0)
            XCTAssertNotNil(details.apple?.version)
            XCTAssertTrue(details.privateVendorBlocks.contains { $0.brand == "apple" })
        }
    }

    func testUneditedLivePhotoUsesOriginalStill() async throws {
        let admission = try JSONDecoder().decode(OutputAdmission.self, from: Data(#"{"apple":"no gain map","styles3":"no style support"}"#.utf8))
        var settings = ConversionConfig()
        settings.outputTarget = .appleHeic
        XCTAssertNil(admission.reason(for: settings, liveMode: .appleLivePhoto))
        XCTAssertNotNil(admission.reason(for: settings))
        settings.applePhotographicStyles3 = true
        XCTAssertNotNil(admission.reason(for: settings, liveMode: .appleLivePhoto))
        settings.applePhotographicStyles3 = false
        settings.livePhotoBundle = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = XDRemuxEngine()
        let still = try sample("IMG_3715.HEIC")
        let movie = try sample("IMG_3715.mov")
        let job = ConversionJob(backend: engine, scratchRoot: root, outputRoot: root)
        let product = try await job.run(input: still, config: settings, appleLiveMovie: movie)
        XCTAssertEqual(try Data(contentsOf: product.outputURL), try Data(contentsOf: still))
        let paired = try XCTUnwrap(product.pairedVideoURL)
        let result = try await engine.verifyAppleLivePair(still: product.outputURL.path, movie: paired.path)
        XCTAssertTrue(result.paired)
    }

    func testJPEGQuality() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = XDRemuxEngine()
        let job = ConversionJob(backend: engine, scratchRoot: root, outputRoot: root)
        var config = ConversionConfig()
        config.outputTarget = .hdrJpeg
        config.applePhotographicStyles3 = true
        let plan = try await engine.planOutput(path: sample("IMG20260807144352.heic").path, config: config)
        XCTAssertEqual(plan.convertible, true)
        XCTAssertEqual(plan.output?.container, "jpeg")
        XCTAssertEqual(plan.output?.lossy, true)
        var sizes = [Int]()
        for q in [70, 95] {
            config.jpegQuality = q
            let product = try await job.run(input: sample("IMG20260807144352.heic"), config: config)
            let valid = try await engine.verifyHDRJPEGOutput(path: product.outputURL.path)
            XCTAssertTrue(valid)
            if #available(macOS 15, iOS 18, *) {
                XCTAssertTrue(ImageLoading.hasGainMap(at: product.outputURL))
                let hdr = try XCTUnwrap(ImageLoading.hdrImage(at: product.outputURL))
                let sdr = try XCTUnwrap(ImageLoading.sdrImage(at: product.outputURL))
                XCTAssertEqual(hdr.width, sdr.width)
                XCTAssertGreaterThan(hdr.contentHeadroom, sdr.contentHeadroom)
            }
            sizes.append(try XCTUnwrap(product.outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize))
        }
        XCTAssertLessThan(sizes[0], sizes[1])
    }

    func testLiveOutputs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = XDRemuxEngine()
        let job = ConversionJob(backend: engine, scratchRoot: root, outputRoot: root)
        let still = try sample("IMG_3715.HEIC")
        let movie = try sample("IMG_3715.mov")
        let discovery = try await engine.discoverAppleLiveMovie(still: still.path)
        XCTAssertTrue(discovery.found)
        var config = ConversionConfig()
        config.applePhotographicStyles3 = true
        config.skipExisting = false
        for mode in [AppleLivePhotoMode.googleHeic, .googleJpeg, .appleLivePhoto, .appleLivePhoto] {
            let product = try await job.run(input: still, config: config, appleLiveMovie: movie, appleLiveMode: mode)
            if mode == .appleLivePhoto {
                XCTAssertEqual(product.bundleURL != nil, config.livePhotoBundle)
                let pair = try await engine.verifyAppleLivePair(still: product.outputURL.path, movie: XCTUnwrap(product.pairedVideoURL).path)
                XCTAssertTrue(pair.paired)
                let styled = try await engine.verifyStyles3Output(path: product.outputURL.path)
                XCTAssertTrue(styled)
                if config.livePhotoBundle {
                    let reused = try await job.run(input: product.outputURL, config: config,
                                                   appleLiveMovie: product.pairedVideoURL,
                                                   appleLiveMode: .appleLivePhoto, sourceStyles: 3)
                    XCTAssertNotNil(reused.bundleURL)
                }
                config.livePhotoBundle = false
            } else {
                XCTAssertEqual(product.outputURL.pathExtension, mode == .googleJpeg ? "jpg" : "heic")
                XCTAssertEqual(product.outputURL.deletingPathExtension().lastPathComponent, "IMG_3715_MP")
                XCTAssertEqual(product.allFiles.count, 1)
            }
        }
    }
}
