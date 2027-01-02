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
    case livePhotoPair, still, stillAndVideo, android
}

public enum OutputContainer: String, Codable, Sendable { case heic, jpeg }
public enum OutputTarget: String, Codable, CaseIterable, Sendable { case oppoHeic, appleHeic, hdrJpeg }
public enum AppleLivePhotoMode: String, Codable, CaseIterable, Sendable {
    case appleLivePhoto, googleHeic, googleJpeg, stillOnly
}
public enum AppleLivePhotoDefaultPolicy: String, Codable, CaseIterable, Sendable {
    case auto, appleLivePhoto, googleHeic, googleJpeg, stillOnly

    public func resolved(for target: OutputTarget) -> AppleLivePhotoMode {
        switch self {
        case .auto:
            switch target {
            case .oppoHeic: return .googleHeic
            case .appleHeic: return .appleLivePhoto
            case .hdrJpeg: return .googleJpeg
            }
        case .appleLivePhoto: return .appleLivePhoto
        case .googleHeic: return .googleHeic
        case .googleJpeg: return .googleJpeg
        case .stillOnly: return .stillOnly
        }
    }
}

/// Per-photo override of the conversion options shown on the detail page.
/// When `nil` on a queue item, the item follows the global `ConversionConfig`;
/// once set on an item, changes to the global config or to other items leave
/// this item's choice intact until reset.
public struct PhotoOptions: Codable, Equatable, Sendable {
    public var outputMode: OutputMode
    public var outputContainer: OutputContainer? = .heic
    public var jpegQuality: Int? = 95
    public var gainMap444: Bool?

    public var outputTarget: OutputTarget {
        get { outputContainer == .jpeg ? .hdrJpeg : outputMode == .apple ? .appleHeic : .oppoHeic }
        set {
            outputContainer = newValue == .hdrJpeg ? .jpeg : .heic
            outputMode = newValue == .oppoHeic ? .oppo : .apple
        }
    }
    public var applePhotographicStyles: Bool
    public var applePhotographicStyles3: Bool
    public var applePortrait: Bool
    public var inferenceBackend: String?
    public var modelsDir: String?
    public var modelProfile: String?

    public init(outputMode: OutputMode = .oppo, outputContainer: OutputContainer? = .heic,
                jpegQuality: Int? = 95, gainMap444: Bool? = false,
                applePhotographicStyles: Bool = false,
                applePhotographicStyles3: Bool = false,
                applePortrait: Bool = false) {
        self.outputMode = outputMode
        self.outputContainer = outputContainer
        self.jpegQuality = jpegQuality
        self.gainMap444 = gainMap444
        self.applePhotographicStyles = applePhotographicStyles
        self.applePhotographicStyles3 = applePhotographicStyles3
        self.applePortrait = applePortrait
    }

    // Flutter checkpoints store a single outputTarget. Native journals
    // retain the separate outputMode and outputContainer fields.
    private enum TargetKey: String, CodingKey { case outputTarget }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            outputMode: try fields.decodeIfPresent(OutputMode.self, forKey: .outputMode) ?? .oppo,
            outputContainer: try fields.decodeIfPresent(OutputContainer.self, forKey: .outputContainer) ?? .heic,
            jpegQuality: try fields.decodeIfPresent(Int.self, forKey: .jpegQuality),
            gainMap444: try fields.decodeIfPresent(Bool.self, forKey: .gainMap444),
            applePhotographicStyles: try fields.decodeIfPresent(Bool.self, forKey: .applePhotographicStyles) ?? false,
            applePhotographicStyles3: try fields.decodeIfPresent(Bool.self, forKey: .applePhotographicStyles3) ?? false,
            applePortrait: try fields.decodeIfPresent(Bool.self, forKey: .applePortrait) ?? false)
        let target = try decoder.container(keyedBy: TargetKey.self)
        if let value = try target.decodeIfPresent(OutputTarget.self, forKey: .outputTarget) { outputTarget = value }
        inferenceBackend = try fields.decodeIfPresent(String.self, forKey: .inferenceBackend)
        modelsDir = try fields.decodeIfPresent(String.self, forKey: .modelsDir)
        modelProfile = try fields.decodeIfPresent(String.self, forKey: .modelProfile)
    }

    public init(from config: ConversionConfig) {
        self.outputContainer = config.outputContainer
        self.jpegQuality = config.jpegQuality
        self.gainMap444 = config.gainMap444
        self.outputMode = config.outputMode
        self.applePhotographicStyles = config.applePhotographicStyles
        self.applePhotographicStyles3 = config.applePhotographicStyles3
        self.applePortrait = config.applePortrait
        self.inferenceBackend = config.inferenceBackend
        self.modelsDir = config.modelsDir
        self.modelProfile = config.modelProfile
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

    public var outputTarget: OutputTarget {
        get { outputContainer == .jpeg ? .hdrJpeg : outputMode == .apple ? .appleHeic : .oppoHeic }
        set {
            outputContainer = newValue == .hdrJpeg ? .jpeg : .heic
            outputMode = newValue == .oppoHeic ? .oppo : .apple
        }
    }

    public var outputContainer: OutputContainer = .heic
    public var jpegQuality = 95
    public var livePhotoBundle = true
    public var appleLivePhotoDefaultPolicy: AppleLivePhotoDefaultPolicy = .auto

    public var effectiveAppleLivePhotoMode: AppleLivePhotoMode {
        appleLivePhotoDefaultPolicy.resolved(for: outputTarget)
    }

    /// Check after removing the layers already present on the source.
    public var needsAppleLiveEdits: Bool {
        applePhotographicStyles || applePhotographicStyles3 || applePortrait
    }

    /// Portable rebuilds the texture even on an existing Styles 3 image.
    public var usesPortableStyles3: Bool {
        #if os(macOS)
        outputTarget == .appleHeic && applePhotographicStyles3 && inferenceBackend == "portable"
        #else
        false
        #endif
    }

    public func livePhotoRequest(mode: AppleLivePhotoMode, sourceStyles: Int, sourcePortrait: Bool) -> Self {
        var request = self
        switch mode {
        case .appleLivePhoto: request.outputTarget = .appleHeic
        case .googleHeic: request.outputTarget = .oppoHeic
        case .googleJpeg: request.outputTarget = .hdrJpeg
        case .stillOnly: break
        }
        if request.outputTarget == .appleHeic {
            if !request.usesPortableStyles3 && sourceStyles >= (applePhotographicStyles3 ? 3 : 2) {
                request.applePhotographicStyles = false
                request.applePhotographicStyles3 = false
            }
            if sourcePortrait { request.applePortrait = false }
        }
        return request
    }

    public var language: AppLanguage = .system
    public var family: Family = .auto
    public var outputMode: OutputMode = .oppo
    public var outputDirectory: String? = nil
    public var oppoCompatibility: OppoCompatMode = .on
    public var oppoCameraTail: OppoCameraTailMode = .automatic
    public var applePhotographicStyles: Bool = false
    public var applePortrait: Bool = false
    public var gainMap444: Bool = false
    public var heifDecoder = "libheif"
    public var applePhotographicStyles3: Bool = false
    public var inferenceBackend: String?
    public var modelsDir: String?
    public var modelProfile: String?
    public var androidMotionTarget: String?
    public var motionFormat: String?
    // Sent only to the core for one call. Neither permission is a setting.
    public var allowLossy: Bool?
    public var allowMotionFallback: Bool?
    /// The sandbox UUID must not affect the Styles 3 film grain.
    public var grainSourceName: String?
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

    /// Apple Live Photo composition needs a HEIC still. A split video
    /// remains available when the requested still is a JPEG.
    public func effectiveMotionMode(_ override: MotionPhotoMode?) -> MotionPhotoMode {
        let mode = override ?? motionPhotoDefaultMode
        return outputContainer == .jpeg && mode == .livePhotoPair ? .still : mode
    }

    public init() {}

    /// Dart writes `backend` too; it is always "rust" for product builds and
    /// is not modelled here. Unknown keys (including deprecated `strictTmap`)
    /// are ignored on decode.
    enum CodingKeys: String, CodingKey {
        case outputContainer, jpegQuality, livePhotoBundle, appleLivePhotoDefaultPolicy
        case language, family, outputMode, outputDirectory, oppoCompatibility, oppoCameraTail
        case applePhotographicStyles, applePortrait, applePhotographicStyles3, gainMap444
        case inferenceBackend, modelsDir, modelProfile
        case androidMotionTarget, motionFormat
        case skipExisting, maxConcurrentJobs, fileNameSuffix, categorizeOutputByMode
        case heifDecoder, autoSaveToGallery, hardwareEncode, encoderChoiceVersion, motionPhotoDefaultMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ConversionConfig()
        outputContainer = try c.decodeIfPresent(OutputContainer.self, forKey: .outputContainer) ?? .heic
        jpegQuality = try c.decodeIfPresent(Int.self, forKey: .jpegQuality) ?? 95
        livePhotoBundle = try c.decodeIfPresent(Bool.self, forKey: .livePhotoBundle) ?? true
        appleLivePhotoDefaultPolicy = try c.decodeIfPresent(AppleLivePhotoDefaultPolicy.self, forKey: .appleLivePhotoDefaultPolicy) ?? .auto
        language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? d.language
        family = try c.decodeIfPresent(Family.self, forKey: .family) ?? d.family
        outputMode = try c.decodeIfPresent(OutputMode.self, forKey: .outputMode) ?? d.outputMode
        outputDirectory = try c.decodeIfPresent(String.self, forKey: .outputDirectory)
        oppoCompatibility = try c.decodeIfPresent(OppoCompatMode.self, forKey: .oppoCompatibility) ?? d.oppoCompatibility
        oppoCameraTail = try c.decodeIfPresent(OppoCameraTailMode.self, forKey: .oppoCameraTail) ?? d.oppoCameraTail
        applePhotographicStyles = try c.decodeIfPresent(Bool.self, forKey: .applePhotographicStyles) ?? d.applePhotographicStyles
        heifDecoder = try c.decodeIfPresent(String.self, forKey: .heifDecoder) ?? d.heifDecoder
        gainMap444 = try c.decodeIfPresent(Bool.self, forKey: .gainMap444) ?? false
        applePortrait = try c.decodeIfPresent(Bool.self, forKey: .applePortrait) ?? d.applePortrait
        inferenceBackend = try c.decodeIfPresent(String.self, forKey: .inferenceBackend)
        modelsDir = try c.decodeIfPresent(String.self, forKey: .modelsDir)
        modelProfile = try c.decodeIfPresent(String.self, forKey: .modelProfile)
        androidMotionTarget = try c.decodeIfPresent(String.self, forKey: .androidMotionTarget)
        motionFormat = try c.decodeIfPresent(String.self, forKey: .motionFormat)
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
                strictTmap: gainMap444 && outputContainer == .heic ? 0x80 : 0,
                applePhotographicStyles: (applePhotographicStyles || applePhotographicStyles3) ? 1 : 0,
                applePortrait: applePortrait ? 1 : 0)
        }
    }

    /// A copy with a photo's per-item option overrides applied (`self` unchanged when `options` is `nil`).
    public func applying(_ options: PhotoOptions?) -> ConversionConfig {
        guard let options else { return self }
        var copy = self
        copy.outputContainer = options.outputContainer ?? .heic
        copy.gainMap444 = options.gainMap444 ?? gainMap444
        copy.jpegQuality = min(100, max(50, options.jpegQuality ?? jpegQuality))
        copy.outputMode = options.outputMode
        copy.applePhotographicStyles = options.applePhotographicStyles
        copy.applePhotographicStyles3 = options.applePhotographicStyles3
        copy.applePortrait = options.applePortrait
        copy.inferenceBackend = options.inferenceBackend
        copy.modelsDir = options.modelsDir
        copy.modelProfile = options.modelProfile
        return copy
    }

    /// The presence of androidMotionTarget selects the Android writer in Rust.
    /// A saved gallery must never select that writer for an ordinary still or a pair.
    public func conversionRequest(motion: MotionPhotoMode?) -> Self {
        var request = self
        request.allowLossy = nil
        request.allowMotionFallback = nil
        request.grainSourceName = nil
        if motion == .android {
            request.androidMotion = androidMotion
            request.outputMode = .oppo
            request.applePhotographicStyles = false
            request.applePhotographicStyles3 = false
            request.applePortrait = false
            request.gainMap444 = false
        } else {
            request.androidMotionTarget = nil
            request.motionFormat = nil
        }
        #if os(iOS)
        request.inferenceBackend = nil
        request.modelsDir = nil
        request.modelProfile = nil
        #else
        if request.outputTarget != .appleHeic || !request.applePhotographicStyles3 {
            request.inferenceBackend = nil
        }
        if request.inferenceBackend != "portable" {
            request.modelsDir = nil
            request.modelProfile = nil
        }
        #endif
        return request
    }
}
