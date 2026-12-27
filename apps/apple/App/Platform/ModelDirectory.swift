#if os(macOS)
import AppKit

/// Several queued photos can refer to different model folders. Access is
/// local to this Mac and lasts only for the inventory, verification or job.
@MainActor
enum ModelDirectory {
    private static let key = "xdremux.modelDirectoryBookmarks"

    static func instructions(for message: String) -> String? {
        if message.hasPrefix("cannot read model manifest") || message.hasPrefix("Select a Portable folder")
            || message.hasPrefix("Set --models-dir") {
            return L("无法读取模型清单。请重新选择包含 models.json 的模型目录。")
        }
        if message.lowercased().hasPrefix("profile '") && message.contains("not found") {
            return L("当前目录没有该档位。请从「模型档位」重新选择。")
        }
        if message.hasPrefix("ONNX Runtime not configured") || message.hasPrefix("ONNX Runtime library missing") {
            return L("找不到 ONNX Runtime。请将适用于此 Mac 的运行库放在 models.json 旁。")
        }
        return nil
    }

    static func choose() throws -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L("选择模型目录")
        panel.message = L("选择包含 models.json 的文件夹。请只使用可信的本地模型和 ONNX Runtime。")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        try remember(url, path: url.path)
        return url.path
    }

    private static func remember(_ url: URL, path: String) throws {
        var entries = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        entries[path] = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
        UserDefaults.standard.set(entries, forKey: key)
    }

    static func open(_ path: String?) throws -> URL? {
        guard let path, let data = UserDefaults.standard.dictionary(forKey: key)?[path] as? Data else { return nil }
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard url.startAccessingSecurityScopedResource() else {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: path])
        }
        if stale { try? remember(url, path: path) }
        return url
    }
}
#endif
