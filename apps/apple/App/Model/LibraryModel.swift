import CoreGraphics
import Foundation
import Observation
import XDRemuxKit
import XDRemuxModel

/// App state: imported photos, settings, and the conversion pipeline.
/// Platform-neutral; import pickers and export live in `Platform/`.
@MainActor
@Observable
final class LibraryModel {
    var items: [PhotoItem] = [] {
        didSet { persistJournal() }
    }
    var config: ConversionConfig {
        didSet {
            try? settingsStore.save(config)
            engine.setMaxConcurrency(config.maxConcurrentJobs)
            XDRemuxEngine.applyEncoderChoice(config)
            L10n.apply(config.language)
            if oldValue.outputTarget != config.outputTarget ||
                oldValue.motionPhotoDefaultMode != config.motionPhotoDefaultMode ||
                oldValue.androidMotion != config.androidMotion ||
                oldValue.inferenceBackend != config.inferenceBackend ||
                oldValue.appleLivePhotoDefaultPolicy != config.appleLivePhotoDefaultPolicy ||
                oldValue.applePhotographicStyles != config.applePhotographicStyles ||
                oldValue.applePhotographicStyles3 != config.applePhotographicStyles3 ||
                oldValue.applePortrait != config.applePortrait ||
                oldValue.oppoCompatibility != config.oppoCompatibility ||
                oldValue.oppoCameraTail != config.oppoCameraTail || oldValue.family != config.family {
                applyPolicies()
            }
        }
    }

    private func applyPolicies() {
        let defaults = config
        var updated = items
        for index in updated.indices where !updated[index].state.isBusy && updated[index].product == nil {
            updated[index].applyPolicy(defaults)
        }
        items = updated
    }

    /// Global `config` overlaid with `item.options` (if set on the detail card).
    func effectiveConfig(for item: PhotoItem) -> ConversionConfig {
        item.effectiveConfig(config)
    }

    /// The options shown on `item`'s detail card: its override, or the global defaults.
    func effectiveOptions(for item: PhotoItem) -> PhotoOptions {
        item.options ?? PhotoOptions(from: config)
    }

    var selectedID: PhotoItem.ID?
    var lastError: String?
    /// Non-error message for the user (checkpoint import summary).
    var notice: String?
    var isImporting = false
    var conversionReview: ConversionReview?
    /// Set by `--round-trip` so the four-step sheet opens at launch (smoke runs).
    var openRoundTripOnLaunch = false
    /// Where published files land; the app folder unless the user chose one.
    private(set) var outputRoot: URL
    var usesCustomOutputDirectory: Bool { outputLocation.isCustom }

    let coreVersion = XDRemuxEngine.coreVersion()
    let directories: AppDirectories

    private let engine: XDRemuxEngine
    private let settingsStore: SettingsStore
    private let journalStore: QueueJournalStore
    private let outputLocation: OutputLocation
    private var convertAllTask: Task<Void, Never>?
    /// Running single-photo conversions, so each can be cancelled.
    private var conversionTasks: [PhotoItem.ID: Task<Void, Never>] = [:]
    private var reservedOutputs = Set<String>()
    private var restoring = false

    init(engine: XDRemuxEngine = .shared,
         settingsStore: SettingsStore = .userDefaults(),
         directories: AppDirectories = .standard,
         outputLocation: OutputLocation = OutputLocation()) {
        self.engine = engine
        self.settingsStore = settingsStore
        self.directories = directories
        self.outputLocation = outputLocation
        self.journalStore = QueueJournalStore(fileURL: directories.journal)
        self.config = settingsStore.load()
        self.outputRoot = directories.outputs
        try? directories.ensureExists()
        L10n.apply(config.language)
        engine.setMaxConcurrency(config.maxConcurrentJobs)
        // Live Photo and writeback calls take no config; the encoder they use
        // is process-wide state in the core.
        XDRemuxEngine.applyEncoderChoice(config)
        outputRoot = outputLocation.resolve(fallback: directories.outputs)
        restoreJournal()
    }

    // MARK: - Output directory

    #if os(macOS)
    func chooseOutputDirectory() {
        if let url = outputLocation.chooseDirectory() {
            outputRoot = url
            config.outputDirectory = url.path
        }
    }
    #endif

    func resetOutputDirectory() {
        outputLocation.reset()
        outputRoot = directories.outputs
        config.outputDirectory = nil
    }

    // MARK: - Journal

    /// Rebuilds `items` from the journal, applying the restart rules; then
    /// re-reads classification and thumbnails for each restored input.
    private func restoreJournal() {
        guard let journal = try? journalStore.load()?.resolved(home: NSHomeDirectory()) else { return }
        let restored = journal.restored { FileManager.default.fileExists(atPath: $0) }
        restoring = true
        items = restored.records.map { record in
            var item = PhotoItem(id: record.id, sourceName: record.sourceName,
                                 inputURL: URL(fileURLWithPath: record.inputPath))
            item.originalPaths = record.originalPaths ?? []
            item.savedToPhotos = record.savedToPhotos
            item.motionMode = record.motionMode
            item.androidMotionOverride = record.androidMotionOverride
            item.motionPhoto = record.motionPhoto
            item.options = record.options
            item.appleLivePolicy = record.appleLivePhotoModeOverride
            item.appleLiveMovieURL = record.appleLiveMoviePath.map(URL.init(fileURLWithPath:))
            if let movie = item.appleLiveMovieURL, !FileManager.default.fileExists(atPath: movie.path) {
                item.appleLivePairError = L("实况视频不可用，已导入静帧。")
            }
            switch record.status {
            case .pending, .running:
                item.state = .inspecting
            case .succeeded:
                if let out = record.outputPath, let outcome = record.outcome {
                    let product = ConversionProduct(
                        inputURL: item.inputURL, outputURL: URL(fileURLWithPath: out),
                        outcome: outcome, config: record.config ?? ConversionConfig(),
                        pairedVideoURL: record.pairedVideoPath.map(URL.init(fileURLWithPath:)),
                        extraVideoURLs: (record.extraVideoPaths ?? []).map(URL.init(fileURLWithPath:)))
                    if product.bundleURL != nil {
                        item.restoringBundle = product
                    } else {
                        item.state = .done(product)
                    }
                } else {
                    item.state = .failed(L("记录不完整，请重新转换"))
                }
            case .failed:
                item.state = .failed(record.errorMessage ?? L("失败"))
            }
            return item
        }
        restoring = false
        selectedID = items.first?.id
        let present = items.filter { FileManager.default.fileExists(atPath: $0.inputURL.path) }.map(\.id)
        let cache = inspectionCache
        let bundles = items.filter { $0.restoringBundle != nil }
        Task {
            for item in bundles {
                guard let product = item.restoringBundle, let url = product.bundleURL else { continue }
                let valid = (try? await engine.livePhotoBundleValid(bundle: url.path)) == true
                update(item.id) { restored in
                    restored.restoringBundle = nil
                    restored.state = valid ? .done(product) : .failed(L("实况包已损坏，请重新转换"))
                }
            }
            // Cached first (disk only, no core calls), so a library of a few
            // hundred photos is on screen at once; the rest go through the core.
            var uncached: [PhotoItem.ID] = []
            for id in present {
                if let (snapshot, thumbnail) = await Task.detached(priority: .userInitiated, operation: { cache.load(id) }).value {
                    apply(snapshot, thumbnail: thumbnail, to: id, keepState: true)
                } else {
                    uncached.append(id)
                }
            }
            for id in uncached { await inspect(id, keepState: true) }
        }
    }

    private var inspectionCache: InspectionCache { InspectionCache(root: directories.inspections) }

    private func apply(_ snapshot: InspectionSnapshot, thumbnail: CGImage?, to id: PhotoItem.ID, keepState: Bool) {
        let defaults = config
        update(id) { item in
            item.admission = snapshot.admission
            item.classification = snapshot.classification
            item.sourceStyles = snapshot.sourceStyles
            item.details = snapshot.details
            item.motionPhoto = snapshot.motionPhoto
            item.huawei = snapshot.huawei
            item.thumbnail = thumbnail
            item.applyPolicy(defaults)
            if !keepState || item.state == .inspecting { item.state = .ready }
        }
    }

    private func persistJournal() {
        guard !restoring else { return }
        let journal = QueueJournal(records: items.map { item in
            let status: QueueJournal.Record.Status
            var output: String?
            var outcome: ConversionOutcome?
            var config: ConversionConfig?
            var paired: String?
            var extras: [String]?
            var error: String?
            // The last published product remains the restart point until its
            // replacement has been verified and published.
            let completed = item.restoringBundle ?? item.previousProduct
            switch completed.map(PhotoItem.State.done) ?? item.state {
            case .inspecting, .ready: status = .pending
            case .converting: status = .running
            case .done(let p):
                status = .succeeded; output = p.outputURL.path; outcome = p.outcome; config = p.config
                paired = p.pairedVideoURL?.path; extras = p.extraVideoURLs.map(\.path)
            case .failed(let m): status = .failed; error = m
            }
            var record = QueueJournal.Record(id: item.id, sourceName: item.sourceName, inputPath: item.inputURL.path,
                                       status: status, outputPath: output, outcome: outcome, config: config,
                                       pairedVideoPath: paired, extraVideoPaths: extras, motionMode: item.motionMode,
                                       options: item.options,
                                       errorMessage: error, savedToPhotos: item.savedToPhotos)
            record.originalPaths = item.originalPaths
            record.motionPhoto = item.motionPhoto
            record.androidMotionOverride = item.androidMotionOverride
            record.appleLiveMoviePath = item.appleLiveMovieURL?.path
            record.appleLivePhotoModeOverride = item.appleLivePolicy
            if let product = item.product ?? completed, item.hasAppleLivePair {
                switch product.outcome.mode {
                case "google-heic": record.appleLivePhotoMode = .googleHeic
                case "google-jpeg": record.appleLivePhotoMode = .googleJpeg
                default: record.appleLivePhotoMode = product.isLivePhoto ? .appleLivePhoto : .stillOnly
                }
            }
            record.hdrKind = item.hdrKind
            record.sourceStyles = item.sourceStyles
            record.sourcePortrait = item.sourcePortrait
            return record
        })
        do { try journalStore.save(journal.portable(home: NSHomeDirectory())) } catch { lastError = L("无法保存队列状态：\(error.localizedDescription)") }
    }

    /// The pushed detail page on a compact phone (`NavigationStack` path).
    var detailPath: [PhotoItem.ID] = []
    /// Set to present the full-screen photo viewer.
    var photoViewer: PhotoViewerRequest?

    /// Puts the detail page on `id`, in whichever layout is up: the
    /// selection of the split view, the pushed page of the stack.
    func showDetail(_ id: PhotoItem.ID) {
        guard items.contains(where: { $0.id == id }) else { return }
        if selectedID != id { selectedID = id }
        if !detailPath.isEmpty, detailPath.last != id { detailPath = [id] }
    }

    var selectedItem: PhotoItem? {
        items.first { $0.id == selectedID }
    }

    var convertibleCount: Int {
        items.filter { $0.isConvertible && $0.state == .ready }.count
    }

    var isBatchRunning: Bool { convertAllTask != nil }

    var isConverting: Bool {
        convertAllTask != nil || items.contains { if case .converting = $0.state { return true } else { return false } }
    }

    /// Photos with a finished output, whatever happened to it since.
    var finishedCount: Int {
        items.filter { $0.product != nil }.count
    }

    // MARK: - Launch arguments

    /// `XDRemux --import a.heic b.heic [--convert-all]` imports files at
    /// launch (scripting, CI smoke, "open with" from a shell). Paths must be
    /// readable without security scope, so this is a developer/automation
    /// entry, not the user-facing import.
    // MARK: - Flutter checkpoint interop

    /// Imports a Flutter `xdremux_checkpoint.jsonl`. Inputs are copied into
    /// the sandbox like any import; finished outputs are copied into the
    /// outputs folder so the item restores as done. Paths the sandbox cannot
    /// read (no folder grant) become visible failures, like a lost input.
    func importCheckpoint(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let checkpoint = FlutterCheckpoint.parse(jsonl: text) else {
            lastError = L("不是 Flutter 版的检查点文件（xdremux_checkpoint.jsonl）。")
            return
        }
        isImporting = true
        defer { isImporting = false }
        var restored = 0, redo = 0, unreadable = 0
        for record in checkpoint.journalRecords() {
            let input = URL(fileURLWithPath: record.inputPath)
            guard let copy = try? copyIntoInputs(input, named: record.sourceName) else {
                var item = PhotoItem(sourceName: record.sourceName, inputURL: input)
                item.state = .failed(L("无法读取 \(record.inputPath)，请重新导入"))
                items.append(item); unreadable += 1
                continue
            }
            var item = PhotoItem(id: record.id, sourceName: record.sourceName, inputURL: copy)
            item.originalPaths = [input.path]
            item.motionMode = record.motionMode
            item.androidMotionOverride = record.androidMotionOverride
            item.motionPhoto = record.motionPhoto
            item.options = record.options
            item.appleLivePolicy = record.appleLivePhotoModeOverride
            if let movie = record.appleLiveMoviePath {
                await attachMovie(URL(fileURLWithPath: movie), to: &item)
            }
            if record.status == .succeeded, let out = record.outputPath,
               let product = try? await restoreOutput(URL(fileURLWithPath: out), item: item, record: record) {
                item.state = .done(product)
                restored += 1
            } else if record.status == .failed {
                item.state = .failed(record.errorMessage ?? L("失败"))
            } else {
                item.state = .inspecting; redo += 1
            }
            items.append(item)
            if selectedID == nil { selectedID = item.id }
            await inspect(item.id, keepState: true)
        }
        notice = L("已导入 Flutter 检查点：\(restored) 张已完成，\(redo) 张待转换，\(unreadable) 张无法读取。")
    }

    /// The native queue as a Flutter checkpoint (paths absolute, as the
    /// Flutter app on this Mac would need them).
    func exportCheckpointJSONL() -> String {
        let journal = (try? journalStore.load()?.resolved(home: NSHomeDirectory())) ?? QueueJournal()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return FlutterCheckpoint.from(journal: journal, config: config, appVersion: "native-\(version)").jsonl()
    }

    private func restoreOutput(_ url: URL, item: PhotoItem, record: QueueJournal.Record) async throws -> ConversionProduct {
        let movie = record.pairedVideoPath.map(URL.init(fileURLWithPath:))
        let parent = url.deletingLastPathComponent()
        let sources = movie != nil && parent.pathExtension.lowercased() == "pvt" ? [parent] :
            [url] + [movie].compactMap { $0 } + (record.extraVideoPaths ?? []).map(URL.init(fileURLWithPath:))
        let scoped = sources.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        if parent.pathExtension.lowercased() == "pvt" {
            guard try await engine.livePhotoBundleValid(bundle: parent.path) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        if let movie {
            guard try await engine.livePhotoPairValid(still: url.path, video: movie.path) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if record.appleLiveMoviePath != nil {
                guard try await engine.livePhotoPairValid(still: item.inputURL.path, video: movie.path) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        return try record.copyCheckpointOutput(to: outputRoot, input: item.inputURL, defaults: effectiveConfig(for: item))
    }

    /// Imports what the Share Extension left in the app-group inbox, then
    /// removes it (the import made its own sandbox copy). iOS only.
    func drainSharedInbox() async {
        #if os(iOS)
        let pending = SharedInbox.pending()
        guard !pending.isEmpty else { return }
        await importFiles(pending)
        for url in pending { try? FileManager.default.removeItem(at: url) }
        #endif
    }

    func handleLaunchArguments(_ arguments: [String] = CommandLine.arguments) async {
        if arguments.contains("--round-trip") { openRoundTripOnLaunch = true }
        guard let start = arguments.firstIndex(of: "--import") else { return }
        let rest = arguments[(start + 1)...]
        let paths = rest.prefix { !$0.hasPrefix("--") }
        await importFiles(paths.map { URL(fileURLWithPath: $0) })
        if rest.contains("--convert-all") {
            convertAll()
        }
    }

    // MARK: - Import

    /// Copies each picked file into the sandbox `inputs/` folder and inspects
    /// it. Security-scoped access is held only for the copy.
    func importFiles(_ urls: [URL]) async {
        isImporting = true
        defer { isImporting = false }
        let movies = urls.filter { $0.pathExtension.lowercased() == "mov" }
        let photos = urls.filter { $0.pathExtension.lowercased() != "mov" }
        if photos.isEmpty && !movies.isEmpty { notice = L("请同时选择实况照片和 MOV 视频。") }
        for original in photos {
            let scoped = original.startAccessingSecurityScopedResource()
            defer { if scoped { original.stopAccessingSecurityScopedResource() } }
            do {
                let bundle = original.pathExtension.lowercased() == "pvt"
                let members = bundle ? try FileManager.default.contentsOfDirectory(at: original, includingPropertiesForKeys: nil) : [original]
                guard let url = members.first(where: { !bundle || ["heic", "heif"].contains($0.pathExtension.lowercased()) }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let copy = try copyIntoInputs(url)
                var item = PhotoItem(sourceName: url.lastPathComponent, inputURL: copy)
                item.originalPaths = bundle ? [original.path, url.path] : [url.path]
                if ["heic", "heif"].contains(url.pathExtension.lowercased()) {
                    let stem = url.deletingPathExtension().lastPathComponent.lowercased()
                    let matches = movies.filter { $0.deletingPathExtension().lastPathComponent.lowercased() == stem }
                    var movie = bundle ? members.first { $0.pathExtension.lowercased() == "mov" }
                        : matches.first { $0.deletingLastPathComponent() == url.deletingLastPathComponent() } ?? matches.first
                    if movie == nil, let discovery = try? await engine.discoverAppleLiveMovie(still: url.path),
                       discovery.found, let path = discovery.moviePath { movie = URL(fileURLWithPath: path) }
                    if let movie {
                        await attachMovie(movie, to: &item)
                    } else if bundle {
                        item.appleLivePairError = L("实况视频不可用，已导入静帧。")
                    }
                    if let warning = item.appleLivePairError { notice = warning }
                }
                items.append(item)
                if selectedID == nil { selectedID = item.id }
                await inspect(item.id)
            } catch {
                lastError = L("导入 \(original.lastPathComponent) 失败：\(error.localizedDescription)")
            }
        }
    }

    private func attachMovie(_ movie: URL, to item: inout PhotoItem) async {
        let scoped = movie.startAccessingSecurityScopedResource()
        defer { if scoped { movie.stopAccessingSecurityScopedResource() } }
        do {
            let result = try await engine.verifyAppleLivePair(still: item.inputURL.path, movie: movie.path)
            guard result.paired else {
                item.appleLivePairError = result.errorMessage ?? L("实况视频不可用，已导入静帧。")
                return
            }
            item.appleLiveMovieURL = try copyIntoInputs(movie)
            item.originalPaths.append(movie.path)
        } catch {
            item.appleLivePairError = L("实况视频不可用，已导入静帧。")
        }
    }

    /// App-private root for the local-transfer service (certificate,
    /// staging, inbox). Next to `inputs`, so it is on the same volume and
    /// survives like the rest of the library.
    var transferRoot: URL {
        directories.inputs.deletingLastPathComponent().appendingPathComponent("transfer", isDirectory: true)
    }

    /// Copies a file into the library under a name of the caller's choosing
    /// (a received transfer: the leased path is called `data`).
    func importFile(at url: URL, named name: String) async {
        do {
            let copy = directories.inputs.appendingPathComponent("\(UUID().uuidString)-\(name)")
            try FileManager.default.copyItem(at: url, to: copy)
            let item = PhotoItem(sourceName: name, inputURL: copy)
            items.append(item)
            if selectedID == nil { selectedID = item.id }
            await inspect(item.id)
        } catch {
            lastError = L("导入 \(name) 失败：\(error.localizedDescription)")
        }
    }

    /// Imports a file the platform layer already materialised (Photos picker
    /// data, share extension inbox).
    func importMaterialised(name: String, data: Data) async {
        do {
            let copy = directories.inputs.appendingPathComponent("\(UUID().uuidString)-\(name)")
            try data.write(to: copy, options: .atomic)
            let item = PhotoItem(sourceName: name, inputURL: copy)
            items.append(item)
            if selectedID == nil { selectedID = item.id }
            await inspect(item.id)
        } catch {
            lastError = L("导入 \(name) 失败：\(error.localizedDescription)")
        }
    }

    /// Public variant for other flows (round trip) that need a sandbox copy
    /// without creating a library item.
    func materialise(_ url: URL) throws -> URL {
        try copyIntoInputs(url)
    }

    private func copyIntoInputs(_ url: URL, named name: String? = nil) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let copy = directories.inputs.appendingPathComponent("\(UUID().uuidString)-\(name ?? url.lastPathComponent)")
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }

    private func inspect(_ id: PhotoItem.ID, keepState: Bool = false) async {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let path = items[index].inputURL.path
        let url = items[index].inputURL
        async let admission = engine.outputAdmission(path: path)
        async let classification = engine.classify(path: path)
        async let details = engine.decodedPhotoDetails(path: path)
        async let motion = engine.motionPhotoInfo(path: path)
        async let huawei = engine.huaweiPhotoInfo(path: path)
        let thumbnail = await Task.detached(priority: .utility) {
            ImageLoading.thumbnail(at: url, maxPixelSize: 512)
        }.value
        do {
            let (c, d) = try await (classification, details)
            var styles = 0
            if d.applePhotographicStyles == true {
                styles = (try? await engine.verifyStyles3Output(path: path)) == true ? 3 : 2
            }
            let m = try? await motion
            let h = await huawei
            let snapshot = InspectionSnapshot(classification: c, admission: try await admission, sourceStyles: styles, details: d, motionPhoto: m, huawei: h)
            apply(snapshot, thumbnail: thumbnail, to: id, keepState: keepState)
            let cache = inspectionCache
            Task.detached(priority: .utility) { cache.store(id, snapshot: snapshot, thumbnail: thumbnail) }
        } catch {
            update(id) { item in
                item.thumbnail = thumbnail
                if !keepState || item.state == .inspecting {
                    item.state = .failed(L("读取失败：\(Self.readableError(error))"))
                }
            }
        }
    }

    // MARK: - Convert

    /// The same read-only plan feeds the detail card and the batch review.
    func androidPlan(for item: PhotoItem, config: ConversionConfig) async throws -> AndroidMotionOutput {
        if var plan = item.androidPlan, plan.request == config.androidMotion {
            if plan.lossy { plan.jpegQuality = config.jpegQuality }
            return plan
        }
        do {
            let plan = try await engine.planAndroidMotion(path: item.inputURL.path, config: config)
            try Task.checkCancellation()
            update(item.id) { $0.androidPlan = plan }
            return plan
        } catch {
            try Task.checkCancellation()
            let defaults = self.config
            update(item.id) {
                $0.androidRefusal = (config.androidMotion, Self.readableError(error))
                $0.applyPolicy(defaults)
            }
            throw error
        }
    }

    func convert(_ id: PhotoItem.ID) async {
        guard convertAllTask == nil, conversionReview == nil,
              let item = items.first(where: { $0.id == id }), item.isConvertible, !item.state.isBusy else { return }
        let request = effectiveConfig(for: item)
        if item.embeddedMode(request) == .android {
            startBatch([item])
            await convertAllTask?.value
        } else {
            await convert(item, config: request, root: outputRoot)
        }
    }

    private func protectedPaths(exceptEditing id: PhotoItem.ID? = nil) -> Set<String> {
        var protected = reservedOutputs
        for photo in photosToSave {
            for file in photo.product?.allFiles ?? [] { protected.insert(file.standardizedFileURL.path.lowercased()) }
        }
        for photo in items {
            for path in photo.originalPaths { protected.insert(URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()) }
            let previous = photo.id == id ? nil : photo.previousProduct
            for file in (photo.product ?? photo.restoringBundle ?? previous)?.allFiles ?? [] {
                protected.insert(file.standardizedFileURL.path.lowercased())
            }
        }
        return protected
    }

    private func convert(_ item: PhotoItem, config: ConversionConfig, root: URL,
                         android: ConversionReview.Output? = nil, inBatch: Bool = false) async {
        let id = item.id
        var config = config
        if let android { config.outputContainer = android.plan.container }
        let live = item.hasAppleLivePair ? config.effectiveAppleLivePhotoMode : .stillOnly
        var protected = Set<String>()
        #if os(macOS)
        // Preserve an unreadable package even when same-name replacement is enabled.
        if live == .appleLivePhoto, config.livePhotoBundle, config.skipExisting {
            let naming = config.livePhotoRequest(mode: live, sourceStyles: 0, sourcePortrait: false)
            let package = OutputPlanner.publishedURL(forInput: item.sourceName, config: naming, outputRoot: root)
                .deletingPathExtension().appendingPathExtension("pvt")
            if FileManager.default.fileExists(atPath: package.path),
               (try? await engine.livePhotoBundleValid(bundle: package.path)) != true {
                protected.insert(package.standardizedFileURL.path.lowercased())
            }
        }
        #endif
        guard !Task.isCancelled, !item.state.isBusy, item.isConvertible, conversionTasks[id] == nil,
              items.contains(where: { $0.id == id && $0.state == item.state }) else { return }
        let job = ConversionJob(backend: engine, scratchRoot: directories.scratch, outputRoot: root)
        let motion = item.embeddedMode(config)
        let destination: (still: URL, paths: Set<String>)
        if let android {
            destination = (android.still, [])
        } else {
            protected.formUnion(protectedPaths(exceptEditing: item.id))
            destination = OutputPlanner.queueDestination(
                forInput: item.sourceName, config: config, root: root,
                live: live, motion: motion, protected: protected, exists: job.fileSystem.entryExists)
        }
        reservedOutputs.formUnion(destination.paths)
        defer { reservedOutputs.subtract(destination.paths) }
        update(id) { $0.state = .converting(0) }
        let task = Task { [weak self] in
            do {
                var request = config
                #if os(macOS)
                let portable = android == nil && live == .stillOnly && config.usesPortableStyles3
                let access = try ModelDirectory.open(portable ? config.modelsDir : nil)
                defer { access?.stopAccessingSecurityScopedResource() }
                if let access { request.modelsDir = access.path }
                #endif
                let product = try await job.run(input: item.inputURL, sourceName: item.sourceName, config: request,
                                                motionMode: motion, confirmedMotion: android?.plan,
                                                confirmedMotionReplacement: android?.replaces == true ? destination.still : nil,
                                                appleLiveMovie: item.hasAppleLivePair ? item.appleLiveMovieURL : nil,
                                                sourceStyles: item.sourceStyles,
                                                sourcePortrait: item.sourcePortrait, plannedStill: destination.still) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        self?.update(id) {
                            // Monotonic: the core reports stage 0 between
                            // phases, and a bar that jumps back reads as a
                            // restart.
                            if case .converting(let previous) = $0.state { $0.state = .converting(max(previous, fraction)) }
                        }
                    }
                }
                self?.update(id) {
                    $0.state = .done(product)
                    $0.previousProduct = nil
                    $0.savedToPhotos = false
                }
                self?.discardPreview(id)
                if config.autoSaveToGallery && !inBatch { self?.autoSaveAfterConvert(id) }
            } catch let error as CocoaError where motion == .android && error.code == .fileWriteFileExists {
                self?.update(id) { $0.state = .failed(L("目标文件已存在。请重试并确认是否覆盖。")) }
            } catch is CancellationError {
                // The core stopped at its next tile; scratch is gone, nothing published.
                if let self {
                    let defaults = self.config
                    self.update(id) { $0.state = .ready; $0.applyPolicy(defaults) }
                }
            } catch let error as ConversionJobError {
                self?.update(id) { $0.state = .failed(Self.describe(error)) }
            } catch {
                self?.update(id) { $0.state = .failed(Self.readableError(error)) }
            }
        }
        conversionTasks[id] = task
        await task.value
        conversionTasks[id] = nil
    }

    /// Stops one running conversion (`xdremux_progress_cancel` in the core);
    /// the photo goes back to "ready".
    func cancel(_ id: PhotoItem.ID) {
        conversionTasks[id]?.cancel()
    }

    /// Batch over every ready, convertible item, at most
    /// `config.maxConcurrentJobs` at a time (the engine enforces the same
    /// bound on Rust calls).
    func convertAll() {
        guard convertAllTask == nil, conversionReview == nil, conversionTasks.isEmpty else { return }
        let batch = items.filter { $0.isConvertible && $0.state == .ready }
        guard !batch.isEmpty else { return }
        startBatch(batch)
    }

    private func startBatch(_ batch: [PhotoItem]) {
        let defaults = config
        let root = outputRoot
        convertAllTask = Task { [weak self] in
            guard let self else { return }
            defer { convertAllTask = nil }
            var review = ConversionReview(defaults: defaults, root: root)
            var protected = protectedPaths()
            var reserved = Set<String>()
            let fs = DefaultConversionFileSystem()
            for item in batch {
                guard !Task.isCancelled else { return }
                var request = item.effectiveConfig(defaults)
                if item.embeddedMode(request) == .android {
                    do {
                        let plan = try await androidPlan(for: item, config: request)
                        request.outputContainer = plan.container
                        let otherFiles = item.previousProduct == nil ? protected : protectedPaths(exceptEditing: item.id).union(reserved)
                        let target = OutputPlanner.queueDestination(forInput: item.sourceName, config: request,
                            root: root, live: .stillOnly, motion: .android, protected: otherFiles, exists: fs.entryExists)
                        reserved.formUnion(target.paths)
                        protected.formUnion(target.paths)
                        review.outputs[item.id] = .init(plan: plan, still: target.still,
                                                        replaces: fs.entryExists(target.still))
                    } catch is CancellationError {
                        return
                    } catch {
                        // The refusal is attached to this gallery and container.
                        // Changing the selection makes the photo eligible again.
                        continue
                    }
                }
                review.items.append(item)
            }
            guard !Task.isCancelled else { return }
            if review.requiresConfirmation {
                conversionReview = review
            } else {
                await execute(review)
            }
        }
    }

    func confirm(_ review: ConversionReview) {
        guard convertAllTask == nil, conversionReview?.id == review.id else { return }
        conversionReview = nil
        convertAllTask = Task { [weak self] in
            guard let self else { return }
            defer { convertAllTask = nil }
            await execute(review)
        }
    }

    private func execute(_ review: ConversionReview) async {
        let paths = Set(review.outputs.values.map { $0.still.standardizedFileURL.path.lowercased() })
        reservedOutputs.formUnion(paths)
        defer { reservedOutputs.subtract(paths) }
        let width = max(1, review.defaults.maxConcurrentJobs)
        await withTaskGroup(of: Void.self) { group in
            for (index, item) in review.items.enumerated() {
                if index >= width { await group.next() }
                if Task.isCancelled { break }
                let request = item.effectiveConfig(review.defaults)
                let output = review.outputs[item.id]
                group.addTask {
                    await self.convert(item, config: request, root: review.root, android: output, inBatch: true)
                }
            }
        }
        if review.defaults.autoSaveToGallery {
            await saveAllToPhotos(only: Set(review.items.map(\.id)))
        }
    }

    /// Stops the batch: no further photos start and every running one is cancelled.
    func cancelBatch() {
        convertAllTask?.cancel()
        for task in conversionTasks.values { task.cancel() }
    }

    func retry(_ id: PhotoItem.ID) async {
        if items.first(where: { $0.id == id })?.admission == nil {
            await inspect(id)
        } else {
            let defaults = config
            update(id) { $0.state = .ready; $0.applyPolicy(defaults) }
        }
        await convert(id)
    }

    /// Editing a new request leaves the published files intact.
    func reconvert(_ id: PhotoItem.ID) {
        guard !isSavingToPhotos(id), items.contains(where: { $0.id == id && $0.product != nil }) else { return }
        let defaults = config
        update(id) {
            $0.previousProduct = $0.product
            $0.state = .ready
            $0.applyPolicy(defaults)
        }
        Task { await preparePreview(id) }
    }

    func showPreviousProduct(_ id: PhotoItem.ID) {
        update(id) {
            guard !$0.state.isBusy, let product = $0.previousProduct else { return }
            $0.state = .done(product)
            $0.previousProduct = nil
        }
        discardPreview(id)
    }

    private func removeInputCopies(_ item: PhotoItem) {
        // An unreadable checkpoint input can still point at the original.
        for url in [item.inputURL, item.appleLiveMovieURL].compactMap({ $0 })
        where url.deletingLastPathComponent().standardizedFileURL.path == directories.inputs.standardizedFileURL.path {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func remove(_ id: PhotoItem.ID) {
        guard let item = items.first(where: { $0.id == id }), !item.state.isBusy else { return }
        discardPreview(id)
        inspectionCache.remove(id)
        items.removeAll { $0.id == id }
        removeInputCopies(item)
        if selectedID == id { selectedID = items.first?.id }
    }

    // MARK: - HDR preview before conversion

    private var previewTasks: [PhotoItem.ID: Task<Void, Never>] = [:]

    /// Renders the photo through the core (Apple mode, no styles) into the
    /// cache so the detail page can show the HDR result before the user
    /// converts. Idempotent; the detail page calls it on appear.
    func preparePreview(_ id: PhotoItem.ID) async {
        guard let item = items.first(where: { $0.id == id }),
              !item.plainSource, item.product == nil,
              item.previewState == .none, previewTasks[id] == nil else { return }
        let dir = directories.scratch.appendingPathComponent("previews", isDirectory: true)
        let output = dir.appendingPathComponent("\(id.uuidString).heic")
        update(id) { $0.previewState = .rendering }
        let engine = self.engine
        let input = item.inputURL
        let task = Task.detached(priority: .utility) { [weak self] in
            var ok = false
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let config = RustConvertConfig(oppoCompat: 0, oppoCameraTail: 0, strictTmap: 0,
                                               applePhotographicStyles: 0, applePortrait: 0)
                let report = try await engine.convert(input: input.path, output: output.path, config: config)
                ok = report.success && FileManager.default.fileExists(atPath: output.path)
            } catch {
                ok = false
            }
            let done = ok
            await MainActor.run { [weak self] in
                self?.update(id) {
                    $0.previewURL = done ? output : nil
                    $0.previewState = done ? .ready : .failed
                }
            }
        }
        previewTasks[id] = task
        await task.value
        previewTasks[id] = nil
    }

    /// Drops the cached preview once the real output exists or the photo
    /// leaves the library.
    private func discardPreview(_ id: PhotoItem.ID) {
        previewTasks[id]?.cancel()
        previewTasks[id] = nil
        guard let item = items.first(where: { $0.id == id }) else { return }
        if let url = item.previewURL { try? FileManager.default.removeItem(at: url) }
        update(id) { $0.previewURL = nil; $0.previewState = .none }
    }

    func clearFinished() {
        for item in items where item.product != nil {
            removeInputCopies(item)
        }
        items.removeAll { $0.product != nil }
        if let selectedID, !items.contains(where: { $0.id == selectedID }) {
            self.selectedID = items.first?.id
        }
    }

    /// Photos `clearAll` would take out: everything not being converted.
    var clearableCount: Int {
        items.filter { !$0.state.isBusy }.count
    }

    /// Empties the list (a photo being converted stays): imported copies
    /// and cached previews go, outputs stay where they were written.
    func clearAll() {
        for id in items.filter({ !$0.state.isBusy }).map(\.id) { remove(id) }
    }

    func setMotionMode(_ mode: MotionPhotoMode, for id: PhotoItem.ID) {
        let defaults = config
        update(id) {
            $0.motionMode = mode
            $0.androidMotionOverride = mode == .android ? $0.effectiveConfig(defaults).androidMotion : nil
            $0.applyPolicy(defaults)
        }
    }

    func setAndroidMotion(_ options: AndroidMotionOptions, for id: PhotoItem.ID) {
        let defaults = config
        update(id) {
            $0.motionMode = .android
            $0.androidMotionOverride = options
            $0.applyPolicy(defaults)
        }
    }

    func setAppleLiveMode(_ mode: AppleLivePhotoDefaultPolicy?, for id: PhotoItem.ID) {
        let defaults = config
        update(id) { $0.appleLivePolicy = mode; $0.applyPolicy(defaults) }
    }

    func setOptions(_ options: PhotoOptions?, for id: PhotoItem.ID) {
        let defaults = config
        update(id) {
            $0.options = options
            if options == nil {
                $0.appleLivePolicy = nil
                $0.motionMode = nil
                $0.androidMotionOverride = nil
            }
            $0.applyPolicy(defaults)
        }
    }

    func updateOptions(for id: PhotoItem.ID, _ mutate: (inout PhotoOptions) -> Void) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        var opts = effectiveOptions(for: item)
        mutate(&opts)
        setOptions(opts, for: id)
    }

    func markSavedToPhotos(_ id: PhotoItem.ID) {
        update(id) { $0.savedToPhotos = true }
    }

    // MARK: - Photos auto-save (iOS)

    /// Finished photos not yet in the library, in queue order.
    var unsavedProducts: [PhotoItem] {
        items.filter { $0.product != nil && !$0.savedToPhotos }
    }

    private var photosToSave: [PhotoItem] = []

    func isSavingToPhotos(_ id: PhotoItem.ID) -> Bool {
        photosToSave.contains { $0.id == id }
    }

    struct SaveProgress: Equatable { var done: Int; var total: Int }
    /// Set while `saveAllToPhotos` runs, so the toolbar can show how far a
    /// long save has got instead of sitting silent until the summary.
    private(set) var saveProgress: SaveProgress?

    /// Settings → 转换完成后自动存入照片. A batch saves once at the end
    /// (like Flutter); a photo converted on its own is saved right away.
    private func autoSaveAfterConvert(_ id: PhotoItem.ID) {
        #if os(iOS)
        Task { await saveAllToPhotos(only: [id]) }
        #endif
    }

    /// Saves every finished photo that is not in the library yet (Live
    /// Photo pairs as one asset). The first failure stops the pass and is
    /// reported once; the photos already saved keep their mark. Returns
    /// how many were saved this pass (always 0 on macOS).
    @discardableResult
    func saveAllToPhotos(only ids: Set<PhotoItem.ID>? = nil) async -> Int {
        var saved = 0
        #if os(iOS)
        // Another single conversion may finish during the permission
        // prompt or a long movie import. Append it to the running pass.
        let queued = Set(photosToSave.map(\.id))
        let pending = unsavedProducts.filter { (ids?.contains($0.id) ?? true) && !queued.contains($0.id) }
        photosToSave.append(contentsOf: pending)
        if saveProgress != nil {
            saveProgress?.total += pending.count
            return 0
        }
        saveProgress = SaveProgress(done: 0, total: photosToSave.count)
        defer { photosToSave.removeAll(); saveProgress = nil }
        var index = 0
        while index < photosToSave.count {
            let item = photosToSave[index]
            index += 1
            guard let product = item.product else { continue }
            do {
                try await PhotosLibrary.save(product)
                markSavedToPhotos(item.id)
                saved += 1
                saveProgress?.done = saved
            } catch {
                notice = L("已存入照片 \(saved) 张；\(item.sourceName) 未存入：\(PhotosLibrary.describe(error))")
                return saved
            }
        }
        #endif
        return saved
    }

    // MARK: - Helpers

    private func update(_ id: PhotoItem.ID, _ body: (inout PhotoItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        body(&items[index])
    }

    static func readableError(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    static func describe(_ error: ConversionJobError) -> String {
        #if os(macOS)
        if case .styles3Failed(let message?) = error, let hint = ModelDirectory.instructions(for: message) {
            return hint
        }
        #endif
        switch error {
        case .coreFailed(let message): return message ?? L("内核未给出原因")
        case .verificationFailed: return L("输出未通过结构校验，已丢弃")
        case .styles3Failed(let message): return L("摄影风格 3 后处理失败：\(message ?? "")")
        case .livePhotoFailed(let message): return message ?? L("Live Photo 合成失败")
        case .missingOutput: return L("内核报告成功但没有写出文件")
        case .samePath: return L("输出路径与输入相同")
        }
    }
}

/// Sandbox folders. Inputs and scratch are caches; outputs stay until the
/// user exports or clears them.
struct AppDirectories: Sendable {
    let inputs: URL
    let scratch: URL
    let outputs: URL
    /// Queue journal (`queue.json`), next to outputs so it survives cache purges.
    var journal: URL { outputs.deletingLastPathComponent().appendingPathComponent("queue.json") }
    /// Inspection snapshots + thumbnails (`InspectionCache`), a cache like scratch.
    var inspections: URL { scratch.deletingLastPathComponent().appendingPathComponent("inspections", isDirectory: true) }

    static var standard: AppDirectories {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("XDRemux", isDirectory: true)
        #if os(iOS)
        // Documents is visible in the Files app under "On My iPhone / XDRemux".
        let base = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #else
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("XDRemux", isDirectory: true)
        #endif
        return AppDirectories(
            inputs: caches.appendingPathComponent("inputs", isDirectory: true),
            scratch: caches.appendingPathComponent("scratch", isDirectory: true),
            outputs: base.appendingPathComponent("outputs", isDirectory: true))
    }

    func ensureExists() throws {
        for dir in [inputs, scratch, outputs] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
