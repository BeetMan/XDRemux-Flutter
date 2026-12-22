import XCTest
@testable import XDRemuxModel

final class FlutterCheckpointTests: XCTestCase {
    /// Lines as `checkpoint_model.dart` writes them (Dart local time, microseconds).
    let flutterJSONL = """
    {"type":"header","configHash":"1a2b3c4d","totalJobs":3,"startedAt":"2026-10-30T21:00:00.123456","appVersion":"0.4.6"}
    {"type":"item","inputPath":"/Users/me/Pictures/a.heic","outputPath":"/Users/me/Pictures/a_iso.heic","status":"converted","inputSize":10,"inputMtimeMs":1,"finishedAt":"2026-10-30T21:01:00.000000","captureModeKey":"master","captureModeFolderName":"大师模式","hdrKind":"uhdr","family":"x7","motionPhotoMode":"livePhotoPair","motionPhoto":{"durationMs":3000}}
    {"type":"item","inputPath":"/Users/me/Pictures/b.heic","outputPath":"/Users/me/Pictures/b_iso.heic","status":"skippedPolicy","inputSize":0,"inputMtimeMs":0,"policyReason":"华为 HDR 原生兼容 Apple Photos，无需转换","huaweiHdr":true,"motionPhotoMode":"still"}
    {"type":"item","inputPath":"/Users/me/Pictures/c.jpg","outputPath":"/Users/me/Pictures/c_iso.heic","status":"failed","inputSize":0,"inputMtimeMs":0,"error":"boom","motionPhotoMode":"livePhotoPair"}
    not json at all
    """

    func testParsesFlutterLinesAndSkipsGarbage() throws {
        let cp = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: flutterJSONL))
        XCTAssertEqual(cp.header.configHash, "1a2b3c4d")
        XCTAssertEqual(cp.header.totalJobs, 3)
        XCTAssertEqual(cp.items.count, 3)
        XCTAssertEqual(cp.items[0].status, .converted)
        XCTAssertEqual(cp.items[0].captureModeFolderName, "大师模式")
        XCTAssertNotNil(cp.items[0].finishedAt)
        XCTAssertEqual(cp.items[1].huaweiHdr, true)
        XCTAssertEqual(cp.items[2].error, "boom")
        XCTAssertNil(FlutterCheckpoint.parse(jsonl: ""))
        XCTAssertNil(FlutterCheckpoint.parse(jsonl: "{\"type\":\"item\"}"))
    }

    func testMixedQueueRestoresOverridesAndKeepsInheritedModes() throws {
        let lines = """
        {"type":"header","configHash":"","totalJobs":3,"startedAt":"2026-12-22T12:00:00","appVersion":"1.5.0"}
        {"type":"item","inputPath":"/A.heic","outputPath":"","inputSize":1,"inputMtimeMs":2,"status":"pending","photoOptions":null,"motionPhotoMode":"livePhotoPair","motionPhotoModeOverride":null}
        {"type":"item","inputPath":"/B.heic","outputPath":"","inputSize":1,"inputMtimeMs":2,"status":"pending","photoOptions":{"outputTarget":"appleHeic","applePhotographicStyles3":true,"gainMap444":true,"jpegQuality":95}}
        {"type":"item","inputPath":"/C.HEIC","outputPath":"/C_MP.jpg","inputSize":1,"inputMtimeMs":2,"status":"converted","photoOptions":{"outputTarget":"hdrJpeg","jpegQuality":90},"appleLiveMoviePath":"/C.mov","appleLivePhotoMode":"googleJpeg","appleLivePhotoModeOverride":"followOutputTarget","completedPhotoOptions":{"outputTarget":"hdrJpeg","jpegQuality":90}}
        """
        let parsed = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: lines))
        let journal = QueueJournal(records: parsed.journalRecords())
        let json = FlutterCheckpoint.from(journal: journal, config: ConversionConfig(), appVersion: "test").jsonl()
        let restored = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: json))
        XCTAssertEqual(restored.items.count, 3)
        XCTAssertEqual(restored.items.last?.appleLivePhotoModeOverride, "followOutputTarget")
        XCTAssertTrue(json.contains(#""outputTarget":"hdrJpeg""#))
        for records in [journal.records, restored.journalRecords()] {
            XCTAssertNil(records[0].options)
            XCTAssertNil(records[0].motionMode)
            XCTAssertEqual(records[1].options?.outputTarget, .appleHeic)
            XCTAssertEqual(records[1].options?.applePhotographicStyles3, true)
            XCTAssertEqual(records[1].options?.gainMap444, true)
            XCTAssertEqual(records[2].status, .succeeded)
            XCTAssertEqual(records[2].config?.jpegQuality, 90)
            XCTAssertEqual(records[2].appleLivePhotoModeOverride, .auto)
            XCTAssertEqual(records[2].appleLivePhotoMode, .googleJpeg)
        }
    }

    func testLegacyHEICOptionsStayHEICWhenTheDefaultBecomesJPEG() throws {
        let json = #"{"outputMode":"apple","applePhotographicStyles":true,"applePhotographicStyles3":false,"applePortrait":false}"#
        let old = try JSONDecoder().decode(PhotoOptions.self, from: Data(json.utf8))
        var defaults = ConversionConfig()
        defaults.outputTarget = .hdrJpeg
        defaults.gainMap444 = true
        XCTAssertEqual(defaults.applying(old).outputTarget, .appleHeic)
        XCTAssertTrue(defaults.applying(old).gainMap444)
    }

    func testRoundTripThroughJSONL() throws {
        let cp = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: flutterJSONL))
        let text = cp.jsonl()
        XCTAssertTrue(text.hasPrefix("{\"appVersion\":\"0.4.6\",\"configHash\":\"1a2b3c4d\""))
        XCTAssertTrue(text.contains("\"type\":\"header\""))
        let again = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: text))
        XCTAssertEqual(again.items.map(\.inputPath), cp.items.map(\.inputPath))
        XCTAssertEqual(again.items.map(\.status), cp.items.map(\.status))
        XCTAssertEqual(again.items[0].captureModeFolderName, "大师模式")
    }

    func testJournalRecordsMapStatuses() throws {
        let cp = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: flutterJSONL))
        let records = cp.journalRecords()
        // The old pair has no publication inventory to identify its MOV.
        XCTAssertEqual(records.map(\.status), [.pending, .pending, .failed])
        XCTAssertNil(records[0].outputPath)
        XCTAssertEqual(records[0].motionMode, .livePhotoPair)
        XCTAssertEqual(records[0].sourceName, "a.heic")
        XCTAssertNil(records[1].motionMode)
        XCTAssertNil(records[2].motionMode)
        XCTAssertEqual(records[2].errorMessage, "boom")
    }

    func testSplitJPEGUsesPublishedNumberedClipsAndReservesOneFreeStem() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let input = root.appendingPathComponent("source.heic")
        let still = root.appendingPathComponent("A.jpg")
        let motion = root.appendingPathComponent("A.motion (2).mp4")
        let primary = root.appendingPathComponent("A.primary (3).mp4")
        let foreign = root.appendingPathComponent("A.motion.mp4")
        let out = root.appendingPathComponent("restore")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let taken = out.appendingPathComponent("A.primary.mp4")
        for file in [input, still, motion, primary, foreign, taken] {
            try Data(file.lastPathComponent.utf8).write(to: file)
        }
        var config = ConversionConfig()
        config.outputTarget = .hdrJpeg
        var original = QueueJournal.Record(sourceName: "source.heic", inputPath: input.path, status: .succeeded,
            outputPath: still.path, config: config, extraVideoPaths: [motion.path, primary.path])
        original.motionPhoto = MotionPhotoInfo(sourceKind: "oppoLivePhoto", isDualStream: true)
        let exported = FlutterCheckpoint.from(journal: .init(records: [original]), config: .init(), appVersion: "test")
        let parsed = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: exported.jsonl()))
        let item = try XCTUnwrap(parsed.items.first)
        XCTAssertEqual(item.publishedOutputPaths, [still.path, motion.path, primary.path])
        XCTAssertEqual(item.completedMotionPhotoMode, .stillAndVideo)
        XCTAssertEqual(item.completedTarget, .hdrJpeg)
        XCTAssertEqual(item.motionPhoto?.hasSeparatePrimaryVideo, true)
        XCTAssertEqual(item.inputSize, input.lastPathComponent.utf8.count)
        XCTAssertGreaterThan(item.inputMtimeMs, 0)
        let record = try XCTUnwrap(parsed.journalRecords().first)
        XCTAssertNil(record.motionMode)
        XCTAssertEqual(record.extraVideoPaths, [motion.path, primary.path])
        let product = try record.copyCheckpointOutput(to: out, input: input, defaults: .init())
        XCTAssertEqual(product.allFiles.map(\.lastPathComponent), ["A (2).jpg", "A (2).motion.mp4", "A (2).primary.mp4"])
        XCTAssertEqual(try Data(contentsOf: product.extraVideoURLs[0]), Data(motion.lastPathComponent.utf8))
        XCTAssertEqual(try Data(contentsOf: product.extraVideoURLs[1]), Data(primary.lastPathComponent.utf8))
        XCTAssertEqual(try Data(contentsOf: taken), Data(taken.lastPathComponent.utf8))
        try fm.removeItem(at: primary)
        XCTAssertThrowsError(try record.copyCheckpointOutput(to: out, input: input, defaults: .init()))
        XCTAssertFalse(fm.fileExists(atPath: out.appendingPathComponent("A (3).jpg").path))
        XCTAssertFalse(fm.fileExists(atPath: out.appendingPathComponent("A (3).motion.mp4").path))
        XCTAssertEqual(QueueJournal(records: [record]).restored(fileExists: fm.fileExists(atPath:)).records.first?.status, .failed)
    }

    func testCompletionFactsExcludeHistoricalOrUnpublishedCompanions() throws {
        let lines = """
        {"type":"header","configHash":"","totalJobs":4,"startedAt":"2026-12-22T12:00:00","appVersion":"1.5.0"}
        {"type":"item","inputPath":"/a.heic","outputPath":"/a_MP.jpg","inputSize":1,"inputMtimeMs":2,"status":"converted","appleLiveMoviePath":"/a.mov","appleLivePhotoMode":"appleLivePhoto","completedAppleLivePhotoMode":"googleJpeg","publishedOutputPaths":["/a_iso.heic","/a_iso.mov","/a_MP.jpg"]}
        {"type":"item","inputPath":"/b.heic","outputPath":"/b.jpg","inputSize":1,"inputMtimeMs":2,"status":"converted","motionPhoto":{"hasSeparatePrimaryVideo":false},"motionPhotoMode":"stillAndVideo","completedMotionPhotoMode":"still","publishedOutputPaths":["/b.jpg","/b.motion.mp4"]}
        {"type":"item","inputPath":"/c.heic","outputPath":"/c.jpg","inputSize":1,"inputMtimeMs":2,"status":"converted","motionPhoto":{"hasSeparatePrimaryVideo":true},"completedMotionPhotoMode":"stillAndVideo","publishedOutputPaths":["/c.jpg","/c.motion.mp4","/old/c.primary.mp4"]}
        {"type":"item","inputPath":"/d.heic","outputPath":"/d.jpg","inputSize":1,"inputMtimeMs":2,"status":"converted","motionPhoto":{"hasSeparatePrimaryVideo":false},"motionPhotoMode":"still","completedMotionPhotoMode":"stillAndVideo","publishedOutputPaths":["/d.jpg","/d.motion.mp4","/d.primary.mp4","/old/d.motion.mp4"]}
        """
        let records = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: lines)).journalRecords()
        XCTAssertEqual(records.map(\.status), [.succeeded, .succeeded, .pending, .succeeded])
        XCTAssertEqual(records[0].appleLivePhotoMode, .googleJpeg)
        XCTAssertNil(records[0].pairedVideoPath)
        XCTAssertNil(records[1].extraVideoPaths)
        XCTAssertEqual(records[3].extraVideoPaths, ["/d.motion.mp4"])
    }

    func testRestoresLooseAndBundledPairsWithTheirSharedName() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for bundled in [false, true] {
            let dir = bundled ? root.appendingPathComponent("Live.pvt") : root
            if bundled { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
            let url = dir.appendingPathComponent("Live.heic")
            let video = dir.appendingPathComponent("Live.mov")
            let plist = dir.appendingPathComponent("metadata.plist")
            for file in [url, video] + (bundled ? [plist] : []) {
                try Data(file.lastPathComponent.utf8).write(to: file)
            }
            var record = QueueJournal.Record(sourceName: "x.heic", inputPath: "/x.heic", status: .succeeded,
                outputPath: url.path, pairedVideoPath: video.path)
            if bundled {
                record.appleLiveMoviePath = "/x.mov"
                record.appleLivePhotoMode = .appleLivePhoto
            } else {
                record.motionPhoto = MotionPhotoInfo(sourceKind: "oppoLivePhoto")
            }
            let exported = FlutterCheckpoint.from(journal: .init(records: [record]), config: .init(), appVersion: "test")
            let cp = try XCTUnwrap(FlutterCheckpoint.parse(jsonl: exported.jsonl()))
            if bundled {
                XCTAssertEqual(cp.items[0].completedAppleLivePhotoMode, .appleLivePhoto)
                XCTAssertTrue(cp.items[0].publishedOutputPaths?.contains(plist.path) == true)
            } else {
                XCTAssertEqual(cp.items[0].completedMotionPhotoMode, .livePhotoPair)
            }
            let imported = try XCTUnwrap(cp.journalRecords().first)
            let product = try imported.copyCheckpointOutput(to: root, input: url, defaults: .init())
            XCTAssertTrue(product.isLivePhoto)
            XCTAssertEqual(product.outputURL.deletingPathExtension(), product.pairedVideoURL?.deletingPathExtension())
            if bundled {
                let directory = try XCTUnwrap(product.bundleURL)
                XCTAssertEqual(directory.lastPathComponent, "Live (2).pvt")
                XCTAssertTrue(fm.fileExists(atPath: directory.appendingPathComponent("metadata.plist").path))
            } else {
                XCTAssertEqual(product.outputURL.lastPathComponent, "Live (2).heic")
            }
        }
    }

    func testExportFromJournal() {
        let journal = QueueJournal(records: [
            .init(sourceName: "a.heic", inputPath: "~/Library/Caches/XDRemux/inputs/UUID-a.heic", status: .succeeded,
                  outputPath: "~/Documents/outputs/a_iso.heic", outcome: ConversionOutcome(success: true, family: "x7"), motionMode: .still),
            .init(sourceName: "b.heic", inputPath: "/abs/b.heic", status: .running),
            .init(sourceName: "c.heic", inputPath: "/abs/c.heic", status: .failed, errorMessage: "nope"),
        ])
        let cp = FlutterCheckpoint.from(journal: journal, config: ConversionConfig(), appVersion: "0.1.0") {
            QueueJournal.absolute($0, home: "/home")
        }
        XCTAssertEqual(cp.header.totalJobs, 3)
        XCTAssertEqual(cp.header.configHash, FlutterCheckpoint.configHash(ConversionConfig()))
        XCTAssertEqual(cp.items.map(\.status), [.converted, .pending, .failed])
        XCTAssertEqual(cp.items[0].inputPath, "/home/Library/Caches/XDRemux/inputs/UUID-a.heic")
        XCTAssertEqual(cp.items[0].outputPath, "/home/Documents/outputs/a_iso.heic")
        XCTAssertEqual(cp.items[0].motionPhotoMode, "still")
        XCTAssertEqual(cp.items[2].error, "nope")
        XCTAssertNotNil(FlutterCheckpoint.parse(jsonl: cp.jsonl()))
    }

    func testConfigHashIsStableAndSensitive() {
        var a = ConversionConfig(), b = ConversionConfig()
        XCTAssertEqual(FlutterCheckpoint.configHash(a), FlutterCheckpoint.configHash(b))
        b.outputMode = .apple
        XCTAssertNotEqual(FlutterCheckpoint.configHash(a), FlutterCheckpoint.configHash(b))
        a.fileNameSuffix = "_hdr"
        XCTAssertNotEqual(FlutterCheckpoint.configHash(a), FlutterCheckpoint.configHash(ConversionConfig()))
    }
}
