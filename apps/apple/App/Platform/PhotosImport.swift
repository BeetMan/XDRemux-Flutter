#if os(iOS)
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PhotosImportModifier: ViewModifier {
    @Binding var isPresented: Bool
    @Bindable var model: LibraryModel
    @State private var selection: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $isPresented, selection: $selection, maxSelectionCount: 50,
                          matching: .images, preferredItemEncoding: .current, photoLibrary: .shared())
            .onChange(of: selection) { _, items in
                guard !items.isEmpty else { return }
                let picked = items
                selection = []
                Task { await importPicked(picked) }
            }
    }

    private func importLivePhoto(_ item: PhotosPickerItem) async throws -> Bool {
        guard let id = item.itemIdentifier else { return false }
        let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard access == .authorized || access == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return false }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let photo = resources.first(where: { $0.type == .photo }),
              let movie = resources.first(where: { $0.type == .pairedVideo }) else { return false }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let still = directory.appendingPathComponent(photo.originalFilename)
        guard ["heic", "heif"].contains(still.pathExtension.lowercased()) else { return false }
        let video = still.deletingPathExtension().appendingPathExtension("mov")
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let manager = PHAssetResourceManager.default()
        try await manager.writeData(for: photo, toFile: still, options: options)
        try await manager.writeData(for: movie, toFile: video, options: options)
        await model.importFiles([still, video])
        return true
    }

    private func importPicked(_ items: [PhotosPickerItem]) async {
        for (index, item) in items.enumerated() {
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .livePhoto) }) {
                do {
                    if try await importLivePhoto(item) { continue }
                } catch {}
                model.notice = L("实况视频不可用，已导入静帧。")
            }
            let hasHEIC = item.supportedContentTypes.contains { $0.conforms(to: .heic) || $0.conforms(to: .heif) }
            let hasJPEG = item.supportedContentTypes.contains { $0.conforms(to: .jpeg) }
            guard hasHEIC || hasJPEG else {
                model.lastError = L("跳过一张不是 HEIC / JPEG 的照片。")
                continue
            }
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let ext = hasHEIC ? "heic" : "jpg"
                let stem = item.itemIdentifier.map { String($0.prefix(8)) } ?? "IMG_\(index + 1)"
                await model.importMaterialised(name: "\(stem).\(ext)", data: data)
            } catch {
                model.lastError = L("读取照片失败：\(error.localizedDescription)")
            }
        }
    }
}

extension View {
    func photosImport(isPresented: Binding<Bool>, model: LibraryModel) -> some View {
        modifier(PhotosImportModifier(isPresented: isPresented, model: model))
    }
}
#endif
