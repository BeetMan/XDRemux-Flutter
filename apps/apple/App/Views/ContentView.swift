import SwiftUI
import UniformTypeIdentifiers
import XDRemuxModel

/// Root layout, chosen by horizontal size class rather than by platform:
/// regular width (Mac, iPad, unfolded phones) is sidebar list + detail;
/// compact width is a list that pushes the detail. Both share `LibraryModel`.
struct ContentView: View {
    @State private var model = LibraryModel()
    @State private var showSettings = false
    @State private var showFileImporter = false
    @State private var showPhotosPicker = false
    @State private var showRoundTrip = false
    @State private var showOrganize = false
    @State private var showTransfer = false
    @State private var confirmClearFinished = false
    @State private var confirmClearAll = false
    /// Regular width (iPad, unfolded phones): both columns up from the
    /// start. Left to its default the split view opens with the sidebar
    /// hidden on an unfolded phone, leaving a lone toolbar capsule.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// Window size: the width for the narrow-regular rule below, the
    /// shape for `hasSideRail`.
    @State private var windowSize: CGSize = .zero
    private var windowWidth: CGFloat { windowSize.width }
    /// Trailing safe-area inset, for `hasSideRail`.
    @State private var trailingInset: CGFloat = 0
    /// Below this width (an unfolded phone, a narrow iPad split) the sidebar
    /// and the two-column detail cannot both fit while leaving the photo a
    /// useful size, so opening a photo hides the sidebar; the toolbar's
    /// sidebar button brings the list back. Wider windows keep both.
    static let narrowRegularWidth: CGFloat = 1000
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    #endif

    static let importTypes: [UTType] = [.heic, .heif, .jpeg, .quickTimeMovie, UTType(filenameExtension: "pvt") ?? .package]

    /// The Photos picker exists on iOS only.
    private var photosImportAction: (() -> Void)? {
        #if os(iOS)
        { showPhotosPicker = true }
        #else
        nil
        #endif
    }

    private var isCompact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        Group {
            if isCompact {
                NavigationStack(path: $model.detailPath) {
                    Group {
                        if model.items.isEmpty {
                            EmptyLibraryView(onImport: { showFileImporter = true },
                                             onImportPhotos: photosImportAction)
                        } else {
                            PhotoListView(model: model, pushesDetail: true)
                        }
                    }
                    .navigationDestination(for: PhotoItem.ID.self) { id in
                        PhotoDetailView(model: model, itemID: id)
                    }
                    // Inside the stack: a toolbar attached outside a navigation
                    // context is dropped on iOS (macOS puts it in the window).
                    .toolbar { toolbarContent }
                }
            } else {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    PhotoListView(model: model, pushesDetail: false)
                        // Capped on iOS so an unfolded phone keeps room for
                        // the two-column detail; without a max the balanced
                        // style hands the sidebar half the screen.
                        .navigationSplitViewColumnWidth(min: Layout.sidebarMinWidth,
                                                        ideal: Layout.sidebarIdealWidth,
                                                        max: Layout.sidebarMaxWidth)
                        #if os(iOS)
                        .toolbar { toolbarContent }
                        #endif
                } detail: {
                    if let item = model.selectedItem {
                        PhotoDetailView(model: model, itemID: item.id)
                    } else {
                        EmptyLibraryView(onImport: { showFileImporter = true },
                                         onImportPhotos: photosImportAction)
                    }
                }
                // Side by side rather than detail-over-sidebar, so the list
                // stays in reach while a photo is open.
                .navigationSplitViewStyle(.balanced)
                #if os(iOS)
                .onChange(of: model.selectedID) { _, id in
                    if id != nil, windowWidth > 0, windowWidth < Self.narrowRegularWidth {
                        withAnimation { columnVisibility = .detailOnly }
                    }
                }
                .onChange(of: windowWidth) { old, new in
                    // Folding back to compact rebuilds as a stack; growing
                    // past the threshold (rotation, iPad resize) restores the list.
                    if new >= Self.narrowRegularWidth, old < Self.narrowRegularWidth {
                        columnVisibility = .all
                    }
                    // First measurement: the selection restored at launch
                    // happened before the width was known.
                    // Set on the next run loop turn: a change made during
                    // the split view's first layout pass is dropped.
                    if old == 0, new > 0, new < Self.narrowRegularWidth, model.selectedID != nil {
                        DispatchQueue.main.async { columnVisibility = .detailOnly }
                    }
                }
                #endif
                #if os(macOS)
                .dropDestination(for: URL.self) { urls, _ in
                    Task { await model.importFiles(urls) }
                    return true
                }
                #endif
            }
        }
        // Strings built in model code (status lines, summaries) are plain
        // `Text(String)`, which SwiftUI does not re-evaluate when only the
        // locale changes; rebuilding the tree on a language switch does.
        .id(model.config.language)
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { windowSize = geo.size; trailingInset = geo.safeAreaInsets.trailing }
                    .onChange(of: geo.size) { _, size in windowSize = size }
                    .onChange(of: geo.safeAreaInsets.trailing) { _, inset in trailingInset = inset }
            }
        }
        #if os(macOS)
        .toolbar { toolbarContent }
        // The sheets below are laid out for at least 900×800 (the viewer and
        // the round-trip flow are the tallest); a smaller window clips them
        // instead of shrinking them, so the window cannot go below this —
        // unless the display itself is shorter.
        .frame(minWidth: 960, minHeight: Layout.windowMinHeight)
        #else
        .photosImport(isPresented: $showPhotosPicker, model: model)
        #endif
        .sheet(isPresented: $showSettings) {
            SettingsView(model: model)
        }
        .sheet(item: $model.conversionReview) { review in
            ConversionReviewView(review: review, model: model)
        }
        .sheet(isPresented: $showRoundTrip) {
            RoundTripView(library: model)
        }
        .sheet(isPresented: $showOrganize) {
            OrganizeView()
        }
        .sheet(isPresented: $showTransfer) {
            TransferView(library: model)
        }
        .task {
            await model.handleLaunchArguments()
            if model.openRoundTripOnLaunch { showRoundTrip = true }
            await model.drainSharedInbox()
        }
        #if os(iOS)
        // Photos shared through the extension while the app was in the
        // background are picked up when it comes to the front.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.drainSharedInbox() } }
        }
        #endif
        // Finder "Open With", Dock drop, and iOS "Open in XDRemux" hand files here.
        .onOpenURL { url in
            Task { await model.importFiles([url]) }
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: Self.importTypes,
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                Task { await model.importFiles(urls) }
            }
        }
        .alert("出错了", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("好") { model.lastError = nil }
        } message: {
            Text(model.lastError ?? "")
        }
        .alert("提示", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("好") { model.notice = nil }
        } message: {
            Text(model.notice ?? "")
        }
        // Cancel is the default button: macOS paints a destructive default
        // red on red, and Return should not clear the list by accident.
        .alert("清除已完成？", isPresented: $confirmClearFinished) {
            Button("清除", role: .destructive) { model.clearFinished() }
            Button("取消", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(clearFinishedMessage)
        }
        #if os(iOS)
        .fullScreenCover(item: $model.photoViewer) { photoViewer($0) }
        #else
        .sheet(item: $model.photoViewer) { photoViewer($0) }
        #endif
        .alert("清除全部？", isPresented: $confirmClearAll) {
            Button("清除", role: .destructive) { model.clearAll() }
            Button("取消", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(clearAllMessage)
        }
        // In-app language: Text keys resolve against this locale; model
        // strings go through L() (see L10n.swift). Last in the chain so the
        // sheets and alerts above inherit it too.
        .environment(\.locale, model.config.language.localeIdentifier.map(Locale.init(identifier:)) ?? .autoupdatingCurrent)
    }

    /// Like Flutter's "清除已完成": the finished photos leave the list and
    /// their imported copies go; the outputs stay where they were written.
    private var clearFinishedMessage: String {
        var text = L("从列表移出 \(model.finishedCount) 张已转换的照片并删除导入的副本；输出文件保留。")
        #if os(iOS)
        let unsaved = model.unsavedProducts.count
        if unsaved > 0 { text += " " + L("其中 \(unsaved) 张尚未存入照片。") }
        #endif
        return text
    }

    /// Leaving the viewer lands on the photo it was showing, not the one it
    /// was opened from: the page underneath is switched, without animation,
    /// while the viewer still covers it.
    private func photoViewer(_ request: PhotoViewerRequest) -> some View {
        PhotoViewer(model: model, request: request) { shown in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { model.showDetail(shown) }
            model.photoViewer = nil
        }
    }

    /// Everything leaves the list, converted or not; same rule for files.
    private var clearAllMessage: String {
        var text = L("从列表移出全部 \(model.clearableCount) 张照片并删除导入的副本；已转换的输出文件保留。")
        #if os(iOS)
        let unsaved = model.unsavedProducts.count
        if unsaved > 0 { text += " " + L("其中 \(unsaved) 张尚未存入照片。") }
        #endif
        return text
    }

    /// HIG: a toolbar carries the few most-used actions and lets the system
    /// lay them out per device (a side rail on devices whose status area is
    /// on the right). Import (a menu on iOS) and LAN transfer are always
    /// out, the batch action is the one prominent item, and the rest go to
    /// `.secondaryAction`, which iOS folds into an overflow menu; where the
    /// toolbar is a side rail (`hasSideRail`) most of them come out too. On compact phones the batch action
    /// sits in the bottom bar where the thumb is.
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            #if os(macOS)
            // In a `.secondaryAction` group of their own these are laid out
            // between the title and the trailing items, and the sidebar
            // animating open re-spaces them on the way; in the trailing
            // group they stay where they are.
            clearFinishedButton
            clearAllButton
            #endif
            #if os(iOS)
            Menu {
                Button {
                    showPhotosPicker = true
                } label: {
                    Label("从照片导入", systemImage: "photo.on.rectangle")
                }
                Button {
                    showFileImporter = true
                } label: {
                    Label("从文件导入", systemImage: "folder")
                }
            } label: {
                Label("导入", systemImage: "plus")
            }
            #else
            Button {
                showFileImporter = true
            } label: {
                Label("导入", systemImage: "plus")
            }
            .help("导入")
            #endif
            // Next to import on every device: photos coming in, going out.
            transferButton
            if hasSideRail {
                saveAllMenuButton
                clearMenu
                settingsButton
            }
            #if os(macOS)
            roundTripButton
            organizeButton
            settingsButton
            #endif
        }
        #if os(iOS)
        ToolbarItemGroup(placement: batchPlacement) {
            // With nothing left to convert the bar belongs to saving; with
            // both pending they sit side by side.
            if model.isConverting || model.convertibleCount > 0
                || (model.unsavedProducts.isEmpty && model.saveProgress == nil) {
                batchActionButton
            }
            if let progress = model.saveProgress {
                saveProgressView(progress)
            } else if !model.isConverting, !model.unsavedProducts.isEmpty {
                saveAllButton(prominent: model.convertibleCount == 0)
            }
        }
        #else
        ToolbarItem(placement: batchPlacement) {
            batchActionButton
        }
        #endif
        #if os(iOS)
        ToolbarItemGroup(placement: .secondaryAction) {
            if !hasSideRail {
                saveAllMenuButton
                clearFinishedButton
                clearAllButton
            }
            roundTripButton
            organizeButton
            if !hasSideRail {
                settingsButton
            }
        }
        #endif
    }

    private var roundTripButton: some View {
        Button {
            showRoundTrip = true
        } label: {
            Label("一帧影像，动用两台手机", systemImage: "arrow.triangle.2.circlepath.camera")
        }
        .help("一帧影像，动用两台手机")
    }

    private var organizeButton: some View {
        Button {
            showOrganize = true
        } label: {
            Label("批量整理", systemImage: "folder.badge.gearshape")
        }
        .help("批量整理")
    }

    /// A phone held upright whose status area is on the trailing side (a
    /// folded iPhone Duo: 84 pt of trailing safe area, none on an ordinary
    /// phone in portrait). The system lays the toolbar out as a rail there,
    /// with room for more than two icons, so saving, clearing and settings
    /// come out of the overflow menu. An ordinary phone's top bar has no
    /// such room.
    private var hasSideRail: Bool {
        #if os(iOS)
        isCompact && trailingInset >= 60 && windowSize.height > windowSize.width
        #else
        false
        #endif
    }

    private var transferButton: some View {
        Button {
            showTransfer = true
        } label: {
            Label("局域网传输", systemImage: "wifi")
        }
        .help("局域网传输")
    }

    /// iOS only; macOS writes outputs to a folder and has nothing to save.
    @ViewBuilder
    private var saveAllMenuButton: some View {
        #if os(iOS)
        let allSaved = model.finishedCount > 0 && model.unsavedProducts.isEmpty
        Button {
            Task {
                let saved = await model.saveAllToPhotos()
                if saved > 0, model.notice == nil { model.notice = L("已存入照片 \(saved) 张") }
            }
        } label: {
            Label(allSaved ? "已全部存入照片" : "全部存入照片",
                  systemImage: allSaved ? "checkmark" : "photo.badge.arrow.down")
        }
        .disabled(model.unsavedProducts.isEmpty || model.saveProgress != nil)
        #endif
    }

    /// One bin on the side rail: two bare icons for "clear finished" and
    /// "clear all" cannot be told apart, the menu names them.
    private var clearMenu: some View {
        Menu {
            clearFinishedButton
            clearAllButton
        } label: {
            Label("清除", systemImage: "trash")
        }
        .disabled(model.clearableCount == 0)
    }

    private var clearFinishedButton: some View {
        Button(role: .destructive) {
            confirmClearFinished = true
        } label: {
            Label("清除已完成", systemImage: "checklist")
        }
        .disabled(model.finishedCount == 0)
        .help("清除已完成")
    }

    private var clearAllButton: some View {
        Button(role: .destructive) {
            confirmClearAll = true
        } label: {
            Label("清除全部", systemImage: "trash")
        }
        .disabled(model.clearableCount == 0)
        .help("清除全部")
    }

    private var settingsButton: some View {
        Button {
            showSettings = true
        } label: {
            Label("设置", systemImage: "slider.horizontal.3")
        }
        .help("设置")
    }

    /// iOS: the bottom bar of the list column, where the thumb is on a
    /// phone and where a text button keeps its name and count on an iPad
    /// or unfolded phone (a `.primaryAction` Label collapses to an icon
    /// there). macOS: the window toolbar.
    private var batchPlacement: ToolbarItemPlacement {
        #if os(iOS)
        .bottomBar
        #else
        .primaryAction
        #endif
    }

    /// Text-only on iOS (see `batchPlacement`); icon + text on macOS.
    private var batchIsTextOnly: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    #if os(iOS)
    /// Bottom-bar twin of the overflow menu's 全部存入照片, shown while
    /// finished photos are waiting; text-only for the same reason as the
    /// batch button.
    @ViewBuilder
    private func saveAllButton(prominent: Bool) -> some View {
        let button = Button {
            Task {
                let saved = await model.saveAllToPhotos()
                if saved > 0, model.notice == nil { model.notice = L("已存入照片 \(saved) 张") }
            }
        } label: {
            Text("全部存入照片（\(model.unsavedProducts.count)）").fontWeight(.semibold).padding(.horizontal, 8)
        }
        if prominent {
            button.buttonStyle(.borderedProminent)
        } else {
            button
        }
    }
    #endif

    #if os(iOS)
    /// Takes the save button's place while a save runs (the manual button
    /// or the automatic save after a batch): a bar and "done/total".
    private func saveProgressView(_ progress: LibraryModel.SaveProgress) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                .frame(width: 64)
            Text("正在存入照片 \(progress.done)/\(progress.total)")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
        }
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
    }
    #endif

    /// The one prominent toolbar item: start the batch, or stop it.
    @ViewBuilder
    private var batchActionButton: some View {
        if model.isConverting {
            Button(role: .destructive) {
                model.cancelBatch()
            } label: {
                if batchIsTextOnly {
                    Text("停止转换").fontWeight(.semibold).padding(.horizontal, 8)
                } else {
                    Label("停止转换", systemImage: "stop.fill")
                }
            }
            .help("停止转换")
        } else {
            Button {
                model.convertAll()
            } label: {
                let title: LocalizedStringKey = model.convertibleCount > 0 ? "全部转换（\(model.convertibleCount)）" : "全部转换"
                if batchIsTextOnly {
                    // The bottom bar renders a Label as its icon alone; a
                    // text-only button keeps the name and the count.
                    Text(title).fontWeight(.semibold).padding(.horizontal, 8)
                } else {
                    Label(title, systemImage: "play.fill")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.convertibleCount == 0)
            .help("全部转换")
        }
    }
}

struct EmptyLibraryView: View {
    let onImport: () -> Void
    /// iOS only: photos usually live in the library, so that is the
    /// prominent action and Files the secondary one. macOS has no library
    /// source and keeps the single Files button.
    var onImportPhotos: (() -> Void)? = nil

    var body: some View {
        ContentUnavailableView {
            Label("转换 HDR 照片", systemImage: "sparkles")
        } description: {
            Text("导入 HEIC、JPEG 或 Apple 实况照片，选择 HEIC 或 ISO HDR JPEG 输出。")
        } actions: {
            if let onImportPhotos {
                VStack(spacing: 12) {
                    Button(action: onImportPhotos) {
                        Label("从照片导入", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(.borderedProminent)
                    Button(action: onImport) {
                        Label("从文件导入", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.large)
            } else {
                Button("从文件导入", action: onImport)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

/// The library list: one row per imported photo.
struct PhotoListView: View {
    @Bindable var model: LibraryModel
    /// `true` inside a `NavigationStack` (rows push the detail); `false`
    /// as the sidebar of a split view (rows select).
    var pushesDetail: Bool

    var body: some View {
        Group {
            if pushesDetail {
                List {
                    ForEach(model.items) { item in
                        NavigationLink(value: item.id) {
                            PhotoRow(item: item, config: model.effectiveConfig(for: item))
                        }
                        .contextMenu { rowMenu(item) }
                        .swipeActions {
                            Button(role: .destructive) { model.remove(item.id) } label: { Label("移出", systemImage: "trash") }
                                .disabled(item.state.isBusy)
                        }
                    }
                }
            } else {
                List(selection: $model.selectedID) {
                    ForEach(model.items) { item in
                        PhotoRow(item: item, config: model.effectiveConfig(for: item)).tag(item.id)
                            .contextMenu { rowMenu(item) }
                    }
                }
            }
        }
        .navigationTitle("XDRemux")
        #if os(macOS)
        .navigationSubtitle("Rust 内核 \(model.coreVersion)")
        #else
        // Large in both layouts: as a sidebar column the inline title was
        // crowded out by the toolbar and the column had no name at all
        // (`inlineLarge` loses it the same way).
        .navigationBarTitleDisplayMode(.large)
        #endif
    }

    @ViewBuilder
    private func rowMenu(_ item: PhotoItem) -> some View {
        if item.isConvertible, item.state == .ready, !model.isBatchRunning {
            Button("转换这张") { Task { await model.convert(item.id) } }
        }
        if case .converting = item.state {
            Button("取消转换") { model.cancel(item.id) }
        }
        if case .failed = item.state {
            Button("重试") { Task { await model.retry(item.id) } }
        }
        if item.product != nil {
            Button("重新转换") { model.reconvert(item.id) }
        }
        Button("移出", role: .destructive) { model.remove(item.id) }
            .disabled(item.state.isBusy)
    }
}

struct PhotoRow: View {
    let item: PhotoItem
    let config: ConversionConfig

    private var target: String? {
        if let product = item.product {
            if let motion = product.outcome.androidMotion { return motion.title }
            if product.outcome.styles3Inference == "portable" { return "Portable" }
        } else if item.isConvertible {
            if item.embeddedMode(config) == .android {
                let option = config.androidMotion
                return option.format == .source ? option.target.title : "\(option.target.title) · \(option.format.rawValue.uppercased())"
            }
            #if os(macOS)
            if config.inferenceBackend == "portable", config.applePhotographicStyles3,
               config.outputTarget == .appleHeic, !item.hasAppleLivePair || config.effectiveAppleLivePhotoMode == .stillOnly {
                return "Portable"
            }
            #endif
        }
        return nil
    }

    private var status: String {
        if let target { return "\(item.statusText) · \(target)" }
        return item.statusText
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            ThumbnailView(image: item.thumbnail)
            // Three lines at body / caption / caption; the spacing keeps
            // them readable as separate lines without outgrowing the thumb.
            VStack(alignment: .leading, spacing: 4) {
                // Middle truncation keeps the distinguishing tail of
                // IMG2026…1729.heic visible in a narrow sidebar.
                Text(item.sourceName).lineLimit(1).truncationMode(.middle).font(.body)
                Text(item.summaryText.isEmpty ? " " : item.summaryText)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                statusLine
                    .frame(minHeight: 16, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusLine: some View {
        switch item.state {
        case .converting(let p):
            ProgressView(value: p).progressViewStyle(.linear)
        // An HStack rather than Label: inside the row a Label's icon takes
        // the list's icon alignment and floats away from the text.
        case .done:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                Text(status).lineLimit(1)
            }
            .font(.caption).foregroundStyle(.green)
        case .failed:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(item.statusText).lineLimit(1)
            }
            .font(.caption).foregroundStyle(.red)
        default:
            Text(status).font(.caption).foregroundStyle(item.isConvertible ? Color.secondary : Color.orange)
                .lineLimit(item.isConvertible ? 1 : nil)
        }
    }
}

struct ThumbnailView: View {
    let image: CGImage?
    static let side: CGFloat = 60

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        // The clip comes after the square: `scaledToFill` lets a photo that
        // is not square draw past the 60×60 bounds, and clipping the image
        // itself would leave the corners it rounds outside the visible square.
        .frame(width: Self.side, height: Self.side)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
