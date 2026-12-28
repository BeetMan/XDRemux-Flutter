import Foundation

public enum AndroidMotionTarget: String, Codable, CaseIterable, Sendable {
    case standard = "android-standard"
    case oppo, xiaomi, vivo, samsung, huawei, honor
}

public enum MotionFormat: String, Codable, CaseIterable, Sendable {
    case source, jpeg, heic
}

/// The gallery and still container are independent of the still-image preset.
public struct AndroidMotionOptions: Codable, Equatable, Sendable {
    public var target: AndroidMotionTarget
    public var format: MotionFormat

    enum CodingKeys: String, CodingKey {
        case target = "androidMotionTarget", format = "motionFormat"
    }

    public init(target: AndroidMotionTarget = .standard, format: MotionFormat = .source) {
        self.target = target
        self.format = format
    }
}

/// The plan and the published file use the same receipt fields. The flat
/// keys also match completedAndroidMotion in Flutter checkpoints.
public struct AndroidMotionOutput: Codable, Equatable, Sendable {
    public let androidMotionTarget: AndroidMotionTarget
    public let motionFormat: MotionFormat
    public let effectiveTarget: AndroidMotionTarget
    public let layout: String?
    public let container: OutputContainer
    public let lossy: Bool
    public let jpegGainMap: Bool?
    public var jpegQuality: Int?
    public let omittedResources: [String]
    public let requiresFallbackConfirmation: Bool?
    public let vivoImageTime: Int?
    public let presentationTimestampUs: Int64?
    public let videoBytes: Int?

    public var request: AndroidMotionOptions {
        AndroidMotionOptions(target: androidMotionTarget, format: motionFormat)
    }

    public init(request: AndroidMotionOptions, effectiveTarget: AndroidMotionTarget, layout: String,
                container: OutputContainer, lossy: Bool, jpegGainMap: Bool? = nil, jpegQuality: Int? = nil,
                omittedResources: [String] = [], requiresFallbackConfirmation: Bool = false,
                vivoImageTime: Int? = nil, presentationTimestampUs: Int64? = nil, videoBytes: Int? = nil) {
        self.androidMotionTarget = request.target
        self.motionFormat = request.format
        self.effectiveTarget = effectiveTarget
        self.layout = layout
        self.container = container
        self.lossy = lossy
        self.jpegGainMap = jpegGainMap
        self.jpegQuality = jpegQuality
        self.omittedResources = omittedResources
        self.requiresFallbackConfirmation = requiresFallbackConfirmation
        self.vivoImageTime = vivoImageTime
        self.presentationTimestampUs = presentationTimestampUs
        self.videoBytes = videoBytes
    }
}

extension ConversionConfig {
    public var androidMotion: AndroidMotionOptions {
        get {
            AndroidMotionOptions(target: androidMotionTarget.flatMap(AndroidMotionTarget.init) ?? .standard,
                                 format: motionFormat.flatMap(MotionFormat.init) ?? .source)
        }
        set {
            androidMotionTarget = newValue.target.rawValue
            motionFormat = newValue.format.rawValue
        }
    }
}
