import Foundation
import XCTest
@testable import XDRemuxModel

final class ConversionConfigTests: XCTestCase {
    func testLivePhotoAutoFollowsTheCurrentPhotoTarget() {
        var defaults = ConversionConfig()
        defaults.outputTarget = .appleHeic
        XCTAssertEqual(defaults.effectiveAppleLivePhotoMode, .appleLivePhoto)

        var photo = PhotoOptions()
        photo.outputTarget = .oppoHeic
        XCTAssertEqual(defaults.applying(photo).effectiveAppleLivePhotoMode, .googleHeic)
        photo.outputTarget = .hdrJpeg
        XCTAssertEqual(defaults.applying(photo).effectiveAppleLivePhotoMode, .googleJpeg)

        XCTAssertEqual(defaults.outputTarget, .appleHeic)
    }

    func testLivePhotoMenuPreviewsAutoIndependentlyOfTheSelectedMode() throws {
        var config = ConversionConfig()
        config.outputTarget = .hdrJpeg
        for mode in AppleLivePhotoMode.allCases {
            config.appleLivePhotoDefaultPolicy = try XCTUnwrap(AppleLivePhotoDefaultPolicy(rawValue: mode.rawValue))
            XCTAssertEqual(AppleLivePhotoDefaultPolicy.auto.resolved(for: config.outputTarget), .googleJpeg)
            XCTAssertEqual(config.effectiveAppleLivePhotoMode, mode)
        }
    }

    func testOutputReservationsProtectInputsPairsAndOtherResults() {
        var config = ConversionConfig()
        config.fileNameSuffix = ""
        config.livePhotoBundle = false
        let root = URL(fileURLWithPath: "/photos", isDirectory: true)
        func plan(_ mode: AppleLivePhotoMode, protecting paths: Set<String>) -> (still: URL, paths: Set<String>) {
            OutputPlanner.queueDestination(forInput: "A.HEIC", config: config, root: root,
                                           live: mode, motion: nil, protected: paths,
                                           exists: { $0.lastPathComponent == "A (2).mov" })
        }
        let source = plan(.stillOnly, protecting: ["/photos/a.heic"])
        XCTAssertEqual(source.still.lastPathComponent, "A (2).heic")
        let loose = plan(.appleLivePhoto, protecting: ["/photos/a.mov"])
        XCTAssertEqual(loose.paths, ["/photos/a (3).mov", "/photos/a (3).heic"])
        let google = plan(.googleJpeg, protecting: [])
        XCTAssertEqual(google.still.lastPathComponent, "A_MP.jpg")
        XCTAssertEqual(plan(.googleJpeg, protecting: google.paths).still.lastPathComponent, "A (2)_MP.jpg")
        #if os(macOS)
        config.livePhotoBundle = true
        let package = URL(fileURLWithPath: "/photos/A.pvt", isDirectory: true)
        XCTAssertEqual(plan(.appleLivePhoto, protecting: [package.standardizedFileURL.path.lowercased()]).paths,
                       ["/photos/a (2).pvt"])
        #endif
    }

    func testGainMap444RequiresAppleHEIC() throws {
        var config = try JSONDecoder().decode(ConversionConfig.self, from: Data("{}".utf8))
        XCTAssertFalse(config.gainMap444)
        config.gainMap444 = true
        XCTAssertEqual(config.rustConfig.strictTmap, 0)
        config.outputTarget = .appleHeic
        let restored = try JSONDecoder().decode(ConversionConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(restored.rustConfig.strictTmap, 0x80)
        config.outputTarget = .hdrJpeg
        XCTAssertEqual(config.rustConfig.strictTmap, 0)
    }

    func testDefaultsMatchDart() {
        let c = ConversionConfig()
        // The one deliberate difference from the Dart defaults: the Apple
        // app follows the device language until the user picks one.
        XCTAssertEqual(c.language, .system)
        XCTAssertEqual(c.family, .auto)
        XCTAssertEqual(c.outputMode, .oppo)
        XCTAssertEqual(c.oppoCompatibility, .on)
        XCTAssertEqual(c.oppoCameraTail, .automatic)
        XCTAssertEqual(c.maxConcurrentJobs, 4)
        XCTAssertEqual(c.fileNameSuffix, "_iso")
        XCTAssertTrue(c.skipExisting)
        XCTAssertEqual(c.motionPhotoDefaultMode, .livePhotoPair)
    }

    /// A record as written by the Flutter app's `ConversionConfig.toJson()`.
    func testDecodesDartRecord() throws {
        let json = """
        {"language":"english","family":"x7","backend":"rust","outputMode":"apple",
         "outputDirectory":"/tmp/out","oppoCompatibility":"isoGraph","oppoCameraTail":"preserveNoHdr",
         "strictTmap":true,"applePhotographicStyles":true,"applePortrait":false,
         "applePhotographicStyles3":true,"skipExisting":false,"maxConcurrentJobs":2,
         "fileNameSuffix":"_hdr","categorizeOutputByMode":true,"autoSaveToGallery":true,
         "hardwareEncode":false,"motionPhotoDefaultMode":"stillAndVideo"}
        """
        let c = try JSONDecoder().decode(ConversionConfig.self, from: Data(json.utf8))
        XCTAssertEqual(c.language, .english)
        XCTAssertEqual(c.family, .x7)
        XCTAssertEqual(c.outputMode, .apple)
        XCTAssertEqual(c.outputDirectory, "/tmp/out")
        XCTAssertEqual(c.oppoCompatibility, .isoGraph)
        XCTAssertEqual(c.oppoCameraTail, .preserveNoHdr)
        XCTAssertEqual(c.rustConfig.strictTmap, 0)
        XCTAssertTrue(c.applePhotographicStyles3)
        XCTAssertEqual(c.maxConcurrentJobs, 2)
        XCTAssertEqual(c.fileNameSuffix, "_hdr")
        XCTAssertEqual(c.motionPhotoDefaultMode, .stillAndVideo)
        // The Dart record predates the encoder choice: its `false` is the old
        // hardware-path default and must not select the alternative encoder.
        XCTAssertTrue(c.hardwareEncode)
    }

    // MARK: - encoder choice migration

    func testEncoderChoiceDefaultsToSystemEncoder() {
        let c = ConversionConfig()
        XCTAssertTrue(c.hardwareEncode)
        XCTAssertEqual(c.encoderChoiceVersion, ConversionConfig.currentEncoderChoiceVersion)
    }

    /// Records saved before the switch became an encoder choice carry no
    /// version. Whatever they stored, they start on the system encoder.
    func testLegacyRecordIsMigratedToSystemEncoder() throws {
        for stored in ["false", "true"] {
            let json = #"{"outputMode":"apple","hardwareEncode":\#(stored),"maxConcurrentJobs":3}"#
            let c = try JSONDecoder().decode(ConversionConfig.self, from: Data(json.utf8))
            XCTAssertTrue(c.hardwareEncode, "legacy \(stored)")
            XCTAssertEqual(c.encoderChoiceVersion, ConversionConfig.currentEncoderChoiceVersion)
            XCTAssertEqual(c.outputMode, .apple, "other settings survive the migration")
            XCTAssertEqual(c.maxConcurrentJobs, 3)
        }
    }

    /// Once a record carries the version, the stored choice is respected.
    func testVersionedRecordKeepsTheChoice() throws {
        for stored in [false, true] {
            let json = #"{"hardwareEncode":\#(stored),"encoderChoiceVersion":1}"#
            let c = try JSONDecoder().decode(ConversionConfig.self, from: Data(json.utf8))
            XCTAssertEqual(c.hardwareEncode, stored)
        }
    }

    /// The migration happens once: load a legacy record, save it, then a
    /// later choice of the alternative encoder survives the next load.
    func testMigrationThroughTheSettingsStoreHappensOnce() throws {
        final class Box: @unchecked Sendable { var data: Data? }
        let box = Box()
        box.data = Data(#"{"hardwareEncode":false,"fileNameSuffix":"_x"}"#.utf8)
        let store = SettingsStore(read: { box.data }, write: { box.data = $0 })

        var config = store.load()
        XCTAssertTrue(config.hardwareEncode)
        XCTAssertEqual(config.fileNameSuffix, "_x")
        try store.save(config)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(box.data)) as? [String: Any])
        XCTAssertEqual(saved["encoderChoiceVersion"] as? Int, ConversionConfig.currentEncoderChoiceVersion)
        XCTAssertEqual(saved["hardwareEncode"] as? Bool, true)

        config.hardwareEncode = false
        try store.save(config)
        XCTAssertFalse(store.load().hardwareEncode, "a choice made after the migration is kept")
    }

    func testMissingKeysFallBackToDefaults() throws {
        let c = try JSONDecoder().decode(ConversionConfig.self, from: Data("{}".utf8))
        XCTAssertEqual(c, ConversionConfig())
    }

    func testRoundTripKeepsDartKeys() throws {
        var c = ConversionConfig()
        c.outputMode = .apple
        c.applePortrait = true
        let data = try JSONEncoder().encode(c)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["outputMode"] as? String, "apple")
        XCTAssertEqual(object["oppoCompatibility"] as? String, "on")
        XCTAssertEqual(object["motionPhotoDefaultMode"] as? String, "livePhotoPair")
        XCTAssertEqual(try JSONDecoder().decode(ConversionConfig.self, from: data), c)
    }

    func testRustValuesMatchFfiContract() {
        XCTAssertEqual(OppoCompatMode.off.rustValue, 0)
        XCTAssertEqual(OppoCompatMode.auto.rustValue, 1)
        XCTAssertEqual(OppoCompatMode.on.rustValue, 2)
        XCTAssertEqual(OppoCompatMode.isoGraph.rustValue, 6)
        XCTAssertEqual(OppoCameraTailMode.automatic.rustValue, 255)
        XCTAssertEqual(OppoCameraTailMode.preserveNoHdr.rustValue, 9)
    }

    func testAppleOutputDropsOppoPrivateData() {
        var c = ConversionConfig()
        c.outputMode = .apple
        c.oppoCompatibility = .on
        c.oppoCameraTail = .preserve
        c.applePhotographicStyles3 = true
        let r = c.rustConfig
        XCTAssertEqual(r.oppoCompat, 0)
        XCTAssertEqual(r.oppoCameraTail, 0)
        XCTAssertEqual(r.applePhotographicStyles, 1, "PS3 implies the 2023 styles graph")
        XCTAssertEqual(r.applePortrait, 0)
    }

    func testOppoOutputDefaults() {
        let r = ConversionConfig().rustConfig
        XCTAssertEqual(r, RustConvertConfig(oppoCompat: 2, oppoCameraTail: 255, strictTmap: 0,
                                            applePhotographicStyles: 0, applePortrait: 0))
    }

    func testApplyingPhotoOptionsOverridesOnlyPerItemFields() {
        var base = ConversionConfig()
        base.fileNameSuffix = "_custom"
        base.maxConcurrentJobs = 2
        XCTAssertEqual(base.applying(nil), base)

        let opts = PhotoOptions(outputMode: .apple, applePhotographicStyles: false,
                                applePhotographicStyles3: true, applePortrait: true)
        let effective = base.applying(opts)
        XCTAssertEqual(effective.outputMode, .apple)
        XCTAssertFalse(effective.applePhotographicStyles)
        XCTAssertTrue(effective.applePhotographicStyles3)
        XCTAssertTrue(effective.applePortrait)
        XCTAssertEqual(effective.fileNameSuffix, "_custom")
        XCTAssertEqual(effective.maxConcurrentJobs, 2)
        XCTAssertEqual(PhotoOptions(from: effective), opts)
    }
}
