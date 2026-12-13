// macOS 系统层 HDR 探针（研究分支 research/hdr-regression-lab）。
//
// 对每个输入文件读取系统图像框架「看到」的内容：ImageIO 的类型、像素尺寸、
// 方向与色彩描述；HDR / ISO 增益映射辅助数据是否存在；Core Image 在
// expandToHDR 下的显示尺寸、内容余量（contentHeadroom）与平均光级；可选的
// 线性渲染峰值（EDR peak）。
//
// 用法：
//   swiftc -O tools/hdr-lab/macos_probe.swift -o /tmp/macos_probe
//   /tmp/macos_probe [--peak] <file> [<file> …]      # JSON 打到 stdout
//
// 只读文件，不写任何产物。

import Foundation
import CoreGraphics
import CoreImage
import ImageIO

func jsonSafe(_ value: Any?) -> Any {
    guard let value else { return NSNull() }
    switch value {
    case let number as NSNumber:
        return number
    case let string as String:
        return string
    case let array as [Any]:
        return array.map { jsonSafe($0) }
    case let dictionary as [AnyHashable: Any]:
        var out: [String: Any] = [:]
        for (key, item) in dictionary {
            out["\(key)"] = jsonSafe(item)
        }
        return out
    default:
        return "\(value)"
    }
}

func gainMapInfo(_ source: CGImageSource, _ type: CFString) -> [String: Any] {
    guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [AnyHashable: Any] else {
        return ["present": false]
    }
    var out: [String: Any] = ["present": true]
    if let data = info[kCGImageAuxiliaryDataInfoData] as? Data {
        out["dataBytes"] = data.count
    }
    if let description = info[kCGImageAuxiliaryDataInfoDataDescription] {
        out["description"] = jsonSafe(description)
    }
    if let metadata = info[kCGImageAuxiliaryDataInfoMetadata] {
        out["hasMetadata"] = true
        _ = metadata
    }
    return out
}

/// 线性扩展 sRGB 下渲染后的最大通道值；先缩放到 `--peak-max` 以内再渲染。
func edrPeak(_ image: CIImage, context: CIContext, maxSide: CGFloat) -> [String: Any] {
    let extent = image.extent
    guard extent.width.isFinite, extent.height.isFinite,
          extent.width > 0, extent.height > 0, !extent.isInfinite, !extent.isNull else {
        return ["error": "empty extent"]
    }
    let longest = max(extent.width, extent.height)
    let scale = longest > maxSide ? maxSide / longest : 1.0
    let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let width = Int(scaled.extent.width.rounded())
    let height = Int(scaled.extent.height.rounded())
    guard width > 0, height > 0 else { return ["error": "empty scaled extent"] }
    guard let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else {
        return ["error": "no extended linear sRGB colour space"]
    }
    var buffer = [Float](repeating: 0, count: width * height * 4)
    buffer.withUnsafeMutableBytes { raw in
        context.render(
            scaled,
            toBitmap: raw.baseAddress!,
            rowBytes: width * 16,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: .RGBAf,
            colorSpace: colorSpace
        )
    }
    var peak: Float = 0
    var sum: Double = 0
    var count = 0
    for index in stride(from: 0, to: buffer.count, by: 4) {
        for channel in 0..<3 {
            let value = buffer[index + channel]
            if value.isFinite {
                peak = max(peak, value)
                sum += Double(value)
                count += 1
            }
        }
    }
    return [
        "width": width,
        "height": height,
        "peak": Double(peak),
        "mean": count > 0 ? sum / Double(count) : 0,
    ]
}

func probe(_ path: URL, context: CIContext, wantPeak: Bool, peakMax: CGFloat) -> [String: Any] {
    var out: [String: Any] = ["file": path.lastPathComponent, "path": path.path]

    guard let source = CGImageSourceCreateWithURL(path as CFURL, nil) else {
        out["error"] = "CGImageSourceCreateWithURL failed"
        return out
    }
    out["typeIdentifier"] = CGImageSourceGetType(source) as String? ?? NSNull()
    out["imageCount"] = CGImageSourceGetCount(source)

    if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [AnyHashable: Any] {
        var summary: [String: Any] = [:]
        for key in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight,
                    kCGImagePropertyOrientation, kCGImagePropertyDepth,
                    kCGImagePropertyColorModel, kCGImagePropertyProfileName] {
            if let value = properties[key] {
                summary["\(key)"] = jsonSafe(value)
            }
        }
        out["properties"] = summary
    }

    out["hdrGainMap"] = gainMapInfo(source, kCGImageAuxiliaryDataTypeHDRGainMap)
    out["isoGainMap"] = gainMapInfo(source, kCGImageAuxiliaryDataTypeISOGainMap)

    let expanded = CIImage(contentsOf: path, options: [
        .expandToHDR: true,
        .applyOrientationProperty: true,
    ])
    let plain = CIImage(contentsOf: path, options: [.applyOrientationProperty: true])

    if let expanded {
        var ci: [String: Any] = [
            "width": Int(expanded.extent.width.rounded()),
            "height": Int(expanded.extent.height.rounded()),
            "contentHeadroom": Double(expanded.contentHeadroom),
            "contentAverageLightLevel": Double(expanded.contentAverageLightLevel),
        ]
        if let plain {
            ci["plainContentHeadroom"] = Double(plain.contentHeadroom)
        }
        if let stats = context.calculateHDRStats(for: expanded) {
            ci["statsContentHeadroom"] = Double(stats.contentHeadroom)
            ci["statsContentAverageLightLevel"] = Double(stats.contentAverageLightLevel)
        }
        if wantPeak {
            ci["edrPeak"] = edrPeak(expanded, context: context, maxSide: peakMax)
        }
        out["coreImage"] = ci
    } else {
        out["coreImageError"] = "CIImage(contentsOf:) returned nil"
    }

    return out
}

var arguments = Array(CommandLine.arguments.dropFirst())
var wantPeak = false
var peakMax: CGFloat = 1024
var files: [String] = []
while let argument = arguments.first {
    arguments.removeFirst()
    switch argument {
    case "--peak":
        wantPeak = true
    case "--peak-max":
        if let next = arguments.first, let value = Double(next) {
            arguments.removeFirst()
            peakMax = CGFloat(value)
        }
    default:
        files.append(argument)
    }
}

guard !files.isEmpty else {
    FileHandle.standardError.write("usage: macos_probe [--peak] [--peak-max N] <file> …\n".data(using: .utf8)!)
    exit(2)
}

let context = CIContext(options: [.cacheIntermediates: false])
var results: [[String: Any]] = []
for file in files {
    let url = URL(fileURLWithPath: file)
    results.append(probe(url, context: context, wantPeak: wantPeak, peakMax: peakMax))
}

let payload: [String: Any] = [
    "system": ProcessInfo.processInfo.operatingSystemVersionString,
    "results": results,
]
let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
FileHandle.standardOutput.write(data)
FileHandle.standardOutput.write("\n".data(using: .utf8)!)
