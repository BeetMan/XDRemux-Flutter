import Foundation

// Mirrors apps/flutter/lib/models/app_models.dart. Enum raw values and JSON
// keys are kept identical to the Dart `name`s so settings and checkpoints can
// be read by either front-end (docs/plans/apple-native.md §3 P2).

/// UI language. `system` follows the device; the Flutter app only knows
/// the explicit two, so a checkpoint from it never carries `system`.
public enum AppLanguage: String, Codable, CaseIterable, Sendable {
    case system, chinese, english

    /// The `.lproj` folder / `Locale` identifier, `nil` for `system`.
    public var localeIdentifier: String? {
        switch self {
        case .system: return nil
        case .chinese: return "zh-Hans"
        case .english: return "en"
        }
    }
}

public enum Family: String, Codable, CaseIterable, Sendable {
    case auto, x6, x7
}

public enum OutputMode: String, Codable, CaseIterable, Sendable {
    /// "OPPO 兼容 / OPPO Compatible"
    case oppo
    /// "Apple 标准 / Apple Standard"
    case apple
}

/// Maps to Rust `ConvertConfig.oppo_compat`.
public enum OppoCompatMode: String, Codable, CaseIterable, Sendable {
    case auto, on, tail, iso, isoNoLocal, isoGraph, off

    public var rustValue: UInt8 {
        switch self {
        case .off: return 0
        case .auto: return 1
        case .on: return 2
        case .tail: return 3
        case .iso: return 4
        case .isoNoLocal: return 5
        case .isoGraph: return 6
        }
    }
}

/// Maps to Rust `ConvertConfig.oppo_camera_tail`; 255 lets Rust choose.
public enum OppoCameraTailMode: String, Codable, CaseIterable, Sendable {
    case automatic, off, watermark, compact, preserve
    case preserveWithoutPortrait
    case preserveWithoutPortraitOrPrivateHdr
    case preserveWithoutPrivateUhdr
    case preserveWithoutPrivateHdr
    case preserveNoUhdr
    case preserveNoHdr

    public var rustValue: UInt8 {
        switch self {
        case .automatic: return 255
        case .off: return 0
        case .watermark: return 1
        case .compact: return 2
        case .preserve: return 3
        case .preserveWithoutPortrait: return 4
        case .preserveWithoutPortraitOrPrivateHdr: return 5
        case .preserveWithoutPrivateUhdr: return 6
        case .preserveWithoutPrivateHdr: return 7
        case .preserveNoUhdr: return 8
        case .preserveNoHdr: return 9
        }
    }
}

public enum MotionPhotoMode: String, Codable, CaseIterable, Sendable {
    case livePhotoPair, still, stillAndVideo
}

/// Per-photo override of the conversion options shown on the detail page.
/// When `nil` on a queue item, the item follows the global `ConversionConfig`;
/// once set on an item, changes to the global config or to other items leave
/// this item's choice intact until reset.
public struct PhotoOptions: Codable, Equatable, Sendable {
    public var outputMode: OutputMode
    public var applePhotographicStyles: Bool
    public var applePhotographicStyles3: Bool
    public var applePortrait: Bool

    public init(outputMode: OutputMode = .oppo,
                applePhotographicStyles: Bool = false,
                applePhotographicStyles3: Bool = false,
                applePortrait: Bool = false) {
        self.outputMode = outputMode
        self.applePhotographicStyles = applePhotographicStyles
        self.applePhotographicStyles3 = applePhotographicStyles3
        self.applePortrait = applePortrait
    }

    public init(from config: ConversionConfig) {
        self.outputMode = config.outputMode
        self.applePhotographicStyles = config.applePhotographicStyles
        self.applePhotographicStyles3 = config.applePhotographicStyles3
        self.applePortrait = config.applePortrait
    }
}

/// The five bytes Rust reads. Everything else in `ConversionConfig` is
/// front-end policy (output location, concurrency, naming, …).
public struct RustConvertConfig: Equatable, Sendable {
    public var oppoCompat: UInt8
    public var oppoCameraTail: UInt8
    public var strictTmap: UInt8
    public var applePhotographicStyles: UInt8
    public var applePortrait: UInt8

    public init(oppoCompat: UInt8, oppoCameraTail: UInt8, strictTmap: UInt8,
                applePhotographicStyles: UInt8, applePortrait: UInt8) {
        self.oppoCompat = oppoCompat
        self.oppoCameraTail = oppoCameraTail
        self.strictTmap = strictTmap
        self.applePhotographicStyles = applePhotographicStyles
        self.applePortrait = applePortrait
    }
}

/// Persistent conversion settings. Defaults match the Dart constructor.
public struct ConversionConfig: Codable, Equatable, Sendable {
    public var language: AppLanguage = .system
    public var family: Family = .auto
    public var outputMode: OutputMode = .oppo
    public var outputDirectory: String? = nil
    public var oppoCompatibility: OppoCompatMode = .on
    public var oppoCameraTail: OppoCameraTailMode = .automatic
    public var applePhotographicStyles: Bool = false
    public var applePortrait: Bool = false
    public var gainMap444: Bool = false
    public var applePhotographicStyles3: Bool = false
    public var skipExisting: Bool = true
    public var maxConcurrentJobs: Int = 4
    public var fileNameSuffix: String = "_iso"
    public var categorizeOutputByMode: Bool = false
    public var autoSaveToGallery: Bool = false
    /// Which HEVC encoder to use when the core offers a choice: true is the
    /// system encoder (VideoToolbox, the core's default), false the other
    /// compiled-in encoder. Ignored by builds with a single encoder. The key
    /// keeps its historical name so stored settings and the other front ends
    /// still decode.
    public var hardwareEncode: Bool = true
    /// Version of the meaning of `hardwareEncode`. Records written before
    /// version 1 used it for an optional hardware fast path that defaulted to
    /// off; see `init(from:)`.
    public var encoderChoiceVersion: Int = ConversionConfig.currentEncoderChoiceVersion
    public static let currentEncoderChoiceVersion = 1
    public var motionPhotoDefaultMode: MotionPhotoMode = .livePhotoPair

    public init() {}

    /// Dart writes `backend` too; it is always "rust" for product builds and
    /// is not modelled here. Unknown keys (including deprecated `strictTmap`)
    /// are ignored on decode.
    enum CodingKeys: String, CodingKey {
        case language, family, outputMode, outputDirectory, oppoCompatibility, oppoCameraTail
        case applePhotographicStyles, applePortrait, applePhotographicStyles3, gainMap444
        case skipExisting, maxConcurrentJobs, fileNameSuffix, categorizeOutputByMode
        case autoSaveToGallery, hardwareEncode, encoderChoiceVersion, motionPhotoDefaultMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ConversionConfig()
        language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? d.language
        family = try c.decodeIfPresent(Family.self, forKey: .family) ?? d.family
        outputMode = try c.decodeIfPresent(OutputMode.self, forKey: .outputMode) ?? d.outputMode
        outputDirectory = try c.decodeIfPresent(String.self, forKey: .outputDirectory)
        oppoCompatibility = try c.decodeIfPresent(OppoCompatMode.self, forKey: .oppoCompatibility) ?? d.oppoCompatibility
        oppoCameraTail = try c.decodeIfPresent(OppoCameraTailMode.self, forKey: .oppoCameraTail) ?? d.oppoCameraTail
        applePhotographicStyles = try c.decodeIfPresent(Bool.self, forKey: .applePhotographicStyles) ?? d.applePhotographicStyles
        applePortrait = try c.decodeIfPresent(Bool.self, forKey: .applePortrait) ?? d.applePortrait
        gainMap444 = try c.decodeIfPresent(Bool.self, forKey: .gainMap444) ?? false
        applePhotographicStyles3 = try c.decodeIfPresent(Bool.self, forKey: .applePhotographicStyles3) ?? d.applePhotographicStyles3
        skipExisting = try c.decodeIfPresent(Bool.self, forKey: .skipExisting) ?? d.skipExisting
        maxConcurrentJobs = try c.decodeIfPresent(Int.self, forKey: .maxConcurrentJobs) ?? d.maxConcurrentJobs
        fileNameSuffix = try c.decodeIfPresent(String.self, forKey: .fileNameSuffix) ?? d.fileNameSuffix
        categorizeOutputByMode = try c.decodeIfPresent(Bool.self, forKey: .categorizeOutputByMode) ?? d.categorizeOutputByMode
        autoSaveToGallery = try c.decodeIfPresent(Bool.self, forKey: .autoSaveToGallery) ?? d.autoSaveToGallery
        // One-time migration: before version 1 the stored value was the old
        // "hardware encoding" switch (default off). Carrying an old `false`
        // over would silently park existing users on the non-default encoder,
        // so such records start from the new default instead.
        let storedVersion = try c.decodeIfPresent(Int.self, forKey: .encoderChoiceVersion) ?? 0
        if storedVersion < ConversionConfig.currentEncoderChoiceVersion {
            hardwareEncode = d.hardwareEncode
        } else {
            hardwareEncode = try c.decodeIfPresent(Bool.self, forKey: .hardwareEncode) ?? d.hardwareEncode
        }
        encoderChoiceVersion = ConversionConfig.currentEncoderChoiceVersion
        motionPhotoDefaultMode = try c.decodeIfPresent(MotionPhotoMode.self, forKey: .motionPhotoDefaultMode) ?? d.motionPhotoDefaultMode
    }

    /// The bytes handed to Rust. Apple output never carries OPPO private data
    /// (compat 0, tail 0), matching the Dart and HarmonyOS front-ends.
    public var rustConfig: RustConvertConfig {
        switch outputMode {
        case .oppo:
            return RustConvertConfig(
                oppoCompat: oppoCompatibility.rustValue,
                oppoCameraTail: oppoCameraTail.rustValue,
                strictTmap: 0,
                applePhotographicStyles: 0,
                applePortrait: 0)
        case .apple:
            return RustConvertConfig(
                oppoCompat: 0,
                oppoCameraTail: 0,
                strictTmap: gainMap444 ? 0x80 : 0,
                applePhotographicStyles: (applePhotographicStyles || applePhotographicStyles3) ? 1 : 0,
                applePortrait: applePortrait ? 1 : 0)
        }
    }

    /// A copy with a photo's per-item option overrides applied (`self` unchanged when `options` is `nil`).
    public func applying(_ options: PhotoOptions?) -> ConversionConfig {
        guard let options else { return self }
        var copy = self
        copy.outputMode = options.outputMode
        copy.applePhotographicStyles = options.applePhotographicStyles
        copy.applePhotographicStyles3 = options.applePhotographicStyles3
        copy.applePortrait = options.applePortrait
        return copy
    }
}
