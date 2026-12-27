// SPDX-License-Identifier: GPL-3.0-only
import ArgumentParser
import Foundation
import XDRemuxKit

struct HDRLook: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hdr-look",
        abstract: "Render a new static HDR HEIC or copy a validated HDR still unchanged.",
        discussion: """
            De-LTM uses embedded Photographic Styles, StyleDeltaMap and LinearThumbnail. \
            It requires Apple Silicon, macOS 27 or newer, and xdremux-texture-adapter. \
            Use --no-de-ltm to keep the original gain map and every source byte. \
            Legacy Apple-only gain maps also require the adapter for readback. \
            Only HEIC/HEIF still images are exported. Existing files stay untouched.
            """)

    @Argument(help: "HEIC / HEIF stills or directories.")
    var inputs: [String]

    @Option(name: .shortAndLong, help: "Destination directory. Defaults to HDR-Look-<id> beside the first input.")
    var output: String?

    @Flag(name: .shortAndLong, help: "Include subdirectories. Skip symbolic links, PVT packages and generated results.")
    var recursive = false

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
        let sources = try collect(roots, destination: dir)
        guard !sources.isEmpty else { throw ValidationError("No HEIC or HEIF still images found.") }

        var results = [[String: Any]]()
        var failures = 0
        var names = Set<String>()
        for source in sources {
            // Resolve batch collisions separately from files already on disk.
            // Repeating the command addresses the same targets and refuses them.
            let stem = source.deletingPathExtension().lastPathComponent
            var name = "\(stem).hdr-look.heic"
            var counter = 2
            while !names.insert(name.lowercased()).inserted {
                name = "\(stem)-\(counter).hdr-look.heic"
                counter += 1
            }
            let target = dir.appendingPathComponent(name)
            do {
                let report = try await XDRemuxEngine.shared.hdrLook(
                    input: source.path, output: target.path, deLTM: deLTM,
                    hdrUpconvert: hdrUpconvert, dryRun: dryRun)
                try report.checked()
                guard let result = try JSONSerialization.jsonObject(with: Data(report.raw.utf8)) as? [String: Any] else {
                    throw XDRemuxError.malformedReport("Unexpected HDR Look result")
                }
                results.append(result)
                if !json && !dryRun { print("\(source.path) → \(target.path)") }
            } catch {
                failures += 1
                let message = error.localizedDescription
                results.append(["input": source.path, "output": target.path, "status": "failed", "error": message])
                if !json && !dryRun {
                    FileHandle.standardError.write(Data("\(source.path): \(message)\n".utf8))
                }
            }
        }
        if json || dryRun {
            emitJSON(["schema_version": 2, "command": "hdr-look", "output_dir": dir.path,
                      "de_ltm": deLTM, "hdr_upconvert": hdrUpconvert, "dry_run": dryRun,
                      dryRun ? "items" : "results": results, "failures": failures])
        }
        if failures > 0 { throw ExitCode(1) }
    }

    private func collect(_ roots: [URL], destination: URL) throws -> [URL] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        var files = [URL]()
        var seen = Set<String>()

        func visit(_ url: URL, explicit: Bool) throws {
            let name = url.lastPathComponent.lowercased()
            let ext = url.pathExtension.lowercased()
            let facts = try url.resourceValues(forKeys: keys)
            if facts.isSymbolicLink == true || ext == "pvt" { return }
            if facts.isDirectory == true {
                if !explicit && (!recursive || url.path == destination.path || name.hasPrefix("hdr-look-") || name.hasSuffix(".hdr-look")) { return }
                let children = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
                for child in children.sorted(by: { $0.path < $1.path }) {
                    try visit(child, explicit: false)
                }
            } else if facts.isRegularFile == true && ["heic", "heif"].contains(ext) {
                if !explicit && name.hasSuffix(".hdr-look.heic") { return }
                if seen.insert(url.path).inserted { files.append(url) }
            } else if explicit {
                throw ValidationError("hdr-look accepts static HEIC / HEIF only: \(url.path)")
            }
        }
        for root in roots { try visit(root, explicit: true) }
        return files
    }
}
