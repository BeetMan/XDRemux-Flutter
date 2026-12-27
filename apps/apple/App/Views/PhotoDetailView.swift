import SwiftUI
import XDRemuxKit
import XDRemuxModel

/// Detail-first flow (plan §8.3): the preview, the options that apply to
/// this photo with one "convert" button (or the HDR result and export), and
/// the source metadata in separate cards.
struct PhotoDetailView: View {
    @Bindable var model: LibraryModel
    let itemID: PhotoItem.ID
    @State private var showInfo = true
    /// The arrangement the page has settled on; `nil` until the first
    /// measurement. See `settledArrangement`.
    @State private var settledTwoColumn: Bool?
    @State private var settleTask: Task<Void, Never>?

    private var item: PhotoItem? { model.items.first { $0.id == itemID } }

    /// Below this width the page stacks; at or above it the photo takes
    /// the left and the controls the right. An unfolded Duo with the list
    /// open (~670pt) stacks: split there, the photo got ~340pt. With the
    /// list hidden (~950pt), on an iPad in landscape and on the Mac it splits.
    static let twoColumnMinWidth: CGFloat = 800

    /// The list column animating open or closed sweeps the detail width
    /// across `twoColumnMinWidth`, and a window being dragged does the same
    /// more slowly. Following the swept value rebuilds the whole page in
    /// the other arrangement half way through, which reads as a flash, so
    /// the arrangement only follows a width that has stopped changing.
    private func settledArrangement(_ twoColumn: Bool) {
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            settledTwoColumn = twoColumn
        }
    }

    var body: some View {
        if let item {
            GeometryReader { geo in
                let twoColumn = geo.size.width >= Self.twoColumnMinWidth
                Group {
                    if settledTwoColumn ?? twoColumn {
                        HStack(alignment: .top, spacing: Layout.columnSpacing) {
                            PreviewCard(item: item, fillsHeight: true, onOpenViewer: { model.photoViewer = $0 })
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            ScrollView {
                                VStack(alignment: .leading, spacing: 20) { sections(item) }
                            }
                            .frame(width: Layout.controlsColumnWidth)
                            // Label-over-value rows: two columns of text do not
                            // fit a 300pt column without wrapping every value.
                            .environment(\.infoRowsStacked, true)
                        }
                        .padding(Layout.pagePadding)
                    } else {
                        // The column and the photo are sized from the same
                        // width, or the photo would be laid out wider than
                        // the column that holds it.
                        let columnWidth = max(1, min(geo.size.width - Layout.pagePadding * 2,
                                                    Layout.stackedColumnWidth))
                        ScrollView {
                            VStack(alignment: .leading, spacing: 20) {
                                PreviewCard(item: item,
                                            stackedSpace: CGSize(width: columnWidth, height: geo.size.height),
                                            onOpenViewer: { model.photoViewer = $0 })
                                sections(item)
                            }
                            .frame(width: columnWidth, alignment: .leading)
                            .padding(Layout.pagePadding)
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
                .onChange(of: twoColumn) { _, newValue in settledArrangement(newValue) }
            }
            .navigationTitle(item.sourceName)
            #if os(iOS)
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            #endif
            // HDR before converting: the core renders the same output into
            // the cache (sub-second for a typical photo on an M-series Mac).
            .task(id: item.id) { await model.preparePreview(item.id) }
        } else {
            ContentUnavailableView("照片已移出", systemImage: "photo")
        }
    }

    // MARK: Sections

    /// Everything but the preview: status, then the options (the body of
    /// the page) or the result, then the metadata.
    @ViewBuilder
    private func sections(_ item: PhotoItem) -> some View {
        Group {
            statusSection(item)
            if item.canConfigureOptions, item.product == nil {
                if item.isMotionPhoto && !item.hasAppleLivePair {
                    motionSection(item).disabled(item.state.isBusy || model.isBatchRunning)
                }
                optionsSection(item).disabled(item.state.isBusy || model.isBatchRunning)
            }
            if let product = item.product {
                ResultSection(model: model, item: item, product: product)
            }
            infoSection(item)
            ForEach(item.details?.privateVendorBlocks ?? []) { block in
                PrivateVendorPanel(block: block)
            }
        }
        .groupBoxStyle(PanelGroupBoxStyle())
    }

    @ViewBuilder
    private func statusSection(_ item: PhotoItem) -> some View {
        switch item.state {
        case .converting(let p):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: p)
                HStack {
                    Text(item.statusText).font(.caption).foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                    Spacer()
                    Button("取消") { model.cancel(item.id) }.controlSize(.small)
                }
            }
        case .failed(let message):
            PanelCard(horizontalPadding: Layout.detailHorizontalPadding) {
                HStack {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Spacer()
                    Button("重试") { Task { await model.retry(item.id) } }
                }
            }
        case .ready:
            if !item.canConfigureOptions, let reason = item.policyReason {
                PanelCard(horizontalPadding: Layout.detailHorizontalPadding) { policyNote(reason) }
            }
        default:
            EmptyView()
        }
    }

    private func policyNote(_ reason: String) -> some View {
        Label(L(String.LocalizationValue(reason)), systemImage: "info.circle")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func infoSection(_ item: PhotoItem) -> some View {
        GroupBox {
            DisclosureGroup(isExpanded: $showInfo) {
                infoGrid(item).padding(.top, 8)
            } label: {
                Text("照片详情")
            }
            // A section header, not a link: keep the accent off the label.
            .tint(.primary)
        }
    }

    private func hdrTitle(_ kind: String?) -> String {
        switch kind {
        case "iso": return "ISO HDR (ISO 21496-1)"
        case "apple": return "Apple HDR Gain Map"
        case "uhdr-jpeg": return "Ultra HDR JPEG"
        case "lhdr": return "ProXDR (LHDR)"
        case "uhdr": return "ProXDR (UHDR)"
        case "unknown": return L("HDR 解析失败")
        case nil: return L("无 (SDR)")
        default: return L("未知 HDR 格式")
        }
    }

    private func classificationTitle(_ status: String?) -> String? {
        switch status {
        case "categorized": return L("已分类")
        case "missing-user-comment": return L("缺少拍摄模式信息")
        case "malformed-user-comment": return L("拍摄模式信息格式错误")
        case "unknown-flags": return L("未知拍摄模式")
        case "unreadable-image": return L("无法读取")
        default: return nil
        }
    }

    private func infoGrid(_ item: PhotoItem) -> some View {
            InfoGrid {
                InfoRow("设备机型", deviceName(item))
                InfoRow("图像分辨率", item.details?.dimensionsText)
                InfoRow("拍摄时间", item.details?.dateTime)
                InfoRow("镜头光圈", item.details?.fNumber)
                InfoRow("快门速度", item.details?.exposureTime)
                InfoRow("感光度 (ISO)", item.details?.iso)
                InfoRow("焦距", item.details?.focalLength)
                InfoRow("等效焦距", item.details?.focalLength35mm)
                InfoRow("曝光补偿", item.details?.exposureBias)
                InfoRow("HDR 格式", item.details?.success == false ? L("无法读取") : hdrTitle(item.hdrKind))
                InfoRow("解析原因", item.details?.hdrParseError)
                InfoRow("拍摄模式", captureModeName(item.classification?.modeKey))
                InfoRow("分类状态", classificationTitle(item.classification?.status))
                InfoRow("EDR 亮度倍率", item.details?.edrScale.map { String(format: "%.2f×", $0) })
                InfoRow("最大增益 (GainMap Max)", item.details?.gainMapMax.map { String(format: "%+.2f EV", $0) })
                if item.hasAppleLivePair { InfoRow("Apple 实况", L("已包含")) }
                if let error = item.appleLivePairError { InfoRow("Apple 实况", error) }
                if item.sourceStyles > 0 { InfoRow("摄影风格数据", item.sourceStyles == 3 ? L("摄影风格 3") : L("摄影风格 2")) }
                if let m = item.motionPhoto {
                    InfoRow("动态照片", [m.sourceKind, m.durationText,
                                       m.videoWidth.flatMap { w in m.videoHeight.map { "\(w) × \($0)" } },
                                       m.isDualStream ? L("双码流") : nil,
                                       m.hasAudio == true ? L("有声音") : nil].compactMap { $0 }.joined(separator: " · "))
                }
            }
    }

    /// The core's mode keys, named as the Flutter app and the organizer's
    /// folders name them.
    private func captureModeName(_ key: String?) -> String? {
        switch key {
        case nil: return nil
        case "master": return L("大师模式")
        case "ricoh-gr": return "RICOH GR"
        case "professional": return L("专业模式")
        case "portrait": return L("人像")
        case "night": return L("夜景")
        case "panorama": return L("全景")
        case "time-lapse": return L("延时摄影")
        case "ultra-high-resolution": return L("超清")
        case "id-photo": return L("证件照")
        case "sticker": return L("贴纸")
        case "enhanced-text": return L("超级文本")
        case "group-photo": return L("合影")
        case "double-exposure": return L("双重曝光")
        case "beauty": return L("美颜")
        case "normal": return L("普通拍照")
        case let other?: return other
        }
    }

    /// "OPPO Find X8 Ultra", not "OPPO OPPO Find X8 Ultra": OPPO's model
    /// tag already carries the make.
    private func deviceName(_ item: PhotoItem) -> String? {
        let make = item.details?.make?.trimmingCharacters(in: .whitespaces) ?? ""
        let model = item.details?.model?.trimmingCharacters(in: .whitespaces) ?? ""
        if model.isEmpty { return make.isEmpty ? nil : make }
        if make.isEmpty || model.lowercased().hasPrefix(make.lowercased()) { return model }
        return "\(make) \(model)"
    }

    private func motionSection(_ item: PhotoItem) -> some View {
        let config = model.effectiveConfig(for: item)
        let mode = config.effectiveMotionMode(item.motionMode)
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                MotionModePicker(mode: Binding(get: { mode }, set: { model.setMotionMode($0, for: item.id) }),
                                 allowsPair: config.outputContainer == .heic)
                Text(motionHint(mode))
                    .font(.caption).foregroundStyle(.secondary)
            }
        } label: {
            Text("动态照片处理")
        }
    }

    private func motionHint(_ mode: MotionPhotoMode) -> LocalizedStringKey {
        switch mode {
        case .livePhotoPair: return "转换后的静帧与原视频配对为 Apple Live Photo（HEIC + MOV 需一起导入 Apple 照片）。"
        case .still: return "只转换静帧，忽略附带的视频。"
        case .android: return "主视频和静帧保存在同一个文件中，保留原有封面时间。"
        case .stillAndVideo: return "转换静帧，并把视频流另存为 MP4 放在输出旁边。"
        }
    }

    private func stylesHint(_ options: PhotoOptions) -> LocalizedStringKey {
        options.applePhotographicStyles3
            ? "包含摄影风格 2，还可调整质感（如柔肤、光晕、胶片）和颗粒。需要 iOS 27 或更高版本。"
            : "可在 Apple“照片”中调整色调、颜色和强度。"
    }

    private func optionBinding<Value>(_ item: PhotoItem, _ keyPath: WritableKeyPath<PhotoOptions, Value>) -> Binding<Value> {
        Binding(
            get: { model.effectiveOptions(for: item)[keyPath: keyPath] },
            set: { newValue in model.updateOptions(for: item.id) { $0[keyPath: keyPath] = newValue } }
        )
    }

    private func optionsSection(_ item: PhotoItem) -> some View {
        let options = model.effectiveOptions(for: item)
        let settings = model.effectiveConfig(for: item)
        let live = item.hasAppleLivePair ? settings.effectiveAppleLivePhotoMode : .stillOnly
        let android = item.embeddedMode(settings) == .android
        let showsAppleOptions = !android && (live == .appleLivePhoto || (live == .stillOnly && options.outputTarget == .appleHeic))
        let showsQuality = android ? item.androidPlan?.request == settings.androidMotion && item.androidPlan?.lossy == true
            : live == .googleJpeg || (live == .stillOnly && options.outputTarget == .hdrJpeg)
        let portraitBlocked = showsAppleOptions && options.applePortrait && item.state == .ready
            && item.policyReason != nil && item.policyReason == item.admission?.portrait
            && item.policyReason != item.admission?.apple
        return GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                if android {
                    GalleryPicker(options: Binding(get: { settings.androidMotion },
                        set: { model.setAndroidMotion($0, for: item.id) }))
                    MotionPlanView(model: model, item: item, config: settings)
                        .id(item.id)
                } else {
                    LabeledContent("输出目标") {
                        Picker("输出目标", selection: optionBinding(item, \.outputTarget)) {
                            ForEach(OutputTarget.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                }
                if item.hasAppleLivePair {
                    LabeledContent("Apple 实况") {
                        Picker("Apple 实况", selection: Binding(get: { settings.appleLivePhotoDefaultPolicy }, set: { model.setAppleLiveMode($0, for: item.id) })) {
                            Text("自动（跟随输出目标）").tag(AppleLivePhotoDefaultPolicy.auto)
                            ForEach(AppleLivePhotoMode.allCases, id: \.self) { mode in
                                if let policy = AppleLivePhotoDefaultPolicy(rawValue: mode.rawValue) {
                                    Text(mode.title).tag(policy)
                                }
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                }
                if showsQuality {
                    JPEGQualityControl(quality: Binding(get: { settings.jpegQuality }, set: { value in
                        model.updateOptions(for: item.id) { $0.jpegQuality = value }
                    }), motion: android)
                }
                if showsAppleOptions {
                    if XDRemuxEngine.hevcEncoders.contains("x265") || XDRemuxEngine.hevcEncoders.contains("ffmpeg") {
                        Toggle("新建三通道增益图时使用 4:4:4", isOn: Binding(get: { settings.gainMap444 }, set: { value in
                            model.updateOptions(for: item.id) { $0.gainMap444 = value }
                        }))
                    }
                    Toggle("摄影风格 2", isOn: optionBinding(item, \.applePhotographicStyles))
                        .disabled(options.applePhotographicStyles3)
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("摄影风格 3", isOn: optionBinding(item, \.applePhotographicStyles3))
                            Text(stylesHint(options))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        #if os(macOS)
                        if options.applePhotographicStyles3 {
                            Styles3Controls(backend: optionBinding(item, \.inferenceBackend),
                                            directory: optionBinding(item, \.modelsDir),
                                            profile: optionBinding(item, \.modelProfile))
                                .id(item.id)
                        }
                        #endif
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("人像模式", isOn: optionBinding(item, \.applePortrait))
                            if portraitBlocked, let reason = item.policyReason {
                                policyNote(reason)
                            } else {
                                Text("保留原片的景深数据，可在 Apple“照片”中调整背景虚化强度。需要带景深数据的人像原图。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if item.state == .ready, !portraitBlocked, let reason = item.policyReason {
                    policyNote(reason)
                }

                Button {
                    Task { await model.convert(item.id) }
                } label: {
                    Label("转换这张", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(Layout.primaryControlSize)
                .disabled(item.state.isBusy || !item.isConvertible)
                if let previous = item.previousProduct {
                    Button {
                        model.showPreviousProduct(item.id)
                    } label: {
                        Label("查看上次成品", systemImage: "clock.arrow.circlepath")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .help(previous.allFiles[0].lastPathComponent)
                }
            }
        } label: {
            HStack {
                Text("转换选项")
                Spacer()
                if item.options != nil || item.appleLivePolicy != nil || item.motionMode != nil || item.androidMotionOverride != nil {
                    Button("恢复默认") {
                        model.setOptions(nil, for: item.id)
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .disabled(item.state.isBusy)
                }
            }
        }
    }
}

/// Shows, in order of preference: the converted output, the HDR preview the
/// core rendered for a ProXDR source, or the imported file itself. A source
/// that is not ProXDR never gets a core preview, so its own file is the
/// picture: decoded in full, in HDR when it carries a gain map (a photo that
/// is already ISO HDR). A ProXDR source shows a reduced SDR decode of its
/// file while the preview renders. With HDR on screen, pressing and holding
/// anywhere on the photo shows the SDR base image instead (what a viewer
/// without HDR support would display), as the HarmonyOS app does; releasing
/// restores HDR.
struct PreviewCard: View {
    let item: PhotoItem
    /// Two-column layout: the card fills the column instead of following
    /// the photo's shape.
    var fillsHeight = false
    /// Stacked layout: the content width and the visible page height, from
    /// which the card takes the photo's shape (`stackedLayout`).
    var stackedSpace: CGSize?
    /// Opens the full-screen viewer on this photo (presented by the root).
    var onOpenViewer: (PhotoViewerRequest) -> Void = { _ in }
    /// The converted output, or the pre-conversion HDR preview the model
    /// rendered through the same core (`LibraryModel.preparePreview`).
    private var displayURL: URL { item.product?.outputURL ?? item.previewURL ?? item.inputURL }
    private enum Showing { case output, preview, source }
    private var showing: Showing {
        item.product != nil ? .output : item.previewURL != nil ? .preview : .source
    }
    /// The source is only a stand-in until the core's preview arrives (or
    /// until inspection says what it is): a reduced SDR decode is enough,
    /// and a full decode next to the preview render would cost memory.
    private var sourceIsPlaceholder: Bool {
        showing == .source && (!item.plainSource || item.state == .inspecting)
    }
    /// Whether what is on screen has HDR to show and to compare against.
    private var hasHDR: Bool { showing == .preview || fileHasHDR }
    private var badgeText: LocalizedStringKey {
        switch showing {
        case .output: return hasHDR ? "HDR 输出" : "SDR 输出"
        case .preview: return "HDR 预览"
        case .source: return fileHasHDR ? "原图（HDR）" : sourceIsPlaceholder ? "原图预览" : "原图"
        }
    }
    private struct LoadKey: Equatable { var url: URL; var placeholder: Bool }
    #if os(iOS)
    // `UIImageReader` with `prefersHighDynamicRange` is the supported HDR
    // path on iOS; a CGImage decoded with `kCGImageSourceDecodeToHDR`
    // renders black in `Image(decorative:)` there (seen on iOS 27 simulator).
    typealias PreviewImage = UIImage
    #else
    typealias PreviewImage = CGImage
    #endif
    @State private var hdrImage: PreviewImage?
    @State private var sdrImage: PreviewImage?
    @State private var comparingSDR = false
    @State private var holdTimer: Task<Void, Never>?
    @State private var fileHasHDR = false
    /// When the current (or last) touch on the photo went down: a touch
    /// that stayed longer than `tapLimit` was a hold, not a tap.
    @State private var pressStart: Date?
    private static let tapLimit: TimeInterval = 0.3
    /// Which photo the image on screen belongs to; a decode that fails for
    /// another photo must not leave the previous one up.
    @State private var loadedItem: PhotoItem.ID?

    /// Stacked layout sizes. The photo keeps its aspect ratio at the full
    /// content width, up to 70% of the visible height (never under 320pt, so
    /// a short landscape phone still shows a usable photo). The card hugs the
    /// photo; the background only shows around a panorama shorter than 120pt
    /// or a strip narrower than 160pt.
    static func stackedLayout(aspect: CGFloat, space: CGSize) -> (card: CGSize, photo: CGSize) {
        let width = max(space.width, 1)
        let maxHeight = max(320, space.height * 0.7)
        let aspect = aspect.isFinite && aspect > 0 ? aspect : 4.0 / 3.0
        let photoHeight = min(width / aspect, maxHeight)
        let photo = CGSize(width: min(photoHeight * aspect, width), height: photoHeight)
        let card = CGSize(width: max(photo.width, min(160, width)), height: max(photo.height, 120))
        return (card, photo)
    }

    /// Width over height of what is (or will be) on screen: the decoded
    /// preview, else the thumbnail, else 4:3 so the page does not jump far.
    private var aspect: CGFloat {
        #if os(iOS)
        if let size = hdrImage?.size, size.height > 0 { return size.width / size.height }
        #else
        if let image = hdrImage, image.height > 0 { return CGFloat(image.width) / CGFloat(image.height) }
        #endif
        if let thumb = item.thumbnail, thumb.height > 0 { return CGFloat(thumb.width) / CGFloat(thumb.height) }
        return 4.0 / 3.0
    }

    /// In a scrolling page a touch has to rest briefly before it counts as a
    /// hold, or every scroll that starts on the photo would flash SDR; where
    /// the photo does not scroll (two columns) the switch is immediate.
    private var holdDelay: Duration { fillsHeight ? .zero : .milliseconds(150) }

    /// `pressing` comes from a long press that never completes, so it stays
    /// true until the finger lifts, moves 10pt, or the scroll view takes the
    /// touch. A drag gesture here (even a simultaneous one) stops the page
    /// from scrolling when the swipe starts on the photo.
    private func pressingChanged(_ pressing: Bool) {
        holdTimer?.cancel()
        holdTimer = nil
        if pressing { pressStart = .now }
        guard pressing, hasHDR, sdrImage != nil else {
            comparingSDR = false
            return
        }
        if holdDelay == .zero {
            comparingSDR = true
        } else {
            holdTimer = Task {
                try? await Task.sleep(for: holdDelay)
                if !Task.isCancelled { comparingSDR = true }
            }
        }
    }

    /// A tap opens the full-screen viewer; lifting the finger after a hold
    /// (the SDR comparison) must not. The two are told apart by how long
    /// the touch lasted, which also covers the two-column layout, where
    /// the comparison starts the moment the finger lands.
    private func tapped() {
        if let pressStart, Date.now.timeIntervalSince(pressStart) > Self.tapLimit { return }
        pressingChanged(false)
        openViewer()
    }

    /// The viewer only takes the card's images when they are this photo's:
    /// while the card still shows the previous photo, the viewer has to
    /// decode the selected one itself.
    private func openViewer() {
        let opening: PhotoViewer.Loaded? = loadedItem == item.id
            ? hdrImage.map { .init(image: $0, sdrImage: hasHDR ? sdrImage : nil, isHDR: hasHDR) }
            : nil
        onOpenViewer(PhotoViewerRequest(start: item.id, opening: opening))
    }

    /// What the viewer shows for a photo it pages to: the same choice of
    /// file and of HDR as the card makes, in one go.
    static func load(_ item: PhotoItem) async -> PhotoViewer.Loaded? {
        let url = item.product?.outputURL ?? item.previewURL ?? item.inputURL
        let isSource = item.product == nil && item.previewURL == nil
        if isSource, !item.plainSource || item.state == .inspecting {
            return await reduced(url).map { .init(image: $0, sdrImage: nil, isHDR: false) }
        }
        var isHDR = true
        if isSource || item.product != nil {
            isHDR = await Task.detached(priority: .userInitiated) { ImageLoading.hasGainMap(at: url) }.value
        }
        guard let image = await decode(url, hdr: isHDR) else { return nil }
        return .init(image: image, sdrImage: isHDR ? await decode(url, hdr: false) : nil, isHDR: isHDR)
    }

    var body: some View {
        let layout = stackedSpace.map { Self.stackedLayout(aspect: aspect, space: $0) }
        ZStack {
            // In the two-column layout the column is far taller than the
            // photo, so the background would frame mostly empty space.
            RoundedRectangle(cornerRadius: Layout.cardCornerRadius)
                .fill(Layout.cardBackground)
                .opacity(fillsHeight && hdrImage != nil ? 0 : 1)
            if let hdrImage {
                let showSDR = hasHDR && comparingSDR && sdrImage != nil
                previewImage(showSDR ? sdrImage! : hdrImage)
                    .resizable()
                    .scaledToFit()
                    .allowedDynamicRange(hasHDR && !showSDR ? .high : .standard)
                    .clipShape(RoundedRectangle(cornerRadius: Layout.cardCornerRadius))
                    .overlay(alignment: .topLeading) { badge(badgeText) }
                    // Bottom corner, where Photos puts its own state marks.
                    // It covers the right end of an OPPO watermark strip;
                    // small and translucent, and it is not a touch target.
                    .overlay(alignment: .bottomTrailing) {
                        if hasHDR { rangeMarker(showSDR: showSDR) } else { renderingNote }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { tapped() }
                    .onLongPressGesture(minimumDuration: 3600, maximumDistance: 10) {
                    } onPressingChanged: { pressingChanged($0) }
                    .sensoryFeedback(.selection, trigger: showSDR)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(badgeText)
                    .accessibilityHint(hasHDR ? "轻点全屏查看，按住显示 SDR 效果" : "轻点全屏查看")
                    .accessibilityAddTraits([.isImage, .isButton])
                    .accessibilityAction { openViewer() }
                    .help("全屏查看")
            } else if let thumb = item.thumbnail {
                // Only until the first decode lands.
                Image(decorative: thumb, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: Layout.cardCornerRadius))
                    .overlay(alignment: .topLeading) { badge("原图预览") }
                    .overlay(alignment: .bottomTrailing) { renderingNote }
            } else {
                ProgressView()
            }
        }
        .frame(width: layout?.card.width, height: layout?.card.height)
        .frame(maxWidth: .infinity)
        .frame(minHeight: layout == nil ? 220 : nil, maxHeight: layout == nil ? .infinity : nil)
        .task(id: LoadKey(url: displayURL, placeholder: sourceIsPlaceholder)) {
            // What is on screen stays until the next image is decoded — also
            // when another photo is selected, which would otherwise flash the
            // grey plate and the thumbnail before the decode lands.
            sdrImage = nil
            pressingChanged(false)
            let url = displayURL
            if showing != .preview {
                if sourceIsPlaceholder {
                    fileHasHDR = false
                    show(await Self.reduced(url))
                    return
                }
                fileHasHDR = await Task.detached(priority: .userInitiated) { ImageLoading.hasGainMap(at: url) }.value
            }
            let wantsHDR = hasHDR
            show(await Self.decode(url, hdr: wantsHDR))
            // Decoded up front so the hold shows SDR without a visible delay.
            if wantsHDR, !Task.isCancelled { sdrImage = await Self.decode(url, hdr: false) }
        }
    }

    /// Puts a decode on screen, and remembers which photo it belongs to: a
    /// decode that fails for another photo falls back to that photo's
    /// thumbnail instead of leaving the previous photo up.
    private func show(_ image: PreviewImage?) {
        guard !Task.isCancelled else { return }
        if let image {
            hdrImage = image
            loadedItem = item.id
        } else if loadedItem != item.id {
            hdrImage = nil
        }
    }

    /// "Rendering the HDR preview…" while the core works on a ProXDR source.
    @ViewBuilder
    private var renderingNote: some View {
        if item.previewState == .rendering {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在生成 HDR 预览…")
            }
            .font(.caption2)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(10)
        }
    }

    /// SDR, long edge at most 2048 px: sharp on any screen the card fits,
    /// a fraction of a full decode of a 50–200 MP source.
    private static func reduced(_ url: URL) async -> PreviewImage? {
        let image = await Task.detached(priority: .userInitiated) {
            ImageLoading.thumbnail(at: url, maxPixelSize: 2048)
        }.value
        #if os(iOS)
        return image.map { UIImage(cgImage: $0) }
        #else
        return image
        #endif
    }

    private func previewImage(_ image: PreviewImage) -> Image {
        #if os(iOS)
        Image(uiImage: image)
        #else
        Image(decorative: image, scale: 1)
        #endif
    }

    /// What the photo is showing right now: "HDR", or "SDR" (tinted) while
    /// the photo is held. A state mark, not a button: touches pass through
    /// to the photo, which is the whole press area.
    private func rangeMarker(showSDR: Bool) -> some View {
        Label {
            Text(verbatim: showSDR ? "SDR" : "HDR")
        } icon: {
            Image(systemName: "circle.lefthalf.filled")
        }
        .font(.caption.weight(.semibold))
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(showSDR ? AnyShapeStyle(.tint) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
        .foregroundStyle(showSDR ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .opacity(sdrImage == nil ? 0.5 : 1)
        .padding(10)
        .allowsHitTesting(false)
    }

    private static func decode(_ url: URL, hdr: Bool) async -> PreviewImage? {
        #if os(iOS)
        // A screen without EDR headroom (the simulator, older panels)
        // draws a high-dynamic-range UIImage black, so only ask for HDR
        // where it can be shown; the SDR decode still applies the base
        // image's tone mapping.
        let hasHeadroom = await MainActor.run { UIScreen.main.potentialEDRHeadroom > 1.0 }
        let wantsHDR = hdr && hasHeadroom
        var configuration = UIImageReader.Configuration()
        configuration.prefersHighDynamicRange = wantsHDR
        return await UIImageReader(configuration: configuration).image(contentsOf: url)
        #else
        return await Task.detached(priority: .userInitiated) {
            hdr ? ImageLoading.hdrImage(at: url) : ImageLoading.sdrImage(at: url)
        }.value
        #endif
    }

    private func badge(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(10)
    }
}

struct ResultSection: View {
    @Bindable var model: LibraryModel
    let item: PhotoItem
    let product: ConversionProduct

    private var outputTitle: String {
        if let motion = product.outcome.androidMotion { return motion.title }
        if product.outcome.mode == "google-heic" { return AppleLivePhotoMode.googleHeic.title }
        if product.outcome.mode == "google-jpeg" { return AppleLivePhotoMode.googleJpeg.title }
        if product.isLivePhoto { return L("Apple 实况") }
        return product.config.outputTarget.title
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                InfoGrid {
                    if let motion = product.outcome.androidMotion {
                        InfoRow("目标相册", motion.androidMotionTarget.title)
                        InfoRow("实际格式", outputTitle)
                        if let quality = motion.jpegQuality { InfoRow("JPEG 质量", String(quality)) }
                        if let time = motion.presentationTimestampUs {
                            InfoRow("封面时间", String(format: "%.3f s", Double(time) / 1_000_000))
                        }
                        if let frame = motion.vivoImageTime { InfoRow("封面帧号", String(frame)) }
                        if !motion.omittedResources.isEmpty { InfoRow("已省略", motion.omissions) }
                    } else {
                        InfoRow("输出目标", outputTitle)
                    }
                    #if os(macOS)
                    if let backend = product.outcome.styles3Inference {
                        InfoRow("推理方式", backend == "native" ? "Apple Native" : backend.capitalized)
                        if backend == "portable" {
                            InfoRow("模型档位", product.config.modelProfile ?? "standard")
                            switch product.outcome.styles3Mode {
                            case "first": InfoRow("纹理处理", L("首次写入"))
                            case "upgrade": InfoRow("纹理处理", L("从摄影风格 2 升级"))
                            case "redo": InfoRow("纹理处理", L("重做已有纹理"))
                            default: EmptyView()
                            }
                        }
                    }
                    #endif
                    InfoRow("文件", product.outputURL.lastPathComponent, singleLine: true)
                    if let mov = product.pairedVideoURL { InfoRow("Live Photo 视频", mov.lastPathComponent, singleLine: true) }
                    if !product.extraVideoURLs.isEmpty {
                        InfoRow("视频", product.extraVideoURLs.map(\.lastPathComponent).joined(separator: ", "), singleLine: true)
                    }
                    // The X6 / X7 family stays in the model for the core; like
                    // the Flutter app, it is not shown (it duplicates the HDR kind).
                    InfoRow("来源", item.sourceFormat)
                    InfoRow("校验", product.outcome.androidMotion == nil
                            ? L("通过（可解码 + 结构检查）") : L("通过（主视频与封面时间）"))
                }
                ExportButtons(model: model, item: item, product: product)
                    .disabled(model.isSavingToPhotos(item.id))
                // Another mode for the same photo, without re-importing it.
                Button {
                    model.reconvert(item.id)
                } label: {
                    Label("重新转换", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .disabled(model.isSavingToPhotos(item.id))
                .buttonStyle(.bordered)
                .controlSize(Layout.primaryControlSize)
            }
        } label: {
            Text("转换结果")
        }
    }
}

private struct PrivateVendorPanel: View {
    let block: PrivateVendorBlock
    @State private var expanded = true

    private func displayValue(_ value: String) -> String {
        if block.brand != "apple" {
            switch value {
            case "烘焙边框", "有水印条目，类型未识别", "无", "未启用", "未记录名称", "有":
                return L(String.LocalizationValue(value))
            default: return value
            }
        }
        switch value {
        case "true": return L("是")
        case "false": return L("否")
        case "已检测到": return L("已检测到")
        default: return value
        }
    }

    var body: some View {
        GroupBox {
            DisclosureGroup(isExpanded: $expanded) {
                InfoGrid {
                    ForEach(block.rows) { row in
                        InfoRow(verbatim: row.label, displayValue(row.value))
                    }
                }
                .padding(.top, 8)
            } label: {
                Text(L(String.LocalizationValue(block.title)))
            }
            .tint(.primary)
        }
    }
}

/// Set on the narrow controls column: `InfoRow` stacks the label above the
/// value instead of using two grid columns.
private struct InfoRowsStackedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var infoRowsStacked: Bool {
        get { self[InfoRowsStackedKey.self] }
        set { self[InfoRowsStackedKey.self] = newValue }
    }
}

// MARK: - Small layout helpers

struct InfoGrid<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct InfoRow: View {
    let label: LocalizedStringKey
    let value: String?
    /// File names: one line, truncated in the middle, rather than broken
    /// mid-word across lines.
    var singleLine = false
    @Environment(\.infoRowsStacked) private var stacked

    init(_ label: LocalizedStringKey, _ value: String?, singleLine: Bool = false) {
        self.label = label
        self.value = value
        self.singleLine = singleLine
    }

    /// A label that is already the display text, such as a vendor-block row.
    init(verbatim label: String, _ value: String?, singleLine: Bool = false) {
        self.label = LocalizedStringKey(stringLiteral: label)
        self.value = value
        self.singleLine = singleLine
    }

    var body: some View {
        if let value, !value.isEmpty {
            if stacked {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                    valueText(value)
                }
                .padding(.bottom, 4)
            } else {
                GridRow {
                    Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    valueText(value)
                }
                .font(.callout)
            }
        }
    }

    private func valueText(_ value: String) -> some View {
        Text(value)
            .textSelection(.enabled)
            .lineLimit(singleLine ? 1 : nil)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
