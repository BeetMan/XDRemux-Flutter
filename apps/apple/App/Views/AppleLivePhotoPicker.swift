import SwiftUI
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
        case .appleLivePhoto: return L("保留 Apple 实况")
        case .googleHeic: return L("Google HEIC（无损）")
        case .googleJpeg: return L("Google JPEG（HDR 有损）")
        case .stillOnly: return L("仅静帧")
        }
    }

    fileprivate var shortTitle: String {
        switch self {
        case .appleLivePhoto: return L("保留实况")
        case .googleHeic: return "Google HEIC"
        case .googleJpeg: return "Google JPEG"
        case .stillOnly: return L("仅静帧")
        }
    }
}

struct AppleLivePhotoPicker: View {
    @Binding var selection: AppleLivePhotoDefaultPolicy
    let outputTarget: OutputTarget

    var body: some View {
        let selected = selection.resolved(for: outputTarget)
        let automatic = AppleLivePhotoDefaultPolicy.auto.resolved(for: outputTarget)
        OutputMenu(title: "Apple 实况", value: selection == .auto ? L("自动") : selected.shortTitle) {
            #if os(iOS)
            ForEach(AppleLivePhotoDefaultPolicy.allCases, id: \.self) { policy in
                Toggle(isOn: Binding(get: { selection == policy }, set: { if $0 { selection = policy } })) {
                    switch policy {
                    case .auto:
                        Text("自动")
                        Text("跟随输出 · \(automatic.shortTitle)")
                    case .googleHeic:
                        Text(verbatim: "Google HEIC")
                        Text("无损")
                    case .googleJpeg:
                        Text(verbatim: "Google JPEG")
                        Text("HDR 有损")
                    case .appleLivePhoto, .stillOnly:
                        Text(policy.resolved(for: outputTarget).title)
                    }
                }
                .menuActionDismissBehavior(.enabled)
            }
            #else
            Picker("Apple 实况", selection: $selection) {
                Text("自动 · \(automatic.title)").tag(AppleLivePhotoDefaultPolicy.auto)
                ForEach(AppleLivePhotoDefaultPolicy.allCases.filter { $0 != .auto }, id: \.self) { policy in
                    Text(policy.resolved(for: outputTarget).title)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            #endif
        }
    }
}

private struct OutputMenu<Choices: View>: View {
    let title: LocalizedStringKey
    let value: String
    @ViewBuilder let choices: () -> Choices

    var body: some View {
        #if os(iOS)
        Menu(content: choices) {
            LabeledContent(title) {
                HStack(spacing: 4) {
                    Text(value)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(Color.secondary)
            }
            .foregroundStyle(Color.primary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
        #else
        LabeledContent(title) {
            Menu(value, content: choices)
        }
        #endif
    }
}

struct OutputTargetPicker: View {
    @Binding var selection: OutputTarget

    var body: some View {
        OutputMenu(title: "输出目标", value: selection.title) {
            Picker("输出目标", selection: $selection) {
                ForEach(OutputTarget.allCases, id: \.self) { Text($0.title) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
}
