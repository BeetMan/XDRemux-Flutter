import SwiftUI
import XDRemuxModel

extension AndroidMotionTarget {
    var title: String {
        switch self {
        case .standard: return L("Android 通用")
        case .oppo: return "OPPO"
        case .xiaomi: return L("小米")
        case .vivo: return "vivo"
        case .samsung: return L("三星")
        case .huawei: return L("华为")
        case .honor: return L("荣耀")
        }
    }
}

extension AndroidMotionOutput {
    var stillFormat: String {
        if container == .heic { return "HEIC" }
        if !lossy { return "JPEG" }
        return jpegGainMap == true ? "HDR JPEG" : "SDR JPEG"
    }

    var title: String {
        let layoutName: String
        switch layout {
        case "openharmony-original": layoutName = L("华为原片")
        case "vivo-original": layoutName = L("vivo 原片")
        case "vivo-combined": layoutName = L("vivo 组合照片")
        case "android-standard": layoutName = AndroidMotionTarget.standard.title
        default: layoutName = effectiveTarget.title
        }
        return "\(layoutName) · \(stillFormat)"
    }

    var omissions: String {
        omittedResources.map { code in
            switch code {
            case "oppoPrivateTrailer": return L("OPPO 私有尾部")
            case "oppoPreviewVideo": return L("OPPO 预览视频")
            case "samsungSEF": return "Samsung SEF"
            case "samsungAutoPlayVideo": return L("三星自动播放视频")
            case "vivoExtInfo": return L("vivo 封面信息")
            case "huaweiTrailer": return L("华为私有尾部")
            case "heifAuxiliaryImages": return L("HEIF 辅助图")
            default: return code
            }
        }.joined(separator: " · ")
    }
}

struct MotionModePicker: View {
    @Binding var mode: MotionPhotoMode
    let allowsPair: Bool

    var body: some View {
        LabeledContent("处理方式") {
            Picker("", selection: $mode) {
                if allowsPair { Text("Live Photo 合成").tag(MotionPhotoMode.livePhotoPair) }
                Text("Android 动态照片").tag(MotionPhotoMode.android)
                Text("仅静帧").tag(MotionPhotoMode.still)
                Text("拆分静帧 + 视频").tag(MotionPhotoMode.stillAndVideo)
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }
}

struct GalleryPicker: View {
    @Binding var options: AndroidMotionOptions

    var body: some View {
        LabeledContent("目标相册") {
            Picker("", selection: $options.target) {
                ForEach(AndroidMotionTarget.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
        LabeledContent("静帧格式") {
            Picker("", selection: $options.format) {
                Text("沿用原格式").tag(MotionFormat.source)
                Text(verbatim: "JPEG").tag(MotionFormat.jpeg)
                Text(verbatim: "HEIC").tag(MotionFormat.heic)
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }
}

struct MotionPlanView: View {
    let model: LibraryModel
    let item: PhotoItem
    let config: ConversionConfig

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let plan = item.androidPlan, plan.request == config.androidMotion {
                Label(plan.title, systemImage: "photo.badge.checkmark")
                if plan.requiresFallbackConfirmation == true {
                    Text("该原片无法写入所选相册的专用格式，转换前需确认使用 Android 通用格式。")
                }
                if !plan.omittedResources.isEmpty { Text("省略 \(plan.omissions)") }
            } else if item.policyReason == nil {
                ProgressView("正在检查动态照片…").controlSize(.small)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: config.androidMotion) {
            guard item.policyReason == nil else { return }
            _ = try? await model.androidPlan(for: item, config: config)
        }
    }
}

struct ConversionReviewView: View {
    let review: ConversionReview
    let model: LibraryModel

    var body: some View {
        let outputs = review.items.compactMap { review.outputs[$0.id] }
        let fallback = outputs.filter { $0.plan.requiresFallbackConfirmation == true }
        let lossy = outputs.filter(\.plan.lossy)
        let replacements = outputs.filter(\.replaces)
        NavigationStack {
            List {
                if !fallback.isEmpty {
                    Section {
                        Text("所选相册的专用格式不可用。保留主视频，改用 Android 通用格式。")
                        ForEach(fallback, id: \.still) { output in
                            LabeledContent(output.still.lastPathComponent, value: output.plan.androidMotionTarget.title)
                        }
                    } header: { Text("改用通用格式（\(fallback.count)）") }
                }
                if !lossy.isEmpty {
                    Section {
                        Text("HEIC 静帧将重编码为 JPEG，主视频原样保留。HDR JPEG 保留增益图，SDR JPEG 不含增益图。")
                        ForEach(lossy, id: \.still) { output in
                            let quality = L("质量 \(output.plan.jpegQuality ?? 95)")
                            LabeledContent(output.still.lastPathComponent, value: "\(output.plan.stillFormat) · \(quality)")
                        }
                    } header: { Text("有损转换（\(lossy.count)）") }
                }
                if !replacements.isEmpty {
                    Section {
                        ForEach(replacements, id: \.still) { output in
                            Text(verbatim: output.still.lastPathComponent)
                                .help(output.still.path)
                        }
                        #if os(macOS)
                        Text(verbatim: review.root.path).font(.caption).foregroundStyle(.secondary)
                        #endif
                    } header: { Text("覆盖同名输出（\(replacements.count)）") }
                }
            }
            .navigationTitle("确认本次转换")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { model.conversionReview = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("继续转换（\(review.items.count)）", role: replacements.isEmpty ? nil : .destructive) {
                        model.confirm(review)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 360)
        #endif
    }
}
