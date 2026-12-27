#if os(macOS)
import SwiftUI
import XDRemuxKit
import XDRemuxModel

/// The same controls edit the preset or one photo's frozen options.
struct Styles3Controls: View {
    @Binding var backend: String?
    @Binding var directory: String?
    @Binding var profile: String?
    @State private var profiles: [String] = []
    @State private var verification: ModelVerification?
    @State private var issue: String?
    @State private var verifying = false

    private var selected: String { profile.flatMap { $0.isEmpty ? nil : $0 } ?? "standard" }
    private var available: [String] {
        var names = profiles
        if !names.contains(selected) { names.append(selected) }
        return names
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("推理方式", selection: Binding(get: { backend ?? "auto" },
                                               set: { backend = $0 == "auto" ? nil : $0 })) {
                Text("自动").tag("auto")
                Text(verbatim: "Apple Native").tag("apple")
                Text("Standard 基础版").tag("standard")
                Text(verbatim: "Portable").tag("portable")
            }
            .pickerStyle(.menu)
            switch backend {
            case "portable":
                Text("使用本地模型重建静帧纹理。已有摄影风格 3 的照片会重做纹理。请只使用可信的 ONNX Runtime。")
                    .font(.caption).foregroundStyle(.secondary)
                portable
            case "apple":
                Text("需要搭载 Apple 芯片的 Mac 和 macOS 27 或更高版本。")
                    .font(.caption).foregroundStyle(.secondary)
            case "standard":
                Text("写入基础纹理和颗粒，跳过人物分割。")
                    .font(.caption).foregroundStyle(.secondary)
            default:
                Text("支持的 Mac 使用 Apple Native，其他设备使用 Standard。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .disabled(verifying)
    }

    @ViewBuilder
    private var portable: some View {
        Text(directory.flatMap { $0.isEmpty ? nil : $0 } ?? L("选择含 models.json 的目录或使用环境变量。"))
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        HStack {
            Button("选择模型目录") {
                do {
                    if let path = try ModelDirectory.choose() {
                        if path == directory { Task { await loadProfiles() } }
                        else { directory = path }
                    }
                } catch { issue = error.localizedDescription }
            }
            if directory?.isEmpty == false { Button("清除目录") { directory = nil } }
        }
        .task(id: directory) { await loadProfiles() }
        Picker("模型档位", selection: Binding(get: { selected }, set: { profile = $0 })) {
            ForEach(available, id: \.self) { Text(verbatim: $0).tag($0) }
        }
        .pickerStyle(.menu)
        .onChange(of: profile) { _, _ in verification = nil; issue = nil }
        HStack {
            Button("验证模型") { Task { await verify() } }
            if verifying { ProgressView().controlSize(.small) }
        }
        if let issue {
            Label(ModelDirectory.instructions(for: issue) ?? issue, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled).help(issue)
        } else if !profiles.isEmpty && !profiles.contains(selected) {
            Label("当前目录没有该档位。请从「模型档位」重新选择。", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.secondary)
        } else if let verification {
            if verification.missingStylesRoles.isEmpty {
                Label("模型验证通过（\(verification.loadedRoles.count) 项）", systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.green)
            } else {
                Label("缺少摄影风格模型 \(verification.missingStylesRoles.joined(separator: ", "))",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text(verbatim: URL(fileURLWithPath: verification.runtimeLibrary).lastPathComponent)
                .font(.caption).foregroundStyle(.secondary).help(verification.runtimeLibrary)
        }
    }

    private func loadProfiles() async {
        profiles = []
        verification = nil
        issue = nil
        do {
            let access = try ModelDirectory.open(directory)
            defer { access?.stopAccessingSecurityScopedResource() }
            let report = try await XDRemuxEngine.shared.modelsReport(directory: access?.path ?? directory ?? "")
            try Task.checkCancellation()
            profiles = try report.checked().decode(ModelInventory.self).profiles.map(\.name)
        } catch {
            if !Task.isCancelled && directory?.isEmpty == false { issue = error.localizedDescription }
        }
    }

    private func verify() async {
        verifying = true
        defer { verifying = false }
        verification = nil
        issue = nil
        do {
            let access = try ModelDirectory.open(directory)
            defer { access?.stopAccessingSecurityScopedResource() }
            let report = try await XDRemuxEngine.shared.modelsReport(directory: access?.path ?? directory ?? "",
                                                                    profile: selected)
            verification = try report.checked().decode(ModelVerification.self)
        } catch {
            issue = error.localizedDescription
        }
    }
}
#endif
