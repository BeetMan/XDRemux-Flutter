import SwiftUI
import XDRemuxModel
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

/// Platform export controls for a finished conversion.
/// iOS: save to the Photos library (add-only permission) or share.
/// macOS: save a copy via the save panel, or reveal in Finder.
struct ExportButtons: View {
    @Bindable var model: LibraryModel
    let item: PhotoItem
    let product: ConversionProduct

    var body: some View {
        FileExportButtons(files: product.allFiles, livePhoto: product.isLivePhoto,
                          alreadySaved: item.savedToPhotos, fillsWidth: true,
                          onSavedToPhotos: { model.markSavedToPhotos(item.id) })
    }
}

/// Export controls for any set of produced files (a still, a Live Photo
/// pair, or clips). The first file is the primary still.
struct FileExportButtons: View {
    let files: [URL]
    var livePhoto = false
    var alreadySaved = false
    /// Stretch the buttons to the width of the container. Set where the
    /// container is a narrow column that cannot hold all three in one row.
    var fillsWidth = false
    var onSavedToPhotos: (() -> Void)?
    @State private var message: String?

    private var primary: URL { files[0] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(iOS)
            HStack {
                Button {
                    Task { await saveToPhotos() }
                } label: {
                    Label(alreadySaved ? "已保存到照片" : "保存到照片", systemImage: alreadySaved ? "checkmark" : "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(alreadySaved)
                ShareLink(items: files) {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
            }
            #else
            if fillsWidth {
                // One row of three truncates the longest label in a narrow
                // column, so the primary action takes its own row and the
                // other two split the next one.
                saveCopyButton
                HStack(spacing: 8) {
                    revealButton
                    shareButton
                }
            } else {
                HStack {
                    saveCopyButton
                    revealButton
                    shareButton
                }
            }
            #endif
            if let message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    #if os(macOS)
    private var saveCopyButton: some View {
        Button {
            saveCopy()
        } label: {
            Label("存储副本…", systemImage: "square.and.arrow.down")
                .frame(maxWidth: fillsWidth ? .infinity : nil)
        }
        .buttonStyle(.borderedProminent)
    }

    private var revealButton: some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting(files)
        } label: {
            Label("在访达中显示", systemImage: "folder")
                .frame(maxWidth: fillsWidth ? .infinity : nil)
        }
        .buttonStyle(.bordered)
    }

    private var shareButton: some View {
        ShareLink(items: files) {
            Label("分享", systemImage: "square.and.arrow.up")
                .frame(maxWidth: fillsWidth ? .infinity : nil)
        }
        .buttonStyle(.bordered)
    }
    #endif

    #if os(iOS)
    private func saveToPhotos() async {
        let still = primary
        let pairedVideo = livePhoto ? files.dropFirst().first { $0.pathExtension.lowercased() == "mov" } : nil
        let clips = files.dropFirst().filter { $0 != pairedVideo && ["mp4", "mov"].contains($0.pathExtension.lowercased()) }
        do {
            let live = try await PhotosLibrary.save(still: still, pairedVideo: pairedVideo, clips: clips)
            onSavedToPhotos?()
            message = live ? L("已作为 Live Photo 保存到照片库。") : L("已作为新照片保存到照片库。")
        } catch {
            message = PhotosLibrary.describe(error)
        }
    }
    #else
    /// Single file: save panel. Live Photo / clips: choose a folder so the
    /// pair keeps its shared stem (Photos matches HEIC + MOV by name).
    private func saveCopy() {
        if files.count == 1 {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = primary.lastPathComponent
            switch primary.pathExtension.lowercased() {
            case "jpg", "jpeg": panel.allowedContentTypes = [.jpeg]
            case "pvt": panel.allowedContentTypes = [UTType(filenameExtension: "pvt") ?? .package]
            default: panel.allowedContentTypes = [.heic]
            }
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            copy(files, to: destination.deletingLastPathComponent(), renamingFirstTo: destination.lastPathComponent)
        } else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = L("存储到此文件夹")
            guard panel.runModal() == .OK, let folder = panel.url else { return }
            copy(files, to: folder, renamingFirstTo: nil)
        }
    }

    private func copy(_ files: [URL], to folder: URL, renamingFirstTo firstName: String?) {
        do {
            for (index, file) in files.enumerated() {
                var destination = folder.appendingPathComponent(file.lastPathComponent)
                if index == 0, let firstName { destination = folder.appendingPathComponent(firstName) }
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: file, to: destination)
            }
            message = files.count == 1 ? L("已存储到 \(folder.path)") : L("已存储 \(files.count) 个文件到 \(folder.path)")
        } catch {
            message = L("存储失败：\(error.localizedDescription)")
        }
    }
    #endif
}
