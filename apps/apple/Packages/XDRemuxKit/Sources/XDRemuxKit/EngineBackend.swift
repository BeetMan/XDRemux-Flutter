import Foundation
import XDRemuxModel

/// `XDRemuxEngine` as the model's `ConversionBackend`.
extension XDRemuxEngine: ConversionBackend {
    public func convert(input: String, output: String, config: RustConvertConfig,
                        progress: @escaping @Sendable (Double) -> Void) async throws -> ConversionOutcome {
        let report = try await convert(input: input, output: output, config: config) { p in
            progress(p.fraction)
        }
        return ConversionOutcome(success: report.success, mode: report.mode, family: report.family,
                                 edrScale: report.edrScale, gainMapMax: report.gainMapMax,
                                 errorMessage: report.errorMessage)
    }

    public func verifyOutput(path: String, styles: Bool, portrait: Bool) async throws -> Bool {
        guard try await verifyOutput(path: path) else { return false }
        if styles, !(try await verifyStylesOutput(path: path)) { return false }
        if portrait, !(try await verifyPortraitOutput(path: path)) { return false }
        return true
    }
}

extension XDRemuxEngine: Styles3Backend {}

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

    public var rows: [(label: String, value: String)] {
        var lines: [(String, String)] = []
        if let device = watermark?.device, !device.isEmpty {
            lines.append(("水印机型", device))
        }
        if let logo = watermark?.logo, !logo.isEmpty {
            lines.append(("水印标志", logo))
        }
        if let switches = watermark?.switches, !switches.isEmpty {
            let text = switches.map { "\($0.name) \($0.on == true ? "开" : "关")" }.joined(separator: "\n")
            lines.append(("水印开关", text))
        }
        if let madrid, let width = madrid.width, let height = madrid.height {
            lines.append(("madrid_image", "\(width) × \(height)"))
            var flags: [String] = []
            if let on = madrid.location { flags.append("location_enabled \(on ? "开" : "关")") }
            if let on = madrid.time { flags.append("time_enabled \(on ? "开" : "关")") }
            if let on = madrid.dark { flags.append("dark \(on ? "开" : "关")") }
            if !flags.isEmpty { lines.append(("madrid 开关", flags.joined(separator: "\n"))) }
        }
        if user == true { lines.append(("User", "有")) }
        for entry in entries ?? [] {
            lines.append((entry.name, Self.byteSize(entry.length ?? 0)))
        }
        return lines
    }

    private static func byteSize(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 { return String(format: "%.2f MB", Double(bytes) / 1024 / 1024) }
        if bytes >= 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return "\(bytes) B"
    }
}

/// Decoded `xdremux_inspect_photo_details` report. Keys follow
/// `xdremux/rust/src/photo_details.rs`; all fields are optional because Rust
/// omits what it could not read.
public struct PhotoDetails: Codable, Equatable, Sendable {
    public var success: Bool
    public var errorMessage: String?
    public var make: String?
    public var model: String?
    public var dateTime: String?
    public var exposureTime: String?
    public var fNumber: String?
    public var iso: String?
    public var focalLength: String?
    public var focalLength35mm: String?
    public var exposureBias: String?
    public var width: Int?
    public var height: Int?
    public var hdrKind: String?
    public var hdrParseError: String?
    public var edrScale: Double?
    public var gainMapMax: Double?
    public var applePhotographicStyles: Bool?
    public var applePortrait: Bool?
    /// Xiaomi private photo data. Absent when none of the checked fields exist.
    public var xiaomi: XiaomiPrivateInfo?

    public var dimensionsText: String? {
        guard let width, let height else { return nil }
        return "\(width) × \(height)"
    }

    /// "58.7 MP" for the list, where the exact pixel counts are noise; one
    /// decimal below 10 MP ("2.1 MP"), whole numbers above ("50 MP").
    public var megapixelsText: String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        let mp = Double(width) * Double(height) / 1_000_000
        return mp < 10 ? String(format: "%.1f MP", mp) : String(format: "%.0f MP", mp)
    }

    /// "f/1.8 · 1/120 s · ISO 100 · 5.6mm" from whatever EXIF is present.
    /// Rust already formats each value with its unit or prefix.
    public var exposureSummary: String? {
        let parts = [fNumber, exposureTime, iso, focalLength].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension XDRemuxEngine {
    /// `photoDetails(path:)` decoded into `PhotoDetails`.
    public func decodedPhotoDetails(path: String) async throws -> PhotoDetails {
        try await photoDetails(path: path).decode()
    }
}
