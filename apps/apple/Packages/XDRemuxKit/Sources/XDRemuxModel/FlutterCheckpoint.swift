import Foundation

/// The Flutter app's batch checkpoint (`xdremux_checkpoint.jsonl`,
/// `apps/flutter/lib/models/checkpoint_model.dart`): one JSON object per
/// line, a `type: header` line first, then `type: item` lines. Read here so
/// a queue started in the Flutter app can continue in the native one, and
/// written so the reverse works.
public struct FlutterCheckpoint: Equatable, Sendable {
    public struct Header: Codable, Equatable, Sendable {
        public var configHash: String
        public var totalJobs: Int
        public var startedAt: Date
        public var appVersion: String

        public init(configHash: String, totalJobs: Int, startedAt: Date, appVersion: String) {
            self.configHash = configHash
            self.totalJobs = totalJobs
            self.startedAt = startedAt
            self.appVersion = appVersion
        }
    }

    public enum Status: String, Codable, Sendable {
        case pending, converted, skippedExisting, skippedPolicy, failed
    }

    public struct MotionSummary: Codable, Equatable, Sendable {
        var kind: String?
        var streamCount: Int?
        var hasSeparatePrimaryVideo: Bool?
        var durationMs: Int?
        var videoWidth: Int?
        var videoHeight: Int?
        var hasAudio: Bool?
    }

    public struct Item: Codable, Equatable, Sendable {
        public var inputPath: String
        public var outputPath: String
        public var status: Status
        public var inputSize: Int
        public var inputMtimeMs: Int
        public var error: String?
        public var policyReason: String?
        public var finishedAt: Date?
        public var captureModeKey: String?
        public var captureModeFolderName: String?
        public var classificationStatus: String?
        public var hdrKind: String?
        public var family: String?
        public var huaweiHdr: Bool?
        public var huaweiHasXtstyle: Bool?
        public var sourceStyles: Int?
        public var sourcePortrait: Bool?
        public var appleLiveMoviePath: String?
        public var appleLivePhotoMode: AppleLivePhotoMode?
        public var motionPhotoMode: String?
        public var motionPhotoModeOverride: String?
        public var androidMotionOverride: AndroidMotionOptions?
        public var completedAndroidMotion: AndroidMotionOutput?
        public var appleLivePhotoModeOverride: String?
        public var photoOptions: PhotoOptions?
        public var completedPhotoOptions: PhotoOptions?
        public var completedTarget: OutputTarget?
        public var completedAppleLivePhotoMode: AppleLivePhotoMode?
        public var completedMotionPhotoMode: MotionPhotoMode?
        public var publishedOutputPaths: [String]?
        public var motionPhoto: MotionSummary?

        public init(inputPath: String, outputPath: String, status: Status = .pending, inputSize: Int = 0,
                    inputMtimeMs: Int = 0, error: String? = nil, policyReason: String? = nil, finishedAt: Date? = nil,
                    captureModeKey: String? = nil, captureModeFolderName: String? = nil, classificationStatus: String? = nil,
                    hdrKind: String? = nil, family: String? = nil, huaweiHdr: Bool? = nil, huaweiHasXtstyle: Bool? = nil,
                    motionPhotoMode: String? = nil) {
            self.inputPath = inputPath
            self.outputPath = outputPath
            self.status = status
            self.inputSize = inputSize
            self.inputMtimeMs = inputMtimeMs
            self.error = error
            self.policyReason = policyReason
            self.finishedAt = finishedAt
            self.captureModeKey = captureModeKey
            self.captureModeFolderName = captureModeFolderName
            self.classificationStatus = classificationStatus
            self.hdrKind = hdrKind
            self.family = family
            self.huaweiHdr = huaweiHdr
            self.huaweiHasXtstyle = huaweiHasXtstyle
            self.motionPhotoMode = motionPhotoMode
        }

        /// Flutter's `isDone`.
        public var isDone: Bool { status == .converted || status == .skippedExisting }
    }

    public var header: Header
    public var items: [Item]

    public init(header: Header, items: [Item]) {
        self.header = header
        self.items = items
    }

    public static let fileName = "xdremux_checkpoint.jsonl"

    // MARK: JSONL

    /// `nil` for an empty file or one whose first line is not a header; a
    /// malformed item line is skipped like Flutter's `fromJsonl` does for
    /// lines of another type (a truly broken line fails the whole parse there;
    /// here it is skipped so partial checkpoints still restore).
    public static func parse(jsonl: String) -> FlutterCheckpoint? {
        let lines = jsonl.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = lines.first, let headerData = first.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              raw["type"] as? String == "header",
              let header = try? decoder.decode(Header.self, from: headerData) else { return nil }
        var items: [Item] = []
        for line in lines.dropFirst() {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["type"] as? String == "item",
                  var item = try? decoder.decode(Item.self, from: data) else { continue }
            if obj["photoOptions"] == nil && obj["appleLivePhotoModeOverride"] == nil && obj["motionPhotoModeOverride"] == nil {
                if let path = item.appleLiveMoviePath, !path.isEmpty {
                    item.appleLivePhotoModeOverride = item.appleLivePhotoMode?.rawValue
                }
                if item.motionPhoto != nil { item.motionPhotoModeOverride = item.motionPhotoMode }
            }
            items.append(item)
        }
        return FlutterCheckpoint(header: header, items: items)
    }

    public func jsonl() -> String {
        func line<T: Encodable>(_ value: T, type: String) -> String {
            var obj = (try? JSONSerialization.jsonObject(with: Self.encoder.encode(value)) as? [String: Any]) ?? [:]
            obj["type"] = type
            if let item = value as? Item {
                // A present null marks inheritance in Flutter's per-photo schema.
                if item.photoOptions == nil { obj["photoOptions"] = NSNull() }
                for (key, options) in [("photoOptions", item.photoOptions), ("completedPhotoOptions", item.completedPhotoOptions)] {
                    guard let options, var fields = obj[key] as? [String: Any] else { continue }
                    fields["outputTarget"] = options.outputTarget.rawValue
                    obj[key] = fields
                }
            }
            let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
        return ([line(header, type: "header")] + items.map { line($0, type: "item") }).joined(separator: "\n") + "\n"
    }

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            if let date = parseDate(s) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad date \(s)"))
        }
        return d
    }

    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(iso8601Fractional.string(from: date))
        }
        return e
    }

    /// Dart's `toIso8601String()` writes microseconds and, for local times,
    /// no zone designator (`2026-10-30T21:00:00.123456`); ISO8601DateFormatter
    /// insists on a zone, so zone-less strings fall back to local time.
    static func parseDate(_ s: String) -> Date? {
        if let date = iso8601Fractional.date(from: s) ?? iso8601.date(from: s) { return date }
        for format in ["yyyy-MM-dd'T'HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss"] {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = .current
            f.dateFormat = format
            if let date = f.date(from: s) { return date }
        }
        return nil
    }

    static let iso8601Fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    // MARK: Config hash

    /// Flutter stores the settings signature in the header, not on individual items.
    public static func configHash(_ config: ConversionConfig) -> String {
        let chroma = config.outputTarget == .appleHeic && config.gainMap444 ? "\"gainMap444\":true," : ""
        let payload = "{\"family\":\"\(config.family.rawValue)\",\"backend\":\"rust\",\"outputMode\":\"\(config.outputMode.rawValue)\"," +
            "\"outputContainer\":\"\(config.outputContainer.rawValue)\",\"jpegQuality\":\(config.jpegQuality)," +
            "\"oppoCompatibility\":\"\(config.oppoCompatibility.rawValue)\",\"applePhotographicStyles\":\(config.applePhotographicStyles)," +
            "\"applePhotographicStyles3\":\(config.applePhotographicStyles3),\"applePortrait\":\(config.applePortrait)," +
            chroma + "\"appleLivePhotoDefaultPolicy\":\"\(config.appleLivePhotoDefaultPolicy.rawValue)\"," +
            "\"outputDirectory\":\(config.outputDirectory.map { "\"\($0)\"" } ?? "null"),\"fileNameSuffix\":\"\(config.fileNameSuffix)\"}"
        var h: UInt32 = 2_166_136_261
        for byte in payload.utf8 { h ^= UInt32(byte); h = h &* 16_777_619 }
        return String(format: "%08x", h)
    }

    // MARK: Journal interop

    /// Native journal records for a Flutter checkpoint. `converted` /
    /// `skippedExisting` become `succeeded` (the output path is kept as-is),
    /// `skippedPolicy` becomes `pending` (the native policy re-evaluates),
    /// `failed` keeps its message.
    public func journalRecords() -> [QueueJournal.Record] {
        items.map { item in
            let input = URL(fileURLWithPath: item.inputPath)
            let name = header.appVersion.hasPrefix("native-") ? QueueJournal.sourceName(of: input) : input.lastPathComponent
            var record: QueueJournal.Record
            switch item.status {
            case .converted, .skippedExisting:
                record = QueueJournal.Record(sourceName: name, inputPath: item.inputPath, status: .succeeded,
                                           outputPath: item.outputPath, outcome: ConversionOutcome(success: true, family: item.family),
                                           motionMode: item.motionPhotoModeOverride.flatMap(MotionPhotoMode.init(rawValue:)))
            case .failed:
                record = QueueJournal.Record(sourceName: name, inputPath: item.inputPath, status: .failed,
                                           motionMode: item.motionPhotoModeOverride.flatMap(MotionPhotoMode.init(rawValue:)),
                                           errorMessage: item.error ?? "failed")
            case .pending, .skippedPolicy:
                record = QueueJournal.Record(sourceName: name, inputPath: item.inputPath, status: .pending,
                                           motionMode: item.motionPhotoModeOverride.flatMap(MotionPhotoMode.init(rawValue:)))
            }
            record.hdrKind = item.hdrKind
            record.sourceStyles = item.sourceStyles
            record.sourcePortrait = item.sourcePortrait
            if let movie = item.appleLiveMoviePath, !movie.isEmpty {
                record.appleLiveMoviePath = movie
                record.appleLivePhotoMode = item.isDone
                    ? item.completedAppleLivePhotoMode ?? item.appleLivePhotoMode : item.appleLivePhotoMode
            }
            if let motion = item.motionPhoto {
                record.motionPhoto = MotionPhotoInfo(sourceKind: motion.kind ?? "unknown",
                    isDualStream: (motion.streamCount ?? 1) > 1, durationMs: motion.durationMs,
                    videoWidth: motion.videoWidth, videoHeight: motion.videoHeight, hasAudio: motion.hasAudio)
            }
            if let mode = item.appleLivePhotoModeOverride {
                record.appleLivePhotoModeOverride = mode == "followOutputTarget" ? .auto : AppleLivePhotoDefaultPolicy(rawValue: mode)
            }
            record.options = item.photoOptions
            record.androidMotionOverride = item.androidMotionOverride
            if item.isDone {
                if let completed = item.completedPhotoOptions {
                    record.config = ConversionConfig().applying(completed)
                }
                if let target = item.completedTarget {
                    var settings = record.config ?? ConversionConfig().applying(item.photoOptions)
                    settings.outputTarget = target
                    record.config = settings
                }
                if let motion = item.completedAndroidMotion {
                    record.outcome?.androidMotion = motion
                    var settings = record.config ?? ConversionConfig().applying(item.photoOptions)
                    settings.androidMotion = motion.request
                    settings.outputContainer = motion.container
                    if let quality = motion.jpegQuality { settings.jpegQuality = quality }
                    record.config = settings.conversionRequest(motion: .android)
                }
                if !item.collectOutputFiles(for: &record) {
                    record.status = .pending
                    record.outputPath = nil
                    record.outcome = nil
                }
            }
            return record
        }
    }

    /// A checkpoint describing the native journal, for the Flutter app.
    /// `resolve` maps journal paths to the absolute paths Flutter should see.
    public static func from(journal: QueueJournal, config: ConversionConfig, appVersion: String,
                            startedAt: Date = Date(), resolve: (String) -> String = { $0 }) -> FlutterCheckpoint {
        let items = journal.records.map { r -> Item in
            let status: Status
            switch r.status {
            case .succeeded: status = .converted
            case .failed: status = .failed
            case .pending, .running: status = .pending
            }
            var item = Item(inputPath: resolve(r.inputPath), outputPath: r.outputPath.map(resolve) ?? "",
                        status: status, error: r.errorMessage, family: r.outcome?.family,
                        motionPhotoMode: r.motionMode?.rawValue)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: item.inputPath),
               let size = attrs[.size] as? NSNumber, let modified = attrs[.modificationDate] as? Date {
                item.inputSize = size.intValue
                item.inputMtimeMs = Int(modified.timeIntervalSince1970 * 1000)
            }
            item.hdrKind = r.hdrKind
            item.sourceStyles = r.sourceStyles
            item.sourcePortrait = r.sourcePortrait
            item.appleLiveMoviePath = r.appleLiveMoviePath.map(resolve)
            item.photoOptions = r.options
            item.androidMotionOverride = r.androidMotionOverride
            item.motionPhotoModeOverride = r.motionMode?.rawValue
            let paired = r.pairedVideoPath.map(resolve)
            let clips = (r.extraVideoPaths ?? []).map(resolve)
            if item.isDone {
                item.completedAndroidMotion = r.outcome?.androidMotion
                item.completedPhotoOptions = r.config.map(PhotoOptions.init(from:))
                item.completedTarget = r.config?.outputTarget
                var paths = [item.outputPath]
                if let paired {
                    paths.append(paired)
                    let parent = URL(fileURLWithPath: item.outputPath).deletingLastPathComponent()
                    if parent.pathExtension.lowercased() == "pvt" {
                        paths += [parent.path, parent.appendingPathComponent("metadata.plist").path]
                    }
                }
                item.publishedOutputPaths = paths + clips
            }
            if r.appleLiveMoviePath == nil && (r.motionPhoto != nil || paired != nil || !clips.isEmpty) {
                let info = r.motionPhoto
                let completed: MotionPhotoMode = item.completedAndroidMotion != nil ? .android :
                    paired != nil ? .livePhotoPair : clips.isEmpty ? .still : .stillAndVideo
                item.completedMotionPhotoMode = item.isDone ? completed : nil
                item.motionPhotoMode = (r.motionMode ?? config.motionPhotoDefaultMode).rawValue
                item.motionPhoto = MotionSummary(kind: info?.sourceKind, streamCount: info.map { $0.isDualStream ? 2 : 1 },
                    hasSeparatePrimaryVideo: clips.isEmpty ? nil : clips.count > 1,
                    durationMs: info?.durationMs, videoWidth: info?.videoWidth,
                    videoHeight: info?.videoHeight, hasAudio: info?.hasAudio)
            }
            if r.appleLiveMoviePath != nil {
                var settings = config.applying(r.options)
                if let policy = r.appleLivePhotoModeOverride {
                    item.appleLivePhotoModeOverride = policy == .auto ? "followOutputTarget" : policy.rawValue
                    settings.appleLivePhotoDefaultPolicy = policy
                }
                item.appleLivePhotoMode = r.appleLivePhotoMode ?? settings.effectiveAppleLivePhotoMode
                if item.isDone { item.completedAppleLivePhotoMode = item.appleLivePhotoMode }
            }
            return item
        }
        return FlutterCheckpoint(header: Header(configHash: configHash(config), totalJobs: items.count,
                                                startedAt: startedAt, appVersion: appVersion), items: items)
    }
}

private extension FlutterCheckpoint.Item {
    /// Flutter retains earlier generations in publishedOutputPaths. Select
    /// only the components of the completed mode at this still's location.
    func collectOutputFiles(for record: inout QueueJournal.Record) -> Bool {
        guard !outputPath.isEmpty else { return false }
        let url = URL(fileURLWithPath: outputPath)
        let parent = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension()
        let paths = Set(publishedOutputPaths ?? [])
        let mode = completedMotionPhotoMode ?? (motionPhoto == nil ? nil : motionPhotoMode.flatMap(MotionPhotoMode.init))
        let apple = record.appleLiveMoviePath != nil
        let pair = apple ? record.appleLivePhotoMode == .appleLivePhoto
            : mode == .livePhotoPair && !["jpg", "jpeg"].contains(url.pathExtension.lowercased())
        if pair {
            let movie = stem.appendingPathExtension("mov").path
            guard paths.contains(outputPath), paths.contains(movie) else { return false }
            if parent.pathExtension.lowercased() == "pvt" {
                guard paths.contains(parent.path), paths.contains(parent.appendingPathComponent("metadata.plist").path)
                else { return false }
            }
            record.pairedVideoPath = movie
        } else if !apple && mode == .stillAndVideo {
            guard paths.contains(outputPath) else { return false }
            // Swift's uniqueURL may have numbered a clip independently.
            func clip(_ role: String) -> String? {
                let base = stem.appendingPathExtension(role).path
                if paths.contains(base + ".mp4") { return base + ".mp4" }
                let candidates = paths.filter { path in
                    guard path.hasPrefix(base + " ("), path.hasSuffix(").mp4") else { return false }
                    return Int(path.dropFirst(base.count + 2).dropLast(5)) != nil
                }
                return candidates.count == 1 ? candidates.first : nil
            }
            guard let motion = clip("motion") else { return false }
            var clips = [motion]
            if motionPhoto?.hasSeparatePrimaryVideo != false {
                if let primary = clip("primary") { clips.append(primary) }
                else if motionPhoto?.hasSeparatePrimaryVideo == true { return false }
            }
            record.extraVideoPaths = clips
        }
        return true
    }
}

extension QueueJournal.Record {
    /// Restore a single generation under one free stem, keeping loose pairs
    /// and split clips together even if only a companion name is taken.
    public func copyCheckpointOutput(to root: URL, input: URL, defaults: ConversionConfig) throws -> ConversionProduct {
        guard status == .succeeded, let outputPath else { throw CocoaError(.fileReadCorruptFile) }
        let fm = FileManager.default
        let source = URL(fileURLWithPath: outputPath)
        let parent = source.deletingLastPathComponent()
        let movie = pairedVideoPath.map(URL.init(fileURLWithPath:))
        let clips = (extraVideoPaths ?? []).map(URL.init(fileURLWithPath:))
        let bundled = movie != nil && parent.pathExtension.lowercased() == "pvt"
        let google = appleLivePhotoMode == .googleHeic || appleLivePhotoMode == .googleJpeg
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var written: [URL] = []
        func copy(_ from: URL, _ to: URL) throws {
            guard try from.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try fm.copyItem(at: from, to: to)
            written.append(to)
        }
        let still: URL
        var paired: URL?
        var extras: [URL] = []
        do {
            if bundled, let movie {
                let directory = OutputPlanner.uniqueURL(root.appendingPathComponent(parent.lastPathComponent)) {
                    fm.fileExists(atPath: $0.path)
                }
                try fm.createDirectory(at: directory, withIntermediateDirectories: false)
                written.append(directory)
                still = directory.appendingPathComponent(source.lastPathComponent)
                let video = directory.appendingPathComponent(movie.lastPathComponent)
                try copy(source, still)
                try copy(movie, video)
                try copy(parent.appendingPathComponent("metadata.plist"), directory.appendingPathComponent("metadata.plist"))
                paired = video
            } else {
                let suffixes = movie != nil ? ["mov"] : Array(["motion.mp4", "primary.mp4"].prefix(clips.count))
                func companions(_ url: URL) -> [URL] {
                    suffixes.map { url.deletingPathExtension().appendingPathExtension($0) }
                }
                still = OutputPlanner.uniqueURL(root.appendingPathComponent(source.lastPathComponent),
                    motionPhoto: (google || outcome?.androidMotion != nil)
                        && source.deletingPathExtension().lastPathComponent.hasSuffix("_MP")) { candidate in
                    ([candidate] + companions(candidate)).contains { fm.fileExists(atPath: $0.path) }
                }
                try copy(source, still)
                let targets = companions(still)
                if let movie {
                    try copy(movie, targets[0])
                    paired = targets[0]
                } else {
                    for (clip, target) in zip(clips, targets) { try copy(clip, target) }
                    extras = targets
                }
            }
        } catch {
            for file in written.reversed() { try? fm.removeItem(at: file) }
            throw error
        }
        var settings = config ?? defaults
        settings.outputContainer = ["jpg", "jpeg"].contains(still.pathExtension.lowercased()) ? .jpeg : .heic
        var result = outcome ?? ConversionOutcome(success: true)
        if appleLivePhotoMode == .googleHeic { result.mode = "google-heic" }
        if appleLivePhotoMode == .googleJpeg { result.mode = "google-jpeg" }
        return ConversionProduct(inputURL: input, outputURL: still, outcome: result,
                                 config: settings, pairedVideoURL: paired, extraVideoURLs: extras)
    }
}
