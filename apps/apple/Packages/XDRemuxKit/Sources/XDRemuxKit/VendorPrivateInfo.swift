import Foundation

/// One brand's private photo info, already turned into display rows.
/// The details screen lists these blocks and does not special-case a brand.
public struct PrivateVendorBlock: Identifiable, Equatable, Sendable {
    public var id: String { brand }
    /// Stable id, such as `oppo`. A later brand is another block, not a new layout.
    public var brand: String
    public var title: String
    public var rows: [PrivateVendorRow]

    public init(brand: String, title: String, rows: [PrivateVendorRow]) {
        self.brand = brand
        self.title = title
        self.rows = rows
    }
}

public struct PrivateVendorRow: Identifiable, Equatable, Sendable {
    public var id: String { label }
    public var label: String
    public var value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

public struct ApplePrivateMetadata: Codable, Equatable, Sendable {
    public var version, colorTemperature, focusPosition, afConfidence: Int?
    public var aeStable, afStable: Bool?
    public var signalToNoiseRatio, hdrHeadroom, hdrGain: Double?
    public var photoIdentifier, contentIdentifier: String?
}

extension PhotoDetails {
    /// Private-data sections in display order, one per recognized brand.
    /// Empty when the file has none.
    public var privateVendorBlocks: [PrivateVendorBlock] {
        var blocks: [PrivateVendorBlock] = []
        if let oppo {
            let rows = oppo.rows()
            if !rows.isEmpty {
                blocks.append(PrivateVendorBlock(brand: "oppo", title: "OPPO 私有数据", rows: rows))
            }
        }
        if let xiaomi {
            let rows = xiaomi.rows()
            if !rows.isEmpty {
                blocks.append(PrivateVendorBlock(brand: "xiaomi", title: "小米私有数据", rows: rows))
            }
        }
        if apple != nil || applePhotographicStyles == true || applePortrait == true {
            var rows: [PrivateVendorRow] = []
            func add(_ label: String, _ value: String?) {
                if let value { rows.append(.init(label: label, value: value)) }
            }
            func decimal(_ value: Double?) -> String? { value.map { String(format: "%.3f", $0) } }
            add("MakerNote 版本", apple?.version.map(String.init))
            add("色温", apple?.colorTemperature.map { "\($0) K" })
            add("自动曝光稳定", apple?.aeStable.map(String.init))
            add("自动对焦稳定", apple?.afStable.map(String.init))
            add("对焦位置", apple?.focusPosition.map(String.init))
            add("对焦置信度", apple?.afConfidence.map(String.init))
            add("信噪比", decimal(apple?.signalToNoiseRatio))
            add("HDRHeadroom (33)", decimal(apple?.hdrHeadroom))
            add("HDRGain (48)", decimal(apple?.hdrGain))
            add("照片标识", apple?.photoIdentifier)
            add("内容标识", apple?.contentIdentifier)
            if applePhotographicStyles == true { add("摄影风格数据", "已检测到") }
            if applePortrait == true { add("人像数据", "已检测到") }
            if !rows.isEmpty { blocks.append(.init(brand: "apple", title: "苹果私有数据", rows: rows)) }
        }
        return blocks
    }
}

/// The `oppo` object of `xdremux_inspect_photo_details`. Missing keys are
/// omitted from the rows, matching the Flutter details sheet.
public struct OppoPrivateTail: Codable, Equatable, Sendable {
    public var device: String?
    public var entries: [OppoTailEntry]?
    public var watermark: OppoWatermark?
    public var filter: OppoFilter?
    /// Present on Gallery-edited `wtmk` JPEGs. `filter` is then the retained
    /// capture baseline, while `galleryEdit.current` is the displayed edit.
    public var galleryEdit: OppoGalleryEdit?
    public var portrait: OppoPortrait?
    public var sourceImage: OppoPixelSize?

    public func rows() -> [PrivateVendorRow] {
        var rows: [PrivateVendorRow] = []
        if let device {
            rows.append(PrivateVendorRow(label: "水印机型", value: device))
        }
        rows.append(contentsOf: watermarkRows())
        rows.append(contentsOf: filterRows())
        if let portrait = portraitRow() { rows.append(portrait) }
        if let sourceImage, let width = sourceImage.width, let height = sourceImage.height {
            rows.append(PrivateVendorRow(label: "未处理原图", value: "\(plain(width)) × \(plain(height))"))
        }
        let listed = entries ?? []
        if !listed.isEmpty {
            let total = listed.reduce(0) { $0 + ($1.length ?? 0) }
            rows.append(PrivateVendorRow(
                label: "尾部条目",
                value: "\(listed.count) 项，共 \(byteSize(total))"
            ))
            rows.append(PrivateVendorRow(
                label: "条目清单",
                value: listed.map { "\($0.name) (\(byteSize($0.length ?? 0)))" }.joined(separator: "\n")
            ))
        }
        return rows
    }

    private func watermarkRows() -> [PrivateVendorRow] {
        guard let watermark else { return [] }
        switch watermark.kind {
        case "png":
            let size: String
            if let width = watermark.width, let height = watermark.height {
                size = " \(plain(width)) × \(plain(height))"
            } else {
                size = ""
            }
            return [PrivateVendorRow(label: "水印", value: "PNG 叠加层\(size)")]
        case "frame":
            var rows = [PrivateVendorRow(label: "水印", value: "烘焙边框")]
            if let style = watermark.style {
                rows.append(PrivateVendorRow(label: "水印样式", value: style))
            }
            if let picture = watermark.picture, let margins = watermark.margins,
               let width = picture.width, let height = picture.height,
               let left = margins.left, let top = margins.top,
               let right = margins.right, let bottom = margins.bottom {
                rows.append(PrivateVendorRow(
                    label: "边框内画面",
                    value: "\(plain(width)) × \(plain(height))，边框 左 \(plain(left)) 上 \(plain(top)) 右 \(plain(right)) 下 \(plain(bottom))"
                ))
            }
            return rows
        case "unknown":
            return [PrivateVendorRow(label: "水印", value: "有水印条目，类型未识别")]
        default:
            return [PrivateVendorRow(label: "水印", value: "无")]
        }
    }

    private func filterRecipe(_ filter: OppoFilter) -> String {
        if filter.enabled == false { return "未启用" }
        var parts = [filter.lut ?? "未记录名称"]
        if let intensity = filter.intensity { parts.append("强度 \(plain(intensity))") }
        if filter.softLight == true { parts.append("柔光") }
        if filter.palette == true { parts.append("调色盘") }
        return parts.joined(separator: "，")
    }

    private func filterRows() -> [PrivateVendorRow] {
        let displayFilter: OppoFilter?
        if let galleryEdit {
            guard let current = galleryEdit.current else {
                var rows = [PrivateVendorRow(
                    label: "图库当前滤镜",
                    value: galleryEdit.error == nil ? "未记录当前参数" : "工程数据不可读，当前滤镜未知"
                )]
                if let filter {
                    rows.append(PrivateVendorRow(label: "拍摄基线", value: filterRecipe(filter)))
                }
                return rows
            }
            displayFilter = current
        } else {
            displayFilter = filter
        }
        guard let filter = displayFilter else { return [] }
        var rows: [PrivateVendorRow] = []
        rows.append(PrivateVendorRow(label: "滤镜", value: filterRecipe(filter)))
        if galleryEdit?.current != nil, let baseline = self.filter {
            rows.append(PrivateVendorRow(label: "拍摄基线", value: filterRecipe(baseline)))
        }
        var scene: [String] = []
        if let temperature = filter.colorTemperature { scene.append("色温 \(trimNumber(temperature))") }
        if let lux = filter.luxIndex { scene.append("照度指数 \(trimNumber(lux))") }
        if !scene.isEmpty {
            rows.append(PrivateVendorRow(label: "拍摄时的光线", value: scene.joined(separator: "，")))
        }
        if let mode = filter.captureMode {
            rows.append(PrivateVendorRow(label: "相机记录的模式", value: mode))
        }
        if let orientation = filter.sourceOrientation {
            var parts = ["\(plain(orientation))°"]
            if filter.mirrored == true { parts.append("成片左右镜像") }
            rows.append(PrivateVendorRow(label: "原图方向", value: parts.joined(separator: "，")))
        }
        if let version = filter.version {
            rows.append(PrivateVendorRow(label: "滤镜数据版本", value: String(format: "%.1f", version)))
        }
        return rows
    }

    private func portraitRow() -> PrivateVendorRow? {
        guard let portrait, let camera = portrait.camera else { return nil }
        let front = camera == "front"
        var parts: [String] = [front ? "前置" : "后摄"]
        if let width = portrait.depthWidth, let height = portrait.depthHeight {
            parts[0] += " \(plain(width)) × \(plain(height))"
        }
        if let aperture = portrait.fNumber {
            parts.append("虚化光圈 f/\(trimNumber(aperture))")
        }
        if let faces = portrait.faceCount, faces > 0 {
            parts.append("\(plain(faces)) 张人脸")
        }
        if portrait.mirrored == true { parts.append("成片左右镜像") }
        return PrivateVendorRow(label: "人像景深", value: parts.joined(separator: "，"))
    }
}

public struct OppoTailEntry: Codable, Equatable, Sendable {
    public var name: String
    public var length: Int?
}

public struct OppoWatermark: Codable, Equatable, Sendable {
    public var kind: String?
    public var style: String?
    public var width: Double?
    public var height: Double?
    public var picture: OppoPixelSize?
    public var margins: OppoMargins?
}

public struct OppoPixelSize: Codable, Equatable, Sendable {
    public var x: Double?
    public var y: Double?
    public var width: Double?
    public var height: Double?
}

public struct OppoMargins: Codable, Equatable, Sendable {
    public var left: Double?
    public var top: Double?
    public var right: Double?
    public var bottom: Double?
}

public struct OppoFilter: Codable, Equatable, Sendable {
    public var enabled: Bool?
    public var lut: String?
    public var intensity: Double?
    public var softLight: Bool?
    public var palette: Bool?
    public var colorTemperature: Double?
    public var luxIndex: Double?
    public var saturation: Double?
    public var tone: Double?
    public var captureMode: String?
    public var sourceOrientation: Double?
    public var mirrored: Bool?
    public var version: Double?
}

public struct OppoGallerySaveOption: Codable, Equatable, Sendable {
    public var qualityValue: Double?
    public var sizeGradeValue: Double?
    public var customLongSide: Double?
}

/// Gallery `edit.project.config` state. `current` has the same shape as the
/// capture `filter` block, with the saved edit overlaid on capture metadata.
/// Malformed/unsupported projects set `error` and omit `current`.
public struct OppoGalleryEdit: Codable, Equatable, Sendable {
    public var footerTag: String?
    public var effectName: String?
    public var effectVersion: Double?
    public var current: OppoFilter?
    public var strength: Double?
    public var paletteAlgoUsed: Bool?
    public var portraitMaskUsed: Bool?
    public var lutType: Double?
    public var hasContentEdit: Bool?
    public var saveOption: OppoGallerySaveOption?
    public var error: String?
}

public struct OppoPortrait: Codable, Equatable, Sendable {
    public var camera: String?
    public var depthWidth: Double?
    public var depthHeight: Double?
    public var fNumber: Double?
    public var faceCount: Double?
    public var mirrored: Bool?
}

private func plain(_ value: Double) -> String {
    if value.rounded() == value, value >= Double(Int.min), value <= Double(Int.max) {
        return String(Int(value))
    }
    return trimNumber(value)
}

private func trimNumber(_ value: Double) -> String {
    let text = String(format: "%.2f", value)
    if let dot = text.firstIndex(of: ".") {
        var end = text.endIndex
        while end > dot && text[text.index(before: end)] == "0" { end = text.index(before: end) }
        if end > dot && text[text.index(before: end)] == "." { end = text.index(before: end) }
        return String(text[..<end])
    }
    return text
}

private func byteSize(_ bytes: Int) -> String {
    if bytes >= 1024 * 1024 {
        return String(format: "%.2f MB", Double(bytes) / (1024 * 1024))
    }
    if bytes >= 1024 {
        return String(format: "%.1f KB", Double(bytes) / 1024)
    }
    return "\(bytes) B"
}

// MARK: - Xiaomi

/// One `entries` item (name and length) or one watermark switch (`on` set,
/// length absent). Not the MakerNote object: that one has a length and no name.
public struct XiaomiNamedValue: Codable, Equatable, Sendable {
    public var name: String
    public var length: Int?
    public var on: Bool?
}

/// Opaque MakerNote. The core sends only `length`. The display name is the
/// `MakerNote` entry, so a missing `name` here must not fail the whole report.
public struct XiaomiMakerNote: Codable, Equatable, Sendable {
    public var length: Int?
}

public struct XiaomiWatermark: Codable, Equatable, Sendable {
    public var device: String?
    public var logo: String?
    public var switches: [XiaomiNamedValue]?
}

/// `madrid_image` size and the three switches whose values were checked.
public struct XiaomiMadrid: Codable, Equatable, Sendable {
    public var width: Int?
    public var height: Int?
    public var location: Bool?
    public var time: Bool?
    public var dark: Bool?
}

/// Checked Xiaomi fields. Opaque blobs stay in `entries` as a name and a length.
public struct XiaomiPrivateInfo: Codable, Equatable, Sendable {
    public var makerNote: XiaomiMakerNote?
    public var watermark: XiaomiWatermark?
    public var madrid: XiaomiMadrid?
    public var user: Bool?
    public var entries: [XiaomiNamedValue]?

    public func rows() -> [PrivateVendorRow] {
        var rows: [PrivateVendorRow] = []
        func add(_ label: String, _ value: String) { rows.append(PrivateVendorRow(label: label, value: value)) }
        if let device = watermark?.device, !device.isEmpty { add("水印机型", device) }
        if let logo = watermark?.logo, !logo.isEmpty { add("水印标志", logo) }
        if let switches = watermark?.switches, !switches.isEmpty {
            add("水印开关", switches.map { "\($0.name) \($0.on == true ? "开" : "关")" }.joined(separator: "\n"))
        }
        if let madrid, let width = madrid.width, let height = madrid.height {
            add("madrid_image", "\(width) × \(height)")
            var flags: [String] = []
            if let on = madrid.location { flags.append("location_enabled \(on ? "开" : "关")") }
            if let on = madrid.time { flags.append("time_enabled \(on ? "开" : "关")") }
            if let on = madrid.dark { flags.append("dark \(on ? "开" : "关")") }
            if !flags.isEmpty { add("madrid 开关", flags.joined(separator: "\n")) }
        }
        if user == true { add("User", "有") }
        for entry in entries ?? [] { add(entry.name, byteSize(entry.length ?? 0)) }
        return rows
    }
}
