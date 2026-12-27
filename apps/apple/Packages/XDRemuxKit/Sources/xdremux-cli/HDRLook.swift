// SPDX-License-Identifier: GPL-3.0-only
import ArgumentParser
import Foundation
import XDRemuxKit

struct HDRLook: AsyncParsableCommand {
    private static let photosEditingNote = """
        In Photos on Mac, a new key photo may look darker. With Photographic Styles, \
        saving a new key photo or color edits may also dim HDR playback. Keep the original export.
        """

    static let configuration = CommandConfiguration(
        commandName: "hdr-look",
        abstract: "Render HDR HEIC stills and matching Main 10 HLG Live Photo videos.",
        discussion: """
            De-LTM uses embedded Photographic Styles, StyleDeltaMap and LinearThumbnail. \
            It requires Apple Silicon, macOS 27 or newer, and xdremux-texture-adapter. \
            Use --no-de-ltm to keep the still intact and match the video highlights to its gain map. \
            Live Photo video and legacy Apple gain map readback also require the adapter. \
            Same-name HEIC and MOV files are paired by content identifier. \
            Pass a renamed MOV explicitly. Existing files stay untouched.

            \(photosEditingNote)
            """)

    @Argument(help: "HEIC / HEIF stills, paired MOV files or directories.")
    var inputs: [String]

    @Option(name: .shortAndLong, help: "Destination directory. Defaults to HDR-Look-<id> beside the first input.")
    var output: String?

    @Flag(name: .shortAndLong, help: "Include subdirectories. Skip symbolic links, PVT packages and generated results.")
    var recursive = false

    enum MotionFormat: String, ExpressibleByArgument, CaseIterable { case pair, pvt }

    @Option(help: "Export Live Photos as HEIC + MOV (pair) or a .pvt package. Standalone stills stay HEIC.")
    var motionFormat: MotionFormat = .pair

    @Flag(help: "Export just the HEIC even if a sibling MOV is present.")
    var stillOnly = false

    @Flag(name: .customLong("de-ltm"), inversion: .prefixedNo, help: "Reduce local tone mapping using embedded Styles.")
    var deLTM = true

    @Flag(name: .customLong("hdr-upconvert"), inversion: .prefixedNo, help: "With De-LTM disabled, preserve a valid ISO or Apple HDR gain map.")
    var hdrUpconvert = true

    @Flag(help: "Print a JSON plan without writing files or invoking the Apple adapter.")
    var dryRun = false

    @Flag(help: "Print a JSON batch receipt.")
    var json = false

    mutating func run() async throws {
        guard deLTM || hdrUpconvert else {
            FileHandle.standardError.write(Data("hdr-look: enable --de-ltm or --hdr-upconvert\n".utf8))
            throw ExitCode(2)
        }
        let watcher = InterruptWatcher()
        defer { watcher.stop() }
        let command = self
        let job = Task { try await command.export() }
        watcher.onInterrupt = { job.cancel() }
        if watcher.triggered { job.cancel() }
        do { try await job.value }
        catch is CancellationError { throw ExitCode(130) }
    }

    private func export() async throws {
        let roots = inputs.map { URL(fileURLWithPath: $0).standardizedFileURL }
        guard let first = roots.first else { throw ValidationError("No inputs.") }
        let dir = output.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            ?? first.deletingLastPathComponent().appendingPathComponent("HDR-Look-\(UUID().uuidString.prefix(8))", isDirectory: true)
        if ([dir] + roots).contains(where: { path in
            path.pathComponents.contains { $0.lowercased().hasSuffix(".pvt") }
        }) {
            throw ValidationError("Input and output must be outside Live Photo packages.")
        }
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: dir.path, isDirectory: &directory), !directory.boolValue {
            throw ValidationError("Output must be a directory: \(dir.path)")
        }
        let sources = try await collect(roots, destination: dir)
        guard !sources.isEmpty else { throw ValidationError("No HEIC or HEIF still images found.") }

        var results = [[String: Any]]()
        var failures = 0
        var names = Set<String>()
        var cancelled = false
        for item in sources {
            let source = item.photo
            let ext = item.movie != nil && motionFormat == .pvt ? "pvt" : "heic"
            // Resolve batch collisions separately from files already on disk.
            // Repeating the command addresses the same targets and refuses them.
            let stem = source.deletingPathExtension().lastPathComponent
            var name = "\(stem).hdr-look.\(ext)"
            var counter = 2
            while !names.insert(name.lowercased()).inserted {
                name = "\(stem)-\(counter).hdr-look.\(ext)"
                counter += 1
            }
            let target = dir.appendingPathComponent(name)
            do {
                try Task.checkCancellation()
                let report = try await XDRemuxEngine.shared.hdrLook(
                    input: source.path, output: target.path, movie: item.movie?.path, deLTM: deLTM,
                    hdrUpconvert: hdrUpconvert, dryRun: dryRun)
                try report.checked()
                guard let result = try JSONSerialization.jsonObject(with: Data(report.raw.utf8)) as? [String: Any] else {
                    throw XDRemuxError.malformedReport("Unexpected HDR Look result")
                }
                results.append(result)
                if !json && !dryRun {
                    print("\(source.path) → \(target.path)")
                    if let movie = item.movie, let video = result["output_video"] as? String {
                        print("\(movie.path) → \(video)")
                    }
                }
            } catch {
                cancelled = error is CancellationError
                let message = cancelled ? "conversion cancelled" : error.localizedDescription
                var row: [String: Any] = ["input": source.path, "output": target.path,
                                           "status": cancelled ? "cancelled" : "failed", "error": message]
                row["input_video"] = item.movie?.path
                results.append(row)
                if cancelled { break }
                failures += 1
                if !json && !dryRun {
                    FileHandle.standardError.write(Data("\(source.path): \(message)\n".utf8))
                }
            }
        }
        if results.contains(where: { $0["output_video"] != nil }) {
            FileHandle.standardError.write(Data("hdr-look: \(Self.photosEditingNote)\n".utf8))
        }
        if json || dryRun {
            emitJSON(["schema_version": 2, "command": "hdr-look", "output_dir": dir.path,
                      "de_ltm": deLTM, "hdr_upconvert": hdrUpconvert, "dry_run": dryRun,
                      "live_photo_output": stillOnly ? "still" : motionFormat.rawValue,
                      dryRun ? "items" : "results": results, "failures": failures, "cancelled": cancelled])
        }
        if cancelled { throw CancellationError() }
        if failures > 0 { throw ExitCode(1) }
    }

    private struct Capture {
        let photo: URL
        let movie: URL?
    }

    /// Resolve the entire set before publishing. A movie can belong to only
    /// one still, even when both its folder and its path appear on the command line.
    private func collect(_ roots: [URL], destination: URL) async throws -> [Capture] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        let imageTypes = Set(["heic", "heif"])
        var photos = [URL]()
        var seen = Set<URL>()
        var movies = Set<URL>()
        var explicitMovies = Set<URL>()
        var explicitPhotos = Set<URL>()

        func stem(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
        func key(_ url: URL) -> URL {
            url.deletingLastPathComponent().appendingPathComponent(stem(url), isDirectory: false)
        }

        func visit(_ url: URL, explicit: Bool) throws {
            try Task.checkCancellation()
            let name = url.lastPathComponent.lowercased()
            let ext = url.pathExtension.lowercased()
            let facts = try url.resourceValues(forKeys: keys)
            if facts.isSymbolicLink == true || ext == "pvt" { return }
            if facts.isDirectory == true {
                if !explicit && (!recursive || url.path == destination.path || name.hasPrefix("hdr-look-") || name.hasSuffix(".hdr-look")) { return }
                let children = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
                for child in children.sorted(by: { $0.path < $1.path }) {
                    try visit(child.standardizedFileURL, explicit: false)
                }
            } else if facts.isRegularFile == true && (explicit || !stem(url).hasSuffix(".hdr-look")) {
                if imageTypes.contains(ext) {
                    if seen.insert(url).inserted { photos.append(url) }
                    if explicit && !stillOnly { explicitPhotos.insert(url) }
                } else if ext == "mov" && !stillOnly {
                    movies.insert(url)
                    if explicit { explicitMovies.insert(url) }
                } else if explicit {
                    throw ValidationError("Expected HEIC, HEIF, a paired MOV or a directory: \(url.path)")
                }
            }
        }
        for root in roots { try visit(root, explicit: true) }
        // A MOV supplied on its own can find its sibling. When stills were
        // selected, pair only those stills, including explicitly renamed ones.
        let findStills = photos.isEmpty
        let requests = findStills ? explicitMovies : explicitPhotos
        let requested = Set(requests.map(key))
        let parents = Set(requests.map { $0.deletingLastPathComponent() })
        for parent in parents.sorted(by: { $0.path < $1.path }) {
            let children = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
            for child in children.sorted(by: { $0.path < $1.path }) {
                let ext = child.pathExtension.lowercased()
                guard findStills ? imageTypes.contains(ext) : ext == "mov" else { continue }
                let url = child.standardizedFileURL
                if requested.contains(key(url)), try url.resourceValues(forKeys: keys).isRegularFile == true {
                    try visit(url, explicit: false)
                }
            }
        }

        let local = Dictionary(grouping: movies, by: key)
        let photoKeys = Set(photos.map(key))
        let renamed = explicitMovies.filter { !photoKeys.contains(key($0)) }
        var used = Set<URL>()
        var captures = [Capture]()
        for photo in photos {
            try Task.checkCancellation()
            // The core verifies same-name candidates before rendering. A
            // broken pair must not silently become a still export.
            var matches = local[key(photo)] ?? []
            if matches.isEmpty {
                for video in renamed {
                    try Task.checkCancellation()
                    if try await XDRemuxEngine.shared.livePhotoPairValid(still: photo.path, video: video.path) {
                        matches.append(video)
                    }
                }
            }
            guard matches.count <= 1 else {
                throw ValidationError("Ambiguous companion MOV for \(photo.path)")
            }
            if let movie = matches.first, !used.insert(movie).inserted {
                throw ValidationError("Ambiguous companion still for \(movie.path)")
            }
            captures.append(Capture(photo: photo, movie: matches.first))
        }
        if let unmatched = explicitMovies.subtracting(used).sorted(by: { $0.path < $1.path }).first {
            throw ValidationError("No HEIC or HEIF with a matching Live Photo content identifier for \(unmatched.path)")
        }
        return captures
    }
}
