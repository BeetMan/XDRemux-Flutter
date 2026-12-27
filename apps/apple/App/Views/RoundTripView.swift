import SwiftUI
import UniformTypeIdentifiers
import XDRemuxKit
import XDRemuxModel

/// "一帧影像，动用两台手机": standalone four-step file round trip, separate
/// from the batch queue (plan §3 P2, Flutter `apple_oppo_workflow_page.dart`).
struct RoundTripView: View {
    @Bindable var library: LibraryModel
    @State private var model: RoundTripModel
    @Environment(\.dismiss) private var dismiss
    @State private var importing: RoundTripModel.Slot = .donor
    @State private var pickingPhoto = false

    init(library: LibraryModel) {
        self.library = library
        _model = State(initialValue: RoundTripModel(library: library))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("用 OPPO 原片生成 Apple 编辑副本。在 iPhone 上编辑后，选回导出的 HEIC，单独生成最终照片。")
                        .font(.callout).foregroundStyle(.secondary)

                    StepCard(step: 1, title: "选择 OPPO 原始照片",
                             description: "建议选择未经转换的 OPPO 原始照片；它也是后续恢复原机水印和元数据的来源。",
                             fileName: model.donor?.lastPathComponent) {
                        Button("选择照片…") {
                            importing = .donor
                            pickingPhoto = true
                        }
                    }

                    StepCard(step: 2, title: "生成 Apple 照片摄影风格编辑副本",
                             description: "对所选 OPPO 原始照片做一次摄影风格转换，生成交给 iPhone 编辑的工作文件。",
                             fileName: model.editCopy?.lastPathComponent) {
                        Button(model.busy == .editCopy ? L("生成中…") : L("生成 Apple 照片编辑副本")) {
                            Task { await model.createEditCopy() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.donor == nil || model.busy != nil)
                        if let copy = model.editCopy {
                            FileExportButtons(files: [copy], onSavedToPhotos: nil)
                        }
                    }

                    StepCard(step: 3, title: "在 iPhone 上编辑",
                             description: "在 iPhone「照片」中编辑副本并导出 HEIC。使用原片 HDR 时请勿裁剪或缩放。Mac 上可从「照片」直接拖入回传文件。",
                             fileName: model.returned?.lastPathComponent) {
                        Button("选择 iPhone 回传照片…") {
                            importing = .returned
                            pickingPhoto = true
                        }
                    }

                    StepCard(step: 4, title: "生成最终输出",
                             description: "OPPO 兼容需要原片并保留相机尾部数据。Apple 标准可仅用回传照片。选好原片后，两种格式都能选择是否恢复可见水印。",
                             fileName: model.finalOutput?.lastPathComponent) {
                        Picker("输出", selection: $model.outputMode) {
                            Text("OPPO 兼容").tag(OutputMode.oppo)
                            Text("Apple 标准").tag(OutputMode.apple)
                        }
                        .pickerStyle(.segmented)
                        Toggle("按 OPPO 原始照片恢复可见原机水印", isOn: $model.restoreWatermark)
                            .disabled(model.donor == nil)
                        Button(model.busy == .writeback ? L("处理中…") : L("生成最终输出")) {
                            Task { await model.writeback() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.returned == nil || model.busy != nil)
                        if let report = model.report {
                            InfoGrid {
                                InfoRow("恢复水印", report.requestedRasterWatermark.map { $0 ? L("开启") : L("关闭") })
                                InfoRow("原机水印", report.rasterWatermarkRestored.map { $0 ? L("已恢复") : L("未恢复") })
                                InfoRow("保留水印元数据", report.watermarkMetadataPreserved.map { $0 ? L("是") : L("否") })
                                InfoRow("OPPO 条目", report.restoredOppoEntries?.joined(separator: ", "))
                                InfoRow("EXIF", report.exifGrafted == true ? L("已从原图移植") : nil)
                            }
                        }
                        if let final = model.finalOutput {
                            FileExportButtons(files: [final], onSavedToPhotos: nil)
                        }
                    }

                    if let status = model.status {
                        Text(status).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    }
                }
                .disabled(model.busy != nil)
                .padding(Layout.pagePadding)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("一帧影像，动用两台手机")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .fileImporter(isPresented: $pickingPhoto, allowedContentTypes: [.heic, .heif, .jpeg]) { result in
                guard case .success(let url) = result else { return }
                let slot = importing
                Task { await model.assign(url, to: slot) }
            }
            #if os(macOS)
            .dropDestination(for: URL.self) { urls, _ in
                guard model.busy == nil, let url = urls.first else { return false }
                Task { await model.assign(url, to: model.donor == nil ? .donor : .returned) }
                return true
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 680, minHeight: min(720, Layout.windowMinHeight))
        #endif
    }
}

@MainActor
@Observable
final class RoundTripModel {
    enum Slot { case donor, returned }
    enum Busy { case editCopy, writeback }

    var donor: URL?
    var editCopy: URL?
    var returned: URL?
    var finalOutput: URL?
    var report: WritebackReport?
    var outputMode: OutputMode {
        didSet {
            if outputMode != oldValue { clearWriteback() }
        }
    }
    private var prefersWatermark = true
    var restoreWatermark: Bool {
        get { donor != nil && prefersWatermark }
        set {
            guard donor != nil, newValue != prefersWatermark else { return }
            prefersWatermark = newValue
            clearWriteback()
        }
    }
    var busy: Busy?
    var status: String?
    var error: String?

    private let library: LibraryModel
    private let engine = XDRemuxEngine.shared

    init(library: LibraryModel) {
        self.library = library
        outputMode = library.config.outputMode
    }

    private func clearWriteback() {
        finalOutput = nil
        report = nil
        status = nil
        error = nil
    }

    /// Copies the picked file into the sandbox inputs folder (security scope
    /// held only for the copy), like the library import.
    func assign(_ url: URL, to slot: Slot) async {
        guard busy == nil else { return }
        do {
            let copy = try library.materialise(url)
            clearWriteback()
            switch slot {
            case .donor:
                donor = copy; editCopy = nil
                status = L("已选择 OPPO 原始照片：\(url.lastPathComponent)")
            case .returned:
                returned = copy
                status = L("已选择 iPhone 回传照片：\(url.lastPathComponent)")
            }
        } catch {
            self.error = L("导入失败：\(error.localizedDescription)")
        }
    }

    func createEditCopy() async {
        guard let donor, busy == nil else { return }
        busy = .editCopy; error = nil; status = L("正在生成 Apple 照片摄影风格编辑副本…")
        defer { busy = nil }
        let job = ConversionJob(backend: engine, scratchRoot: library.directories.scratch, outputRoot: library.outputRoot)
        do {
            let product = try await RoundTrip.createEditCopy(donor: donor, sourceName: QueueJournal.sourceName(of: donor),
                                                             base: library.config, job: job)
            editCopy = product.outputURL
            status = L("Apple 编辑副本已生成：\(product.outputURL.lastPathComponent)")
        } catch let error as ConversionJobError {
            self.error = L("Apple 照片摄影风格失败：\(LibraryModel.describe(error))")
        } catch {
            self.error = L("Apple 照片摄影风格失败：\(LibraryModel.readableError(error))")
        }
    }

    func writeback() async {
        guard let returned, busy == nil else { return }
        if outputMode == .oppo && donor == nil { error = L("OPPO 兼容输出必须保留 OPPO 原始照片。"); return }
        clearWriteback()
        busy = .writeback
        status = L("正在写回回传照片…")
        defer {
            busy = nil
            if error != nil { status = nil }
        }
        do {
            let (url, report) = try await RoundTrip.writeback(
                donor: donor, returned: returned, returnedName: QueueJournal.sourceName(of: returned),
                outputMode: outputMode, restoreWatermark: restoreWatermark,
                outputRoot: library.outputRoot, scratchRoot: library.directories.scratch, backend: engine)
            finalOutput = url
            self.report = report
            status = L("最终输出已生成：\(url.lastPathComponent)")
        } catch RoundTripError.writebackFailed(let message) {
            error = L("写回失败：\(message ?? L("未知原因"))")
        } catch {
            self.error = L("写回失败：\(LibraryModel.readableError(error))")
        }
    }
}

struct StepCard<Actions: View>: View {
    let step: Int
    let title: LocalizedStringKey
    let description: LocalizedStringKey
    let fileName: String?
    @ViewBuilder let actions: Actions

    var body: some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(step)")
                        .font(.caption.weight(.bold))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(.tint))
                        .foregroundStyle(.white)
                    Text(title).font(.headline)
                }
                Text(description).font(.caption).foregroundStyle(.secondary)
                if let fileName {
                    Label(fileName, systemImage: "doc").font(.callout).lineLimit(1).truncationMode(.middle)
                } else {
                    Text("尚未选择").font(.callout).foregroundStyle(.tertiary)
                }
                actions
            }
        }
    }
}
