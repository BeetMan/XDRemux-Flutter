import CoreGraphics
import Foundation
import XDRemuxKit
import XDRemuxModel

/// One imported photo and everything the app learned or produced for it.
/// Inputs are sandbox copies; the user's original is never touched.
struct PhotoItem: Identifiable {
    enum State: Equatable {
        case inspecting
        case ready
        case converting(Double)
        case done(ConversionProduct)
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .inspecting, .converting: return true
            default: return false
            }
        }
    }

    let id: UUID
    let sourceName: String
    let inputURL: URL

    init(id: UUID = UUID(), sourceName: String, inputURL: URL) {
        self.id = id
        self.sourceName = sourceName
        self.inputURL = inputURL
    }
    var classification: Classification?
    var sourceStyles = 0
    var sourcePortrait: Bool { details?.applePortrait == true }
    var hdrKind: String? {
        if details?.hdrKind == nil, details?.hdrParseError != nil { return "unknown" }
        return details?.hdrKind
    }
    var originalPaths: [String] = []
    var appleLiveMovieURL: URL?
    var appleLivePairError: String?
    var appleLivePolicy: AppleLivePhotoDefaultPolicy?
    var hasAppleLivePair: Bool { appleLiveMovieURL != nil && appleLivePairError == nil }
    var admission: OutputAdmission?
    var details: PhotoDetails?
    var thumbnail: CGImage?
    var motionPhoto: MotionPhotoInfo?
    /// Per-photo override of `ConversionConfig.motionPhotoDefaultMode`.
    var motionMode: MotionPhotoMode?
    var androidMotionOverride: AndroidMotionOptions?
    var androidPlan: AndroidMotionOutput?
    var androidRefusal: (options: AndroidMotionOptions, reason: String)?
    /// Per-photo override of the conversion options on the detail card
    /// (`nil` follows the global `LibraryModel.config`).
    var options: PhotoOptions?
    /// Huawei HDR / portrait inspection; `nil` for everything else.
    var huawei: HuaweiPhotoInfo?
    var policyReason: String?
    var plainSource: Bool { hdrKind != "lhdr" && hdrKind != "uhdr" }
    var state: State = .inspecting
    /// Keep the journal result until the asynchronous package check finishes.
    var restoringBundle: ConversionProduct?
    /// Editing the next request keeps the last finished file available.
    var previousProduct: ConversionProduct?
    var savedToPhotos = false

    enum PreviewState: Equatable { case none, rendering, ready, failed }
    /// Pre-conversion HDR preview: the core's Apple-mode output in the
    /// cache, shown until the real conversion replaces it.
    var previewURL: URL?
    var previewState: PreviewState = .none

    var isMotionPhoto: Bool { motionPhoto != nil }

    var product: ConversionProduct? {
        if case .done(let p) = state { return p }
        return nil
    }

    var isConvertible: Bool { admission != nil && policyReason == nil }
    var canConfigureOptions: Bool { details != nil && (admission?.unusable == nil || isMotionPhoto) }

    func effectiveConfig(_ defaults: ConversionConfig) -> ConversionConfig {
        var request = defaults.applying(options)
        if let appleLivePolicy { request.appleLivePhotoDefaultPolicy = appleLivePolicy }
        if let androidMotionOverride { request.androidMotion = androidMotionOverride }
        return request
    }

    func embeddedMode(_ request: ConversionConfig) -> MotionPhotoMode? {
        isMotionPhoto && !hasAppleLivePair ? request.effectiveMotionMode(motionMode) : nil
    }

    mutating func applyPolicy(_ defaults: ConversionConfig) {
        var request = effectiveConfig(defaults)
        if embeddedMode(request) == .android {
            // The embedded writer checks the original video and still together.
            // A static HDR export refusal (e.g. SDR JPEG) doesn't apply here.
            policyReason = androidRefusal?.options == request.androidMotion ? androidRefusal?.reason : nil
            return
        }
        let mode = hasAppleLivePair ? request.effectiveAppleLivePhotoMode : .stillOnly
        if hasAppleLivePair {
            request = request.livePhotoRequest(mode: mode, sourceStyles: sourceStyles, sourcePortrait: sourcePortrait)
        }
        policyReason = admission?.reason(for: request, liveMode: mode, sourceStyles: sourceStyles)
        #if os(macOS)
        if request.outputTarget == .appleHeic, request.applePhotographicStyles3,
           let backend = request.inferenceBackend, backend != "auto", admission?.unusable == nil {
            if huawei?.isHdr == true || huawei?.portraitReady == true {
                policyReason = "华为专用写入仅支持自动推理，请将摄影风格 3 改为自动。"
            } else if backend == "portable", mode == .appleLivePhoto || embeddedMode(request) == .livePhotoPair {
                policyReason = "Portable 仅处理静帧。请选择仅静帧或将摄影风格 3 改为自动。"
            }
        }
        #endif
    }

    var statusText: String {
        switch state {
        case .inspecting: return L("正在读取…")
        case .ready:
            if let policyReason { return L(String.LocalizationValue(policyReason)) }
            return isConvertible ? L("可转换") : ""
        case .converting(let p):
            // The fraction is banded by stage in the kit, so the label can
            // name the stage the way the Flutter app does.
            switch ConversionProgress.Phase(fraction: p) {
            case .extract: return L("解析元数据…")
            case .decode: return L("解码增益映射…")
            case .encode: return L("转换进度 \(Int(p * 100))%")
            case .assemble: return L("组装输出…")
            }
        case .done: return L("已完成")
        case .failed(let m): return L("失败：\(m)")
        }
    }

    var sourceFormat: String? {
        let jpeg = ["jpg", "jpeg"].contains((sourceName as NSString).pathExtension.lowercased())
        switch hdrKind {
        case "iso": return "ISO HDR HEIC"
        case "apple": return "Apple HDR"
        case "uhdr-jpeg": return "Ultra HDR JPEG"
        case "uhdr": return jpeg ? "Ultra HDR JPEG" : "ProXDR UHDR"
        case "lhdr": return "ProXDR LHDR"
        case "unknown": return L("HDR 解析失败")
        default: return details?.width == nil ? nil : (jpeg ? "SDR JPEG" : "SDR HEIC")
        }
    }

    var summaryText: String {
        var parts: [String] = []
        if huawei?.isHdr == true { parts.append(L("华为 HDR")) }
        else if let sourceFormat { parts.append(sourceFormat) }
        if hasAppleLivePair { parts.append(L("Apple 实况")) }
        else if isMotionPhoto { parts.append(L("动态照片")) }
        if motionPhoto?.isDualStream == true { parts.append(L("双码流")) }
        if sourcePortrait || classification?.modeKey == "portrait" || huawei?.portraitReady == true {
            parts.append(L("人像"))
        }
        if sourceStyles == 3 { parts.append(L("摄影风格 3")) }
        if sourceStyles == 2 { parts.append(L("摄影风格 2")) }
        if let mp = details?.megapixelsText { parts.append(mp) }
        return parts.joined(separator: " · ")
    }
}
