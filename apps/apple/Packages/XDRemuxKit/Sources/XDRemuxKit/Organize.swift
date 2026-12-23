import Foundation
import XDRemuxModel

public struct OrganizeScan: Sendable {
    public let entries: [OrganizePlanner.Entry]
    public let errors: [String]
}

extension XDRemuxEngine {
    /// Discover originals once. Explicit stills also look up their sibling MOVs.
    public func organizePlan(inputs: [URL], output: URL, layout: OrganizePlanner.Layout,
                             recursive: Bool, excluding: Set<URL> = [],
                             progress: @MainActor @Sendable (Double) -> Void = { _ in }) async throws
        -> OrganizeScan {
        let fm = FileManager.default
        let root = output.standardizedFileURL
        let imageTypes = Set(["heic", "heif", "jpg", "jpeg"])
        let outputID = try? root.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        var errors = [String]()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
        var photos = Set<URL>()
        var movies = Set<URL>()
        var explicitParents = Set<URL>()

        func outsideBundle(_ url: URL) throws {
            if url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".pvt") }) {
                throw XDRemuxError.coreFailure(message: "Live Photo bundle: \(url.path)")
            }
        }
        func scan(_ directory: URL, moviesOnly: Bool = false) throws {
            let children = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                      options: .skipsHiddenFiles)
            // Foundation can enumerate /var as /private/var. Compare and
            // deduplicate entries using the same spelling as explicit inputs.
            for url in children {
                let child = url.standardizedFileURL
                let ext = child.pathExtension.lowercased()
                if moviesOnly && ext != "mov" { continue }
                if excluding.contains(child) { continue }
                do {
                    let values = try child.resourceValues(forKeys: keys)
                    if values.isSymbolicLink == true { continue }
                    if values.isDirectory == true {
                        guard recursive, !moviesOnly, ext != "pvt", values.isPackage != true,
                              child.path != root.path else { continue }
                        if let outputID,
                           let id = try? child.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
                           id.isEqual(outputID) { continue }
                        try scan(child)
                    } else if values.isRegularFile == true {
                        if ext == "mov" { movies.insert(child) }
                        else if imageTypes.contains(ext) { photos.insert(child) }
                    }
                } catch {
                    errors.append("\(child.path) — \(error.localizedDescription)")
                }
            }
        }

        try outsideBundle(root)
        var directory: ObjCBool = false
        if fm.fileExists(atPath: root.path, isDirectory: &directory), !directory.boolValue {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: root.path])
        }
        for input in inputs {
            let url = input.standardizedFileURL
            try outsideBundle(url)
            let values = try url.resourceValues(forKeys: keys)
            if values.isDirectory == true && values.isSymbolicLink != true {
                try scan(url)
            } else if values.isRegularFile == true && values.isSymbolicLink != true &&
                        imageTypes.contains(url.pathExtension.lowercased()) {
                photos.insert(url)
                explicitParents.insert(url.deletingLastPathComponent())
            } else {
                throw XDRemuxError.coreFailure(message: "Expected HEIC, HEIF, JPEG or a directory: \(url.path)")
            }
        }
        for parent in explicitParents { try scan(parent, moviesOnly: true) }

        func stem(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
        let indexed = Dictionary(grouping: movies.sorted { $0.path < $1.path }, by: stem)
        var items = [OrganizePlanner.Item]()
        for photo in photos.sorted(by: { $0.path < $1.path }) {
            let classification = try? await classify(path: photo.path)
            let candidates = indexed[stem(photo)] ?? []
            let parent = photo.deletingLastPathComponent().path
            let local = candidates.filter { $0.deletingLastPathComponent().path == parent }
            let others = candidates.filter { $0.deletingLastPathComponent().path != parent }
            var paired: URL?
            for movie in local + others {
                if try await livePhotoPairValid(still: photo.path, video: movie.path) {
                    paired = movie
                    break
                }
            }
            var item = OrganizePlanner.Item(sourceURL: photo, folderName: classification?.folderName, pairedVideoURL: paired)
            item.modeKey = classification?.modeKey
            item.metadataStatus = classification?.status
            items.append(item)
            await progress(Double(items.count) / Double(photos.count))
        }
        let entries = OrganizePlanner.plan(items, root: root, layout: layout,
                                           exists: DefaultConversionFileSystem().entryExists)
        return OrganizeScan(entries: entries, errors: errors)
    }

    /// A preview never grants permission to replace a destination.
    public func copyOrganized(_ entries: [OrganizePlanner.Entry]) async -> OrganizePlanner.Outcome {
        await OrganizePlanner.execute(entries) { entry in
            let fm = FileManager.default
            let directory = entry.destination.deletingLastPathComponent()
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if let video = entry.item.pairedVideoURL, let target = entry.videoDestination {
                _ = try await publishLivePhotoPairFiles(still: entry.item.sourceURL.path, video: video.path,
                                                        toStill: entry.destination.path, toVideo: target.path, replace: false)
            } else {
                let stage = directory.appendingPathComponent(".organize-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: stage) }
                try fm.copyItem(at: entry.item.sourceURL, to: stage)
                try fm.moveItem(at: stage, to: entry.destination)
            }
        }
    }
}
