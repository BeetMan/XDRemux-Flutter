import Foundation

/// What the model needs from the Rust core. `XDRemuxKit.XDRemuxEngine`
/// conforms; tests inject fakes.
public protocol ConversionBackend: Sendable {
    /// Writes `output` from `input`. Returns the core's report; a thrown error
    /// means the call itself could not be made.
    func convert(input: String, output: String, config: RustConvertConfig,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> ConversionOutcome
    /// Decodes and structure-checks a produced file. `styles` / `portrait`
    /// add the Apple Photographic Styles / Portrait structure checks, as the
    /// Flutter backend does (`conversion_backend.dart`).
    func verifyOutput(path: String, styles: Bool, portrait: Bool) async throws -> Bool
}

extension ConversionBackend {
    public func verifyOutput(path: String) async throws -> Bool {
        try await verifyOutput(path: path, styles: false, portrait: false)
    }
}

/// The core's one-call pipeline (`xdremux_convert_pipeline`): convert,
/// verify with the option-aware checks, and the Styles 3 post-process in
/// Rust, so every front-end runs the same policy. When a backend conforms,
/// `ConversionJob` prefers it over the convert / verify / inject trio.
public protocol PipelineBackend: Sendable {
    func runPipeline(input: String, output: String, config: ConversionConfig,
                     progress: @escaping @Sendable (Double) -> Void) async throws -> PipelineOutcome
}

/// Backend-neutral copy of the pipeline report.
public struct PipelineOutcome: Equatable, Sendable {
    public var success: Bool
    /// "convert" | "verify" | "styles3" | "done" | "config".
    public var stage: String
    public var cancelled: Bool
    public var errorMessage: String?
    public var outcome: ConversionOutcome
    public var outputValid: Bool?
    public var styles3Applied: Bool

    public init(success: Bool, stage: String, cancelled: Bool = false, errorMessage: String? = nil,
                outcome: ConversionOutcome, outputValid: Bool? = nil, styles3Applied: Bool = false) {
        self.success = success
        self.stage = stage
        self.cancelled = cancelled
        self.errorMessage = errorMessage
        self.outcome = outcome
        self.outputValid = outputValid
        self.styles3Applied = styles3Applied
    }
}

/// Photographic Styles 3 post-processing (`xdremux_apply_styles3`); optional on a backend.
public protocol Styles3Backend: Sendable {
    /// Rewrites `path` in place. Throws when either injection fails.
    func injectStyles3(path: String, grainSeed: UInt64) async throws
}

/// Motion Photo support the model needs from the core; optional on a backend.
public protocol AppleLiveBackend: Sendable {
    func pairAppleLiveMovie(still: String, sourceMovie: String, bundle: Bool) async throws -> LivePhotoFiles
    func exportGoogleMotionPhoto(still: String, movie: String, output: String, target: String,
                                 jpegQuality: Int) async throws
    func verifyGoogleMotionPhotoOutput(path: String, target: String) async throws -> Bool
}

public protocol MotionPhotoBackend: Sendable {
    /// `nil` when the file is not a Motion Photo.
    func motionPhotoInfo(path: String) async throws -> MotionPhotoInfo?
    /// Writes `<stem>.heic` + `<stem>.mov` into `outputDirectory` from the
    /// original Motion Photo (`source`) and the converted still (`still`).
    /// The core checks the pair before writing it and reads it back before
    /// returning, so the returned files are a valid pair.
    func makeLivePhoto(source: String, still: String, outputDirectory: String) async throws -> LivePhotoFiles
    /// Copies a composed pair to `toStill` + `toVideo`. With `replace` files
    /// already there are replaced; without it an existing file at either path
    /// throws `LivePhotoTargetExists` when rollback leaves the destination
    /// untouched. Returns only after the copies were read back and checked; on
    /// failure it has removed what it wrote, restored what it replaced, and throws.
    func publishLivePhotoPair(still: String, video: String, toStill: String, toVideo: String,
                              replace: Bool) async throws
    /// Splits the Motion Photo's embedded video(s) into `outputDirectory`.
    func splitMotionPhotoVideos(path: String, outputDirectory: String) async throws -> [String]
}

/// `publishLivePhotoPair(replace: false)` found a file at one of its output
/// paths (`message` names it); nothing was replaced. Another job may have
/// taken the name since it was chosen.
public struct LivePhotoTargetExists: LocalizedError, Equatable, Sendable {
    public var errorDescription: String? { message }
    public var message: String
    public init(message: String) { self.message = message }
}

/// Backend-neutral summary of `xdremux_motion_photo_inspect`.
public struct MotionPhotoInfo: Codable, Equatable, Sendable {
    public var sourceKind: String
    public var isDualStream: Bool
    public var durationMs: Int?
    public var videoWidth: Int?
    public var videoHeight: Int?
    public var hasAudio: Bool?

    public init(sourceKind: String, isDualStream: Bool = false, durationMs: Int? = nil,
                videoWidth: Int? = nil, videoHeight: Int? = nil, hasAudio: Bool? = nil) {
        self.sourceKind = sourceKind
        self.isDualStream = isDualStream
        self.durationMs = durationMs
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.hasAudio = hasAudio
    }

    public var durationText: String? {
        durationMs.map { String(format: "%.1f s", Double($0) / 1000) }
    }
}

public struct LivePhotoFiles: Equatable, Sendable {
    public var stillPath: String
    public var videoPath: String
    public var contentIdentifier: String?

    public init(stillPath: String, videoPath: String, contentIdentifier: String? = nil) {
        self.stillPath = stillPath
        self.videoPath = videoPath
        self.contentIdentifier = contentIdentifier
    }
}

/// Backend-neutral copy of the core's conversion report.
public struct ConversionOutcome: Codable, Equatable, Sendable {
    public var success: Bool
    public var mode: String?
    public var family: String?
    public var edrScale: Double
    public var gainMapMax: Double
    public var errorMessage: String?
    public var styles3Inference: String?
    public var styles3Mode: String?
    public var androidMotion: AndroidMotionOutput?

    public init(success: Bool, mode: String? = nil, family: String? = nil,
                edrScale: Double = 0, gainMapMax: Double = 0, errorMessage: String? = nil,
                styles3Inference: String? = nil, styles3Mode: String? = nil,
                androidMotion: AndroidMotionOutput? = nil) {
        self.androidMotion = androidMotion
        self.styles3Inference = styles3Inference
        self.styles3Mode = styles3Mode
        self.success = success
        self.mode = mode
        self.family = family
        self.edrScale = edrScale
        self.gainMapMax = gainMapMax
        self.errorMessage = errorMessage
    }
}

/// Minimal file-system surface so the job is testable without touching disk.
public protocol ConversionFileSystem: Sendable {
    func fileExists(_ url: URL) -> Bool
    /// Whether any entry is at `url`, a symbolic link included even when it
    /// points nowhere (`fileExists` follows links). The core treats every
    /// such entry as taken.
    func entryExists(_ url: URL) -> Bool
    /// True when `a` and `b` refer to the same existing file (case variants on
    /// case-insensitive volumes, symlinks, or linked parent directories).
    func sameFile(_ a: URL, _ b: URL) -> Bool
    func createDirectory(_ url: URL) throws
    func moveItem(from: URL, to: URL) throws
    /// Publish a verified file without deleting an earlier result on failure.
    func publishFile(from source: URL, to destination: URL) throws
    func removeItem(_ url: URL) throws
}

extension ConversionFileSystem {
    public func publishFile(from source: URL, to destination: URL) throws {
        try moveItem(from: source, to: destination)
    }
    public func entryExists(_ url: URL) -> Bool { fileExists(url) }
    public func sameFile(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL == b.standardizedFileURL
    }
}

public struct DefaultConversionFileSystem: ConversionFileSystem {
    public init() {}
    public func fileExists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    public func entryExists(_ url: URL) -> Bool {
        // attributesOfItem does not follow a final symbolic link.
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
    public func sameFile(_ a: URL, _ b: URL) -> Bool {
        if a.standardizedFileURL == b.standardizedFileURL { return true }
        guard fileExists(a), fileExists(b) else { return false }
        let ra = a.resolvingSymlinksInPath().standardizedFileURL
        let rb = b.resolvingSymlinksInPath().standardizedFileURL
        if ra == rb { return true }
        if let idA = (try? ra.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject,
           let idB = (try? rb.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject,
           idA.isEqual(idB) {
            return true
        }
        return Self.sameCaseInsensitiveFile(ra, rb)
    }
    public func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    public func moveItem(from: URL, to: URL) throws { try FileManager.default.moveItem(at: from, to: to) }
    public func removeItem(_ url: URL) throws { try FileManager.default.removeItem(at: url) }

    public func publishFile(from source: URL, to destination: URL) throws {
        guard entryExists(destination) else {
            try moveItem(from: source, to: destination)
            return
        }
        guard try destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
        }
        // Stage on the destination volume, even when scratch is on another disk.
        try saveCopies([source], to: destination.deletingLastPathComponent(), primaryName: destination.lastPathComponent)
    }

    /// A save panel confirms replacement of a single item. A folder
    /// selection for a pair or split videos grants no such confirmation.
    public func saveCopies(_ files: [URL], to folder: URL, primaryName: String? = nil) throws {
        let fm = FileManager.default
        var copies: [(URL, URL)] = []
        for source in files {
            let destination = folder.appendingPathComponent(files.count == 1 ? primaryName ?? source.lastPathComponent : source.lastPathComponent)
            if sameFile(source, destination) { continue }
            if entryExists(destination) && (files.count > 1 || primaryName == nil) {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
            }
            copies.append((source, destination))
        }
        for (source, destination) in copies {
            if entryExists(destination) && files.count == 1 && primaryName != nil {
                let temp = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: destination, create: true)
                defer { try? fm.removeItem(at: temp) }
                let staged = temp.appendingPathComponent(destination.lastPathComponent)
                try fm.copyItem(at: source, to: staged)
                _ = try fm.replaceItemAt(destination, withItemAt: staged)
            } else {
                try fm.copyItem(at: source, to: destination)
            }
        }
    }

    private static func sameCaseInsensitiveFile(_ ra: URL, _ rb: URL) -> Bool {
        let dirA = ra.deletingLastPathComponent()
        guard dirA == rb.deletingLastPathComponent() else { return false }
        let nameA = ra.lastPathComponent
        let nameB = rb.lastPathComponent
        if nameA == nameB { return true }
        guard nameA.lowercased() == nameB.lowercased() else { return false }
        if let variant = thirdASCIICaseVariant(nameA, nameB) {
            return FileManager.default.fileExists(atPath: dirA.appendingPathComponent(variant).path)
        }
        guard let attrA = try? FileManager.default.attributesOfItem(atPath: ra.path),
              let attrB = try? FileManager.default.attributesOfItem(atPath: rb.path) else {
            return false
        }
        return (attrA[.size] as? NSNumber) == (attrB[.size] as? NSNumber)
            && (attrA[.modificationDate] as? Date) == (attrB[.modificationDate] as? Date)
    }

    private static func thirdASCIICaseVariant(_ a: String, _ b: String) -> String? {
        let scalars = Array(a.unicodeScalars)
        for i in scalars.indices {
            let v = scalars[i].value
            let flipped: UInt32? = (65...90).contains(v) ? v + 32 : ((97...122).contains(v) ? v - 32 : nil)
            guard let f = flipped, let scalar = UnicodeScalar(f) else { continue }
            var copy = scalars
            copy[i] = scalar
            let candidate = String(String.UnicodeScalarView(copy))
            if candidate != a && candidate != b { return candidate }
        }
        return nil
    }
}

public enum ConversionJobError: Error, Equatable, Sendable {
    /// Rust reported failure (`errorMessage` when available).
    case coreFailed(String?)
    /// Live Photo composition failed or the pair did not validate.
    case livePhotoFailed(String?)
    /// Rust reported success but `verifyOutput` rejected the file.
    case verificationFailed
    /// Photographic Styles 3 post-processing failed; nothing was published.
    case styles3Failed(String?)
    /// Rust reported success but wrote nothing at the temporary path.
    case missingOutput
    /// Input and output would be the same file.
    case samePath
}

/// A published, verified conversion. `pairedVideoURL` is the Live Photo MOV
/// next to `outputURL` when the source was a Motion Photo converted in
/// `.livePhotoPair` mode; `extraVideoURLs` are exported clips in
/// `.stillAndVideo` mode.
public struct ConversionProduct: Codable, Equatable, Sendable {
    public let inputURL: URL
    public let outputURL: URL
    public let outcome: ConversionOutcome
    public let config: ConversionConfig
    public var pairedVideoURL: URL?
    public var extraVideoURLs: [URL]

    public init(inputURL: URL, outputURL: URL, outcome: ConversionOutcome, config: ConversionConfig,
                pairedVideoURL: URL? = nil, extraVideoURLs: [URL] = []) {
        self.inputURL = inputURL
        self.outputURL = outputURL
        self.outcome = outcome
        self.config = config
        self.pairedVideoURL = pairedVideoURL
        self.extraVideoURLs = extraVideoURLs
    }

    public var isLivePhoto: Bool { pairedVideoURL != nil }

    /// Every file the user should receive together.
    public var bundleURL: URL? {
        let parent = outputURL.deletingLastPathComponent()
        return isLivePhoto && parent.pathExtension.lowercased() == "pvt" ? parent : nil
    }

    public var allFiles: [URL] {
        if let bundleURL { return [bundleURL] }
        return [outputURL] + (pairedVideoURL.map { [$0] } ?? []) + extraVideoURLs
    }
}

/// One input → one verified output. The output is written to a task-private
/// temporary path, verified, then moved to its published location; failure
/// leaves no file behind and never touches the input (plan §3 P1).
public struct ConversionJob: Sendable {
    public var backend: ConversionBackend
    public var fileSystem: ConversionFileSystem
    public var scratchRoot: URL
    public var outputRoot: URL

    public init(backend: ConversionBackend, scratchRoot: URL, outputRoot: URL,
                fileSystem: ConversionFileSystem = DefaultConversionFileSystem()) {
        self.backend = backend
        self.fileSystem = fileSystem
        self.scratchRoot = scratchRoot
        self.outputRoot = outputRoot
    }

    /// `sourceName` is the user-facing file name when `input` is a sandbox
    /// copy with a generated prefix; it decides the published file name.
    /// `motionMode` applies only when `input` is a Motion Photo and the
    /// backend also conforms to `MotionPhotoBackend`; `.livePhotoPair`
    /// replaces the still with the Live-Photo-tagged one and adds a MOV,
    /// `.stillAndVideo` exports the clip(s) next to the still.
    /// For Android exports, only a destination listed for replacement in
    /// this review may be overwritten.
    public func run(input: URL, sourceName: String? = nil, config: ConversionConfig,
                    motionMode: MotionPhotoMode? = nil,
                    confirmedMotion: AndroidMotionOutput? = nil,
                    confirmedMotionReplacement: URL? = nil,
                    appleLiveMovie: URL? = nil, appleLiveMode: AppleLivePhotoMode? = nil,
                    sourceStyles: Int = 0, sourcePortrait: Bool = false,
                    plannedStill: URL? = nil,
                    progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> ConversionProduct {
        let motion = appleLiveMovie == nil ? motionMode : nil
        var config = config
        let mode = appleLiveMovie == nil ? .stillOnly : appleLiveMode ?? config.effectiveAppleLivePhotoMode
        if appleLiveMovie != nil {
            config = config.livePhotoRequest(mode: mode, sourceStyles: sourceStyles, sourcePortrait: sourcePortrait)
        }
        config = config.conversionRequest(motion: motion)
        if motion == .android {
            guard let confirmedMotion, confirmedMotion.request == config.androidMotion,
                  !confirmedMotion.lossy || confirmedMotion.jpegQuality == config.jpegQuality,
                  backend is PipelineBackend else { throw ConversionJobError.verificationFailed }
            config.outputContainer = confirmedMotion.container
        }
        let google = mode == .googleHeic || mode == .googleJpeg
        var naming = config
        if google { naming.fileNameSuffix = "_MP" }
        let name = sourceName ?? input.lastPathComponent
        var published = plannedStill ?? OutputPlanner.publishedURL(forInput: name, config: naming, outputRoot: outputRoot,
                                                                  android: motion == .android)
        let scratchDir = scratchRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let temp = scratchDir.appendingPathComponent(published.lastPathComponent)
        if fileSystem.sameFile(published, input) { throw ConversionJobError.samePath }

        try fileSystem.createDirectory(scratchDir)
        defer { try? fileSystem.removeItem(scratchDir) }

        let outcome: ConversionOutcome
        if let appleLiveMovie, google {
            guard let live = backend as? AppleLiveBackend else { throw ConversionJobError.livePhotoFailed(nil) }
            let target = mode == .googleJpeg ? "google-jpeg" : "google-heic"
            try await live.exportGoogleMotionPhoto(still: input.path, movie: appleLiveMovie.path,
                                                   output: temp.path, target: target, jpegQuality: config.jpegQuality)
            guard try await live.verifyGoogleMotionPhotoOutput(path: temp.path, target: target) else {
                throw ConversionJobError.verificationFailed
            }
            outcome = ConversionOutcome(success: true, mode: target)
        } else if mode == .appleLivePhoto && !config.needsAppleLiveEdits {
            // Pairing validates the identifiers. A verified SDR Live Photo
            // can be packaged without creating a synthetic gain map.
            try FileManager.default.copyItem(at: input, to: temp)
            outcome = ConversionOutcome(success: true, mode: "apple-live")
        } else if let pipeline = backend as? PipelineBackend {
            // One core call does convert + verify + Styles 3 (pipeline.rs).
            var request = config
            if motion == .android {
                request.allowLossy = confirmedMotion?.lossy
                request.allowMotionFallback = confirmedMotion?.requiresFallbackConfirmation
            } else if config.applePhotographicStyles3 && name != input.lastPathComponent {
                request.grainSourceName = name
            }
            let result = try await pipeline.runPipeline(input: input.path, output: temp.path,
                                                        config: request, progress: progress)
            // A cancelled conversion leaves a partial file in scratch; the
            // defer above removes it and nothing reaches the output folder.
            if result.cancelled { throw CancellationError() }
            try Task.checkCancellation()
            guard result.success else {
                switch result.stage {
                case "verify": throw ConversionJobError.verificationFailed
                case "styles3": throw ConversionJobError.styles3Failed(result.errorMessage)
                default: throw ConversionJobError.coreFailed(result.errorMessage)
                }
            }
            guard fileSystem.fileExists(temp) else { throw ConversionJobError.missingOutput }
            if motion == .android, result.outcome.androidMotion != confirmedMotion || result.outputValid != true {
                throw ConversionJobError.verificationFailed
            }
            outcome = result.outcome
        } else {
            let rust = config.rustConfig
            outcome = try await backend.convert(input: input.path, output: temp.path,
                                                config: rust, progress: progress)
            try Task.checkCancellation()
            guard outcome.success else { throw ConversionJobError.coreFailed(outcome.errorMessage) }
            guard fileSystem.fileExists(temp) else { throw ConversionJobError.missingOutput }
            guard try await backend.verifyOutput(path: temp.path, styles: rust.applePhotographicStyles != 0,
                                                 portrait: rust.applePortrait != 0) else {
                throw ConversionJobError.verificationFailed
            }
            // Photographic Styles 3: add the texture/grain item and the 12
            // semantic part-matte placeholders so Photos offers texture editing.
            if rust.applePhotographicStyles != 0, config.applePhotographicStyles3,
               let styles = backend as? Styles3Backend {
                do {
                    try await styles.injectStyles3(path: temp.path, grainSeed: Self.grainSeed(for: name))
                } catch {
                    throw ConversionJobError.styles3Failed(String(describing: error))
                }
                try Task.checkCancellation()
            }
        }

        // Motion Photo handling on the verified still, still inside scratch.
        var still = temp
        var pairedVideo: URL?
        var extraVideos: [URL] = []
        try Task.checkCancellation()
        if let appleLiveMovie, mode == .appleLivePhoto {
            guard let live = backend as? AppleLiveBackend else { throw ConversionJobError.livePhotoFailed(nil) }
            #if os(macOS)
            let bundle = config.livePhotoBundle
            #else
            let bundle = false
            #endif
            if !bundle, config.skipExisting,
               fileSystem.sameFile(published.deletingPathExtension().appendingPathExtension("mov"), appleLiveMovie) {
                throw ConversionJobError.samePath
            }
            let pair = try await live.pairAppleLiveMovie(still: temp.path, sourceMovie: appleLiveMovie.path, bundle: bundle)
            still = URL(fileURLWithPath: pair.stillPath)
            pairedVideo = URL(fileURLWithPath: pair.videoPath)
            try Task.checkCancellation()
            #if os(macOS)
            if bundle, let video = pairedVideo {
                try fileSystem.createDirectory(published.deletingLastPathComponent())
                let planned = published.deletingPathExtension().appendingPathExtension("pvt")
                let destination = config.skipExisting ? planned : OutputPlanner.uniqueURL(planned, exists: fileSystem.entryExists)
                let staged = still.deletingLastPathComponent()
                if fileSystem.entryExists(destination) {
                    guard !fileSystem.sameFile(destination, input.deletingLastPathComponent()) else {
                        throw ConversionJobError.samePath
                    }
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
                } else {
                    try fileSystem.moveItem(from: staged, to: destination)
                }
                progress(1)
                return ConversionProduct(inputURL: input, outputURL: destination.appendingPathComponent(still.lastPathComponent),
                                         outcome: outcome, config: config,
                                         pairedVideoURL: destination.appendingPathComponent(video.lastPathComponent))
            }
            #endif
        } else if appleLiveMovie == nil, let mode = motionMode, mode != .android,
           let motion = backend as? MotionPhotoBackend,
           try await motion.motionPhotoInfo(path: input.path) != nil {
            switch config.effectiveMotionMode(mode) {
            case .still, .android:
                break
            case .livePhotoPair:
                let liveDir = scratchDir.appendingPathComponent("live", isDirectory: true)
                let files = try await motion.makeLivePhoto(source: input.path, still: temp.path, outputDirectory: liveDir.path)
                let liveStill = URL(fileURLWithPath: files.stillPath)
                let liveMov = URL(fileURLWithPath: files.videoPath)
                // The core checked the pair before writing and read it back.
                guard fileSystem.fileExists(liveStill), fileSystem.fileExists(liveMov) else {
                    throw ConversionJobError.livePhotoFailed("Live Photo pair is missing")
                }
                still = liveStill
                pairedVideo = liveMov
            case .stillAndVideo:
                let splitDir = scratchDir.appendingPathComponent("split", isDirectory: true)
                extraVideos = try await motion.splitMotionPhotoVideos(path: input.path, outputDirectory: splitDir.path)
                    .map(URL.init(fileURLWithPath:))
                    .filter(fileSystem.fileExists)
            }
        }

        try fileSystem.createDirectory(published.deletingLastPathComponent())

        var publishedVideo: URL?
        if let pairedVideo, let motion = backend as? MotionPhotoBackend {
            (published, publishedVideo) = try await publishLivePhoto(
                motion, still: still, video: pairedVideo, planned: published, replace: config.skipExisting)
        } else {
            if !config.skipExisting {
                published = OutputPlanner.uniqueURL(published, motionPhoto: google || motion == .android,
                                                     exists: fileSystem.entryExists)
            }
            if motion == .android && (!config.skipExisting || published != confirmedMotionReplacement) {
                try fileSystem.moveItem(from: still, to: published)
            } else {
                try fileSystem.publishFile(from: still, to: published)
            }
        }
        var publishedExtras: [URL] = []
        for clip in extraVideos {
            // "<stem>.video.mp4" → "<published stem>.motion.mp4", "<stem>.primary.mp4" → "<published stem>.primary.mp4"
            let kind = clip.lastPathComponent.contains(".primary.") ? "primary" : "motion"
            var target = published.deletingPathExtension().appendingPathExtension("\(kind).mp4")
            target = OutputPlanner.uniqueURL(target, exists: fileSystem.entryExists)
            try fileSystem.moveItem(from: clip, to: target)
            publishedExtras.append(target)
        }
        progress(1)
        return ConversionProduct(inputURL: input, outputURL: published, outcome: outcome, config: config,
                                 pairedVideoURL: publishedVideo, extraVideoURLs: publishedExtras)
    }

    /// Publishes the Live Photo pair through the core, which copies it into
    /// place and reads it back; a failed check leaves the output folder as it
    /// was. With `replace` ("overwrite same-name output") the planned names
    /// are replaced. Otherwise both names must be free, and the core refuses
    /// a name another job took meanwhile, so the next free name is tried.
    private func publishLivePhoto(_ motion: MotionPhotoBackend, still: URL, video: URL, planned: URL,
                                  replace: Bool) async throws -> (URL, URL) {
        let movie = { (url: URL) in url.deletingPathExtension().appendingPathExtension("mov") }
        for _ in 0..<8 {
            let target = replace ? planned : OutputPlanner.uniqueURL(planned, exists: {
                fileSystem.entryExists($0) || fileSystem.entryExists(movie($0))
            })
            do {
                try await motion.publishLivePhotoPair(still: still.path, video: video.path,
                                                      toStill: target.path, toVideo: movie(target).path,
                                                      replace: replace)
                return (target, movie(target))
            } catch is LivePhotoTargetExists where !replace {
                continue
            } catch let error as ConversionJobError {
                throw error
            } catch let error as LivePhotoTargetExists {
                throw ConversionJobError.livePhotoFailed(error.message)
            } catch {
                throw ConversionJobError.livePhotoFailed(error.localizedDescription)
            }
        }
        throw ConversionJobError.livePhotoFailed("no free output name next to \(planned.lastPathComponent)")
    }

    /// Same hash as the Flutter backend (`_grainSeedFor`): Java-style string
    /// hash over UTF-16 code units, masked to 31 bits, so the same file name
    /// yields the same grain pattern on every platform.
    public static func grainSeed(for name: String) -> UInt64 {
        var h: UInt64 = 0
        for unit in name.utf16 { h = (h &* 31 &+ UInt64(unit)) & 0x7fff_ffff }
        return h
    }
}
