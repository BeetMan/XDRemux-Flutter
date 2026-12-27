import Foundation

/// Decides where a conversion writes and what the published file is called.
/// Pure functions so the rules are testable without a file system.
///
/// Rules follow the Flutter app: `<stem><suffix>.heic`, optionally under a
/// per-mode folder ("OPPO 兼容" / "Apple 标准") when `categorizeOutputByMode`
/// is on; JPEG inputs keep their stem (the Flutter app writes `name.jpg_iso.heic`
/// only in the organize page, which is out of scope here).
public enum OutputPlanner {
    public static func publishedFileName(forInput inputName: String, config: ConversionConfig) -> String {
        let stem = (inputName as NSString).deletingPathExtension
        return "\(stem)\(config.fileNameSuffix).\(config.outputContainer == .jpeg ? "jpg" : "heic")"
    }

    public static func modeFolderName(_ mode: OutputMode) -> String {
        switch mode {
        case .oppo: return "OPPO 兼容"
        case .apple: return "Apple 标准"
        }
    }

    /// Final location inside `outputRoot` (the user's chosen directory or the
    /// app's own `outputs/` folder).
    public static func publishedURL(forInput inputName: String, config: ConversionConfig, outputRoot: URL,
                                    android: Bool = false) -> URL {
        var dir = outputRoot
        if android {
            if config.categorizeOutputByMode { dir.appendPathComponent("Android Motion Photo", isDirectory: true) }
            var stem = (inputName as NSString).deletingPathExtension
            if stem.hasSuffix("_MP") { stem.removeLast(3) }
            return dir.appendingPathComponent(stem + "_MP." + (config.outputContainer == .jpeg ? "jpg" : "heic"))
        }
        if config.categorizeOutputByMode {
            dir.appendPathComponent(config.outputContainer == .jpeg ? "HDR JPEG" : modeFolderName(config.outputMode), isDirectory: true)
        }
        return dir.appendingPathComponent(publishedFileName(forInput: inputName, config: config))
    }

    /// Task-private scratch path; a conversion writes here and is published
    /// only after verification (plan §3 P1).
    public static func temporaryURL(forInput inputName: String, config: ConversionConfig, scratchRoot: URL, token: UUID = UUID()) -> URL {
        scratchRoot
            .appendingPathComponent(token.uuidString, isDirectory: true)
            .appendingPathComponent(publishedFileName(forInput: inputName, config: config))
    }

    /// A queue reserves a complete pair (or the package) before the job
    /// starts. Overwrite applies to existing output names, never to a source
    /// or a different queue item's result.
    public static func queueDestination(forInput name: String, config: ConversionConfig, root: URL,
                                        live: AppleLivePhotoMode, motion: MotionPhotoMode?,
                                        protected: Set<String>, exists: (URL) -> Bool) -> (still: URL, paths: Set<String>) {
        var naming = config.livePhotoRequest(mode: live, sourceStyles: 0, sourcePortrait: false)
        let google = live == .googleHeic || live == .googleJpeg
        if google { naming.fileNameSuffix = "_MP" }
        let planned = publishedURL(forInput: name, config: naming, outputRoot: root, android: motion == .android)
        func files(_ still: URL) -> [URL] {
            let stem = still.deletingPathExtension()
            #if os(macOS)
            if live == .appleLivePhoto && config.livePhotoBundle {
                return [stem.appendingPathExtension("pvt")]
            }
            #endif
            if live == .appleLivePhoto || motion == .livePhotoPair {
                return [still, stem.appendingPathExtension("mov")]
            }
            return [still]
        }
        let target = uniqueURL(planned, motionPhoto: google || motion == .android) { candidate in
            files(candidate).contains { file in
                protected.contains(file.standardizedFileURL.path.lowercased())
                    || ((!config.skipExisting || candidate != planned) && exists(file))
            }
        }
        return (target, Set(files(target).map { $0.standardizedFileURL.path.lowercased() }))
    }

    /// Appends ` (2)`, ` (3)`, … before the extension until `exists` is false.
    public static func uniqueURL(_ url: URL, motionPhoto: Bool = false, exists: (URL) -> Bool) -> URL {
        guard exists(url) else { return url }
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let stem = motionPhoto ? String(base.dropLast(3)) : base
        let ext = url.pathExtension
        var n = 2
        while true {
            let candidate = dir.appendingPathComponent("\(stem) (\(n))\(motionPhoto ? "_MP" : "")").appendingPathExtension(ext)
            if !exists(candidate) { return candidate }
            n += 1
        }
    }
}
