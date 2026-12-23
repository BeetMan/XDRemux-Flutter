import ArgumentParser
import Foundation
import XDRemuxKit
import XDRemuxModel

struct Categorize: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Copy originals by capture mode, keeping verified Live Photo pairs together.")

    @Argument(help: "HEIC, HEIF, JPEG files or directories.")
    var inputs: [String]

    @Option(name: .shortAndLong, help: "Root for 静态照片 and 实况照片.")
    var output: String

    @Flag(name: .shortAndLong, help: "Scan subdirectories, skipping packages and the output directory.")
    var recursive = false

    @Flag(name: .long, help: "Preview destinations without creating directories or files.")
    var dryRun = false

    @Flag(name: .long, help: "Print one receipt with a row for each image and paired video.")
    var json = false

    mutating func run() async throws {
        let engine = XDRemuxEngine.shared
        let scan: OrganizeScan
        let root = URL(fileURLWithPath: output).standardizedFileURL
        let fs = DefaultConversionFileSystem()
        var inPlace: URL?
        var sources = [URL]()
        for path in inputs {
            let source = URL(fileURLWithPath: path).standardizedFileURL
            if fs.sameFile(source, root) {
                if inPlace != nil { continue }
                inPlace = source
            }
            sources.append(source)
        }
        let excluded = inPlace.map { input in
            Set(["静态照片", "实况照片", "Still Photos", "Live Photos"].map {
                input.appendingPathComponent($0, isDirectory: true)
            })
        } ?? []
        do {
            scan = try await engine.organizePlan(
                inputs: sources, output: root,
                layout: .init(stillFolder: "静态照片", liveFolder: "实况照片"), recursive: recursive, excluding: excluded)
        } catch {
            throw ValidationError(error.localizedDescription)
        }
        let plan = scan.entries
        if !json {
            for error in scan.errors { FileHandle.standardError.write(Data((error + "\n").utf8)) }
        }
        guard !plan.isEmpty || !scan.errors.isEmpty else { throw ValidationError("No HEIC, HEIF or JPEG images found.") }

        var failures: [URL: String] = [:]
        if !dryRun {
            let result = await engine.copyOrganized(plan)
            failures = Dictionary(uniqueKeysWithValues: result.failed)
        }

        var rows = [[String: Any]]()
        var counts = [String: Int]()
        for (index, entry) in plan.enumerated() {
            let item = entry.item
            let error = failures[item.sourceURL]
            let disposition: String
            if entry.isDuplicate { disposition = "duplicate" }
            else if error != nil { disposition = "failed" }
            else { disposition = dryRun ? "dry-run" : "copied" }
            let classification: [String: Any] = [
                "asset_type": item.isLivePhoto ? "live-photo" : "static-photo",
                "folder": item.folderName ?? "",
                "primary_capture_mode": item.modeKey as Any? ?? NSNull(),
                "metadata_status": item.metadataStatus as Any? ?? NSNull()
            ]
            var members = [(item.sourceURL, entry.destination, "primary-image")]
            if let video = item.pairedVideoURL, let destination = entry.videoDestination {
                members.append((video, destination, "paired-video"))
            }
            for (source, destination, role) in members {
                counts[disposition, default: 0] += 1
                if json {
                    rows.append(["asset_id": "asset-\(index + 1)", "source": source.path,
                                 "destination": destination.path, "role": role, "disposition": disposition,
                                 "classification": classification, "error": error as Any? ?? NSNull()])
                } else {
                    let detail = error.map { " (\($0))" } ?? ""
                    print("[\(disposition)] \(source.path) → \(destination.path)\(detail)")
                }
            }
        }
        if json {
            emitJSON(["schema_version": 1, "command": "categorize", "plan_id": UUID().uuidString,
                      "scan_errors": scan.errors, "processed": rows.count, "copied": counts["copied", default: 0],
                      "dry_run": counts["dry-run", default: 0], "duplicates": counts["duplicate", default: 0],
                      "failed": counts["failed", default: 0], "items": rows])
        }
        if !failures.isEmpty || !scan.errors.isEmpty { throw ExitCode.failure }
    }
}
