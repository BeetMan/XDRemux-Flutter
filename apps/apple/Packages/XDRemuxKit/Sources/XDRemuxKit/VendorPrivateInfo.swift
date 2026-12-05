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

extension PhotoDetails {
    /// Private-tail sections in display order. Empty when the file has none.
    public var privateVendorBlocks: [PrivateVendorBlock] {
        var blocks: [PrivateVendorBlock] = []
        if let oppo {
            let rows = oppo.rows()
            if !rows.isEmpty {
                blocks.append(PrivateVendorBlock(brand: "oppo", title: "OPPO 私有数据", rows: rows))
            }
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

    private func filterRows() -> [PrivateVendorRow] {
        guard let filter else { return [] }
        var rows: [PrivateVendorRow] = []
        if filter.enabled == false {
            rows.append(PrivateVendorRow(label: "滤镜", value: "未启用"))
        } else {
            var parts = [filter.lut ?? "未记录名称"]
            if let intensity = filter.intensity { parts.append("强度 \(plain(intensity))") }
            if filter.softLight == true { parts.append("柔光") }
            if filter.palette == true { parts.append("调色盘") }
            rows.append(PrivateVendorRow(label: "滤镜", value: parts.joined(separator: "，")))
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
