import Foundation
import XCTest
@testable import XDRemuxModel

final class GallerySettingsTests: XCTestCase {
    func testGallerySelectionDoesNotRouteOrdinaryPhotosOrCarryPermissions() throws {
        let prior = Data(#"{"motionPhotoDefaultMode":"android","androidMotionTarget":"honor","motionFormat":"jpeg","allowLossy":true,"allowMotionFallback":true}"#.utf8)
        var settings = try JSONDecoder().decode(ConversionConfig.self, from: prior)
        XCTAssertEqual(settings.effectiveMotionMode(nil), .android)
        XCTAssertEqual(settings.androidMotion, AndroidMotionOptions(target: .honor, format: .jpeg))
        XCTAssertNil(settings.allowLossy)
        XCTAssertNil(settings.allowMotionFallback)
        settings.outputTarget = .appleHeic
        settings.applePhotographicStyles3 = true
        settings.applePortrait = true
        settings.inferenceBackend = "portable"
        settings.gainMap444 = true
        settings.allowLossy = true
        settings.allowMotionFallback = true
        let encoded = try JSONEncoder().encode(settings)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("allow"))
        let still = settings.conversionRequest(motion: nil)
        XCTAssertNil(still.androidMotionTarget)
        XCTAssertNil(still.motionFormat)
        XCTAssertEqual(still.inferenceBackend, "portable")
        let android = settings.conversionRequest(motion: .android)
        XCTAssertFalse(android.needsAppleLiveEdits)
        XCTAssertFalse(android.gainMap444)
        XCTAssertNil(android.inferenceBackend)
        XCTAssertEqual(android.androidMotionTarget, "honor")
        XCTAssertNil(android.allowLossy)
        XCTAssertNil(android.allowMotionFallback)
        XCTAssertEqual(settings.conversionRequest(motion: .stillAndVideo), still)
        XCTAssertNil(RoundTrip.editCopyConfig(base: settings).conversionRequest(motion: .still).androidMotionTarget)
    }

    func testQueueReservesSingleFileAtTheActualExtensionAndKeepsMPSuffix() {
        var settings = ConversionConfig()
        settings.outputContainer = .jpeg
        let root = URL(fileURLWithPath: "/out")
        let first = OutputPlanner.queueDestination(forInput: "Camera_MP.HEIC", config: settings, root: root,
            live: .stillOnly, motion: .android, protected: [], exists: { _ in true })
        XCTAssertEqual(first.still.lastPathComponent, "Camera_MP.jpg")
        XCTAssertEqual(first.paths, ["/out/camera_mp.jpg"])
        let second = OutputPlanner.queueDestination(forInput: "Camera.HEIC", config: settings, root: root,
            live: .stillOnly, motion: .android, protected: first.paths, exists: { _ in false })
        XCTAssertEqual(second.still.lastPathComponent, "Camera (2)_MP.jpg")
    }

    func testLegacyJournalAndPortableOverrideRemainIndependent() throws {
        let old = try JSONDecoder().decode(PhotoOptions.self, from: Data(#"{"outputTarget":"appleHeic","applePhotographicStyles3":true}"#.utf8))
        var defaults = ConversionConfig()
        defaults.outputTarget = .appleHeic
        defaults.applePhotographicStyles3 = true
        defaults.inferenceBackend = "portable"
        defaults.modelsDir = "/Models/本地 模型"
        defaults.modelProfile = "standard"
        XCTAssertNil(defaults.applying(old).inferenceBackend)
        let saved = PhotoOptions(from: defaults)
        let roundTrip = try JSONDecoder().decode(PhotoOptions.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(ConversionConfig().applying(roundTrip), defaults)
        let legacy = try JSONDecoder().decode(ConversionConfig.self, from: Data(#"{"motionPhotoDefaultMode":"stillAndVideo"}"#.utf8))
        XCTAssertEqual(legacy.effectiveMotionMode(nil), .stillAndVideo)
        XCTAssertEqual(legacy.androidMotion, AndroidMotionOptions())
    }

    func testCheckpointAndJournalKeepTheLastOutputAndNextSelectionSeparate() throws {
        let output = AndroidMotionOutput(request: AndroidMotionOptions(target: .huawei, format: .jpeg),
            effectiveTarget: .standard, layout: "android-standard", container: .jpeg, lossy: true, jpegGainMap: true, jpegQuality: 90,
            omittedResources: ["samsungSEF"], requiresFallbackConfirmation: true)
        var record = QueueJournal.Record(sourceName: "A.heic", inputPath: "/in/\(UUID().uuidString)-A.heic", status: .succeeded,
            outputPath: "/out/A_MP.jpg", outcome: ConversionOutcome(success: true, androidMotion: output),
            motionMode: .android)
        record.androidMotionOverride = .init(target: .vivo, format: .source)
        record.motionPhoto = MotionPhotoInfo(sourceKind: "samsung")
        let persisted = try JSONEncoder().encode(QueueJournal(records: [record]))
        let journal = try JSONDecoder().decode(QueueJournal.self, from: persisted)
        let lines = FlutterCheckpoint.from(journal: journal, config: ConversionConfig(), appVersion: "native-1.5").jsonl()
        let flutter = FlutterCheckpoint.from(journal: journal, config: ConversionConfig(), appVersion: "1.5")
        XCTAssertEqual(flutter.journalRecords().first?.sourceName, URL(fileURLWithPath: record.inputPath).lastPathComponent)
        XCTAssertTrue(lines.contains(#""completedMotionPhotoMode":"android""#))
        XCTAssertTrue(lines.contains(#""androidMotionTarget":"huawei""#))
        XCTAssertTrue(lines.contains(#""jpegGainMap":true"#))
        XCTAssertFalse(lines.contains("allowLossy"))
        XCTAssertFalse(lines.contains("allowMotionFallback"))
        let restored = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: lines)?.journalRecords().first)
        XCTAssertEqual(restored.sourceName, "A.heic")
        XCTAssertEqual(restored.androidMotionOverride, record.androidMotionOverride)
        XCTAssertEqual(restored.outcome?.androidMotion, output)
        XCTAssertEqual(restored.config?.jpegQuality, 90)
        XCTAssertEqual(restored.outputPath, "/out/A_MP.jpg")
        XCTAssertNil(restored.pairedVideoPath)
        XCTAssertNil(restored.extraVideoPaths)
    }
}
