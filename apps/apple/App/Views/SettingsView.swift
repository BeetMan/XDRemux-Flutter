import SwiftUI
import XDRemuxKit
import XDRemuxModel

extension OutputTarget {
    var explanation: String {
        switch self {
        case .oppoHeic: return L("HEIC 输出：兼容 OPPO/一加相册，保留兼容标记与相机附加信息以便继续编辑。")
        case .appleHeic: return L("HEIC 输出：面向 Apple 照片的标准格式，支持继续调节摄影风格与人像模式。")
        case .hdrJpeg: return L("双层 ISO 21496-1 HDR JPEG（8 位有损，质量可调）：跨平台通用，同时兼容 Apple 与 Android/OPPO 相册；不支持摄影风格、人像图层与 OPPO 私有尾部。")
        }
    }

    var title: String {
        switch self {
        case .oppoHeic: return L("OPPO 兼容 HEIC")
        case .appleHeic: return L("Apple 标准 HEIC")
        case .hdrJpeg: return "ISO HDR JPEG"
        }
    }
}

extension AppleLivePhotoMode {
    var title: String {
        switch self {
        case .appleLivePhoto: return L("Apple 实况（保留）")
        case .googleHeic: return L("Google HEIC（无损）")
        case .googleJpeg: return L("Google JPEG（HDR 有损）")
        case .stillOnly: return L("仅静帧")
        }
    }
}

/// Global defaults. Changes apply to conversions started afterwards; a running
/// conversion keeps the snapshot it started with (ConversionJob copies config).
struct SettingsView: View {
    /// Only builds whose core carries a second HEVC encoder offer a choice.
    private let encoders = XDRemuxEngine.hevcEncoders
    @Bindable var model: LibraryModel
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @State private var importingCheckpoint = false
    @State private var exportingCheckpoint = false
    @State private var checkpointDocument = TextFileDocument(text: "")
    #endif

    var body: some View {
        let hasJPEGQuality = model.config.outputTarget == .hdrJpeg || model.config.effectiveAppleLivePhotoMode == .googleJpeg
        NavigationStack {
            Form {
                Section("语言") {
                    Picker("语言", selection: $model.config.language) {
                        Text("跟随系统").tag(AppLanguage.system)
                        Text(verbatim: "简体中文").tag(AppLanguage.chinese)
                        Text(verbatim: "English").tag(AppLanguage.english)
                    }
                }
                Section("输出") {
                    Picker("输出目标", selection: $model.config.outputTarget) {
                        ForEach(OutputTarget.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Text(model.config.outputTarget.explanation)
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Apple 实况默认处理", selection: $model.config.appleLivePhotoDefaultPolicy) {
                        Text("自动（跟随输出目标）").tag(AppleLivePhotoDefaultPolicy.auto)
                        ForEach(AppleLivePhotoMode.allCases, id: \.self) { mode in
                            if let policy = AppleLivePhotoDefaultPolicy(rawValue: mode.rawValue) {
                                Text(mode.title).tag(policy)
                            }
                        }
                    }
                    if hasJPEGQuality {
                        JPEGQualityControl(quality: $model.config.jpegQuality)
                    }
                    #if os(macOS)
                    Toggle("Live Photo 打包为 .pvt", isOn: $model.config.livePhotoBundle)
                    #endif
                    #if os(macOS)
                    LabeledContent("输出目录") {
                        HStack {
                            Text(model.outputRoot.path).lineLimit(1).truncationMode(.middle)
                                .font(.caption).foregroundStyle(.secondary)
                            Button("选择…") { model.chooseOutputDirectory() }
                            if model.usesCustomOutputDirectory {
                                Button("恢复默认") { model.resetOutputDirectory() }
                            }
                        }
                    }
                    #endif
                    Stepper("同时转换 \(model.config.maxConcurrentJobs) 张", value: $model.config.maxConcurrentJobs, in: 1...8)
                    LabeledContent("输出文件名后缀") {
                        // Empty title: a bare TextField in a Form shows only
                        // the value, so "_iso" sat there without its label.
                        TextField("", text: $model.config.fileNameSuffix)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 160)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                    Toggle("覆盖同名输出", isOn: $model.config.skipExisting)
                    Toggle("按输出模式分目录", isOn: $model.config.categorizeOutputByMode)
                }

                Section {
                    MotionModePicker(mode: Binding(get: { model.config.effectiveMotionMode(nil) },
                                                   set: { model.config.motionPhotoDefaultMode = $0 }),
                                     allowsPair: model.config.outputContainer == .heic)
                    if model.config.motionPhotoDefaultMode == .android {
                        GalleryPicker(options: $model.config.androidMotion)
                        if model.config.androidMotion.format == .jpeg {
                            if hasJPEGQuality {
                                Text("HEIC 转 JPEG 时使用上方的主图质量。有可用增益图时输出双层 HDR JPEG，否则输出 SDR JPEG。")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                JPEGQualityControl(quality: $model.config.jpegQuality, motion: true)
                            }
                        }
                    }
                } header: {
                    Text("动态照片处理")
                } footer: {
                    Text("仅适用于内嵌视频的动态照片。Apple 实况配对沿用上方的实况设置。")
                }

                if model.config.outputTarget == .oppoHeic {
                    Section("OPPO 兼容 HEIC") {
                        Picker("OPPO 兼容模式", selection: $model.config.oppoCompatibility) {
                            ForEach(OppoCompatMode.allCases, id: \.self) { Text(Self.title($0)).tag($0) }
                        }
                        Picker("保留 OPPO 相机附加信息", selection: $model.config.oppoCameraTail) {
                            ForEach(OppoCameraTailMode.allCases, id: \.self) { Text(Self.title($0)).tag($0) }
                        }
                    }
                } else if model.config.outputTarget == .appleHeic {
                    if encoders.contains("x265") || encoders.contains("ffmpeg") {
                        Section {
                            Toggle("新建三通道增益图时使用 4:4:4", isOn: $model.config.gainMap444)
                        } footer: {
                            Text("默认使用兼容性更好的 4:2:0。开启后使用软件编码保留完整色度，部分设备可能只能显示 SDR。已有 ISO HEIC 的增益图保持原样。")
                        }
                    }
                    Section {
                        Toggle(isOn: $model.config.applePhotographicStyles) {
                            Text("摄影风格 2")
                            Text(model.config.applePhotographicStyles3
                                 ? "摄影风格 3 已包含摄影风格 2。如需单独调整，请先关闭摄影风格 3。"
                                 : "可在 Apple“照片”中调整色调、颜色和强度。")
                        }
                        .disabled(model.config.applePhotographicStyles3)
                        Toggle(isOn: $model.config.applePhotographicStyles3) {
                            Text("摄影风格 3")
                            Text("包含摄影风格 2，还可调整质感（如柔肤、光晕、胶片）和颗粒。需要 iOS 27 或更高版本。")
                        }
                        #if os(macOS)
                        if model.config.applePhotographicStyles3 {
                            Styles3Controls(backend: $model.config.inferenceBackend, directory: $model.config.modelsDir,
                                            profile: $model.config.modelProfile)
                        }
                        #endif
                        Toggle(isOn: $model.config.applePortrait) {
                            Text("人像模式")
                            Text("保留原片的景深数据，可在 Apple“照片”中调整背景虚化强度。需要带景深数据的人像原图。")
                        }
                    } header: {
                        Text("Apple 照片功能（实验性）")
                    } footer: {
                        Text("转换后可在 Apple“照片”中继续调整这些效果。")
                    }
                }

                if encoders.offersChoice, let alternative = encoders.alternativeName {
                    Section {
                        Picker("编码器", selection: $model.config.hardwareEncode) {
                            Text("VideoToolbox（系统编码器）").tag(true)
                            Text(verbatim: alternative).tag(false)
                        }
                    } header: {
                        Text("编码")
                    } footer: {
                        Text("VideoToolbox 使用系统的硬件编码器，速度更快。\(alternative) 是内置的软件编码器。")
                    }
                }

                #if os(iOS)
                Section {
                    Toggle("转换完成后自动保存到图库", isOn: $model.config.autoSaveToGallery)
                } header: {
                    Text("照片")
                } footer: {
                    Text("批量转换结束后把成功的照片存入照片库，Live Photo 成对保存；已存入的不会重复保存。")
                }
                #endif

                // Checkpoint interop only makes sense where both apps see the
                // same paths; on iOS the two sandboxes cannot, so the entries
                // would import as unreadable.
                #if os(macOS)
                Section {
                    Button("导入 Flutter 检查点…") { importingCheckpoint = true }
                    Button("导出 Flutter 检查点…") {
                        checkpointDocument = TextFileDocument(text: model.exportCheckpointJSONL())
                        exportingCheckpoint = true
                    }
                } header: {
                    Text("Flutter 版")
                } footer: {
                    Text("与 Flutter 版互读 xdremux_checkpoint.jsonl，在同一台 Mac 上接着转对方的队列。")
                }
                #endif

                Section("关于") {
                    LabeledContent("Rust 内核", value: model.coreVersion)
                    LabeledContent("输出目录", value: model.outputRoot.path)
                        .font(.caption)
                    Button("恢复默认设置", role: .destructive) {
                        model.config = ConversionConfig()
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("设置")
            #if os(macOS)
            .fileImporter(isPresented: $importingCheckpoint, allowedContentTypes: [.json, .plainText, .data]) { result in
                if case .success(let url) = result { Task { await model.importCheckpoint(url) } }
            }
            .fileExporter(isPresented: $exportingCheckpoint, document: checkpointDocument, contentType: .plainText,
                          defaultFilename: FlutterCheckpoint.fileName) { result in
                if case .failure(let error) = result { model.lastError = error.localizedDescription }
            }
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 600)
        #endif
    }

    static func title(_ mode: OppoCompatMode) -> String {
        switch mode {
        case .auto: return L("自动")
        case .on: return L("OPPO 兼容")
        case .tail: return L("OPPO 兼容 + 完整附加信息")
        case .iso: return L("标准 ISO")
        case .isoNoLocal: return L("标准 ISO（无本地标记）")
        case .isoGraph: return L("标准 ISO（保留元数据图）")
        case .off: return L("关闭")
        }
    }

    static func title(_ mode: OppoCameraTailMode) -> String {
        switch mode {
        case .automatic: return L("自动")
        case .off: return L("不保留")
        case .watermark: return L("仅水印")
        case .compact: return L("紧凑（含人像编辑）")
        case .preserve: return L("完整保留")
        case .preserveWithoutPortrait: return L("保留（移除人像编辑）")
        case .preserveWithoutPortraitOrPrivateHdr: return L("保留（移除人像/私有 HDR）")
        case .preserveWithoutPrivateUhdr: return L("保留（移除私有 UHDR）")
        case .preserveWithoutPrivateHdr: return L("保留（移除私有 HDR）")
        case .preserveNoUhdr: return L("保留并中和 UHDR")
        case .preserveNoHdr: return L("保留并中和 HDR")
        }
    }
}

struct JPEGQualityControl: View {
    @Binding var quality: Int
    var motion = false

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("JPEG 质量")
                Slider(value: Binding(get: { Double(max(50, quality)) }, set: { quality = Int($0) }),
                       in: 50...100, step: 1)
                Text(verbatim: String(quality)).monospacedDigit()
            }
            Text(motion ? "仅调整 HEIC 转 JPEG 的主图质量。有可用增益图时输出双层 HDR JPEG，增益图质量不低于 95。其余输出 SDR JPEG。"
                        : "控制主图 JPEG 压缩质量（默认 95）；增益映射保持高质量以防高光色带。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
