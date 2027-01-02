import Foundation
import XDRemuxCoreC
import XDRemuxModel

/// Resource decisions for a single-file Android Motion Photo.
public struct AndroidMotionReceipt: Codable, Equatable, Sendable {
    public var target: String
    public var effectiveTarget: String
    public var layout: String
    public var requiresFallbackConfirmation: Bool
    public var vivoImageTime: Int?
    public var sourceKind: String
    public var presentationTimestampUs: Int64?
    public var presentationSource: String?
    public var videoBytes: Int
    public var videoMime: String
    public var jpegGainMap: Bool?
    public var omittedResources: [String]

    func output(for request: AndroidMotionOptions, container: String?, lossy: Bool?,
                quality: Int?) -> AndroidMotionOutput? {
        guard target == request.target.rawValue, let effective = AndroidMotionTarget(rawValue: effectiveTarget),
              let format = container.flatMap(OutputContainer.init), let lossy else { return nil }
        return AndroidMotionOutput(request: request, effectiveTarget: effective, layout: layout,
                                   container: format, lossy: lossy, jpegGainMap: jpegGainMap,
                                   jpegQuality: lossy ? quality : nil,
                                   omittedResources: omittedResources,
                                   requiresFallbackConfirmation: requiresFallbackConfirmation,
                                   vivoImageTime: vivoImageTime, presentationTimestampUs: presentationTimestampUs,
                                   videoBytes: videoBytes)
    }
}

/// `xdremux_convert_pipeline` report (keys from `xdremux/rust/src/pipeline.rs`).
public struct PipelineReport: Decodable, Equatable, Sendable {
    public var success: Bool
    public var container: String?
    public var lossy: Bool?
    public var jpegQuality: Int?
    public var stage: String?
    public var cancelled: Bool?
    public var errorMessage: String?
    public var mode: String?
    public var family: String?
    public var edrScale: Double?
    public var gainMapMax: Double?
    public var outputValid: Bool?
    public var verified: [String]?
    public var styles3Applied: Bool?
    public var styles3Inference: String?
    public var styles3Mode: String?
    public var styles3PeopleCount: Int?
    public var styles3InstanceKeys: [String]?
    public var grainSeed: UInt64?
    public var motion: AndroidMotionReceipt?
}

/// `xdremux_plan_output` report.
/// Each entry is nil when the core accepts that output for this source.
public struct OutputAdmission: Codable, Equatable, Sendable {
    public var unusable: String?
    public var oppo, apple, styles2, styles3, portrait, jpeg: String?

    public func reason(for config: ConversionConfig, liveMode: AppleLivePhotoMode = .stillOnly,
                       sourceStyles: Int = 0) -> String? {
        if let unusable { return unusable }
        if liveMode == .googleHeic || (liveMode == .appleLivePhoto && !config.needsAppleLiveEdits) { return nil }
        if liveMode == .googleJpeg { return jpeg }
        switch config.outputTarget {
        case .oppoHeic: return config.oppoCompatibility == .off ? apple : oppo
        case .hdrJpeg: return jpeg
        case .appleHeic:
            if config.applePortrait { return portrait }
            // A Portable redo reuses the existing style graph after a plain ISO export.
            if config.usesPortableStyles3 && sourceStyles >= 3 { return apple }
            if config.applePhotographicStyles3 { return styles3 }
            if config.applePhotographicStyles { return styles2 }
            return apple
        }
    }
}

public struct OutputPlan: Decodable, Equatable, Sendable {
    public struct ClassificationInfo: Decodable, Equatable, Sendable {
        public var modeKey: String?
        public var folderName: String?
        public var status: String?
        public var hdrKind: String?
        public var family: String?
    }
    /// Mirrors the Huawei inspection the policy was computed from.
    public struct HuaweiInfo: Decodable, Equatable, Sendable {
        public var isHdr: Bool
        public var hasXtstyle: Bool?
        public var portraitReady: Bool?
    }
    public struct Policy: Decodable, Equatable, Sendable {
        public var admitted: Bool
        public var reason: String?
    }
    public struct Output: Decodable, Equatable, Sendable {
        public var container: String?
        public var lossy: Bool?
        public var fileName: String
        public var captureModeFolder: String?
        public var outputModeFolder: String?
    }

    public var success: Bool
    public var errorMessage: String?
    public var inputName: String?
    var admissionOptions: OutputAdmission?
    public var refusalKind: String?
    public var convertible: Bool?
    public var convertError: String?
    public var classification: ClassificationInfo?
    public var huawei: HuaweiInfo?
    public var isMotionPhoto: Bool?
    public var policy: Policy?
    public var output: Output?
    public var motion: AndroidMotionReceipt?
}

extension XDRemuxEngine {
    /// The front-end config as the JSON the core's pipeline reads (the
    /// Dart / Swift `ConversionConfig` keys).
    static func configJSON(_ config: ConversionConfig, encoders: HEVCEncoders = XDRemuxEngine.hevcEncoders) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var request = config
        if !encoders.heifDecoders.contains(request.heifDecoder) {
            request.heifDecoder = "rust"
        }
        if request.outputTarget != .appleHeic {
            request.applePhotographicStyles = false
            request.applePhotographicStyles3 = false
            request.applePortrait = false
        }
        let data = try encoder.encode(request)
        // The core takes the encoder by name (`hevcEncoder`); the setting is
        // a Bool, so translate it here. No key means the core's default.
        let name = encoders.name(systemEncoder: config.hardwareEncode)
        guard name != nil || config.allowLossy == true || config.allowMotionFallback == true || config.grainSourceName != nil,
              var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(decoding: data, as: UTF8.self)
        }
        object["hevcEncoder"] = name
        if config.allowLossy == true { object["allowLossy"] = true }
        if config.allowMotionFallback == true { object["allowMotionFallback"] = true }
        if let original = config.grainSourceName { object["grainSourceName"] = original }
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    /// `xdremux_convert_pipeline`: convert + verify (+ Styles 3) in one core
    /// call. Cancellation works like `convert(input:output:config:)`.
    public func convertPipeline(
        input: String,
        output: String,
        config: ConversionConfig,
        pollInterval: Duration = .milliseconds(100),
        progress: (@Sendable (ConversionProgress) -> Void)? = nil
    ) async throws -> PipelineReport {
        let json = try Self.configJSON(config)
        let handle = xdremux_progress_begin()
        defer { xdremux_progress_end(handle) }
        let poller: Task<Void, Never>? = progress.map { report in
            Task.detached {
                while !Task.isCancelled {
                    report(Self.readProgress(handle))
                    try? await Task.sleep(for: pollInterval)
                }
            }
        }
        defer { poller?.cancel() }
        let report: PipelineReport = try await withTaskCancellationHandler {
            try await runOnQueue {
                try withCPath(input) { cin in
                    try withCPath(output) { cout in
                        try withCPath(json) { cfg in
                            try JSONReport(consuming: RustString(taking: xdremux_convert_pipeline(cin, cout, cfg, handle)))
                        }
                    }
                }
            }.decode()
        } onCancel: {
            xdremux_progress_cancel(handle)
        }
        if Task.isCancelled || report.cancelled == true { throw CancellationError() }
        return report
    }

    /// `xdremux_plan_output`: read-only plan for one input.
    public func planOutput(path: String, config: ConversionConfig) async throws -> OutputPlan {
        try await readPlan(path: path, json: Self.configJSON(config))
    }

    /// Ask the read-only planner which confirmations a single file needs.
    public func planAndroidMotion(path: String, config: ConversionConfig) async throws -> AndroidMotionOutput {
        var probe = config.conversionRequest(motion: .android)
        probe.allowLossy = probe.androidMotion.format == .jpeg
        probe.allowMotionFallback = true
        let plan = try await planOutput(path: path, config: probe)
        guard plan.success, plan.convertible == true,
              let output = plan.motion?.output(for: probe.androidMotion, container: plan.output?.container,
                                               lossy: plan.output?.lossy, quality: probe.jpegQuality) else {
            throw XDRemuxError.coreFailure(message: plan.convertError ?? plan.errorMessage)
        }
        return output
    }

    public func outputAdmission(path: String) async throws -> OutputAdmission {
        let plan = try await readPlan(path: path, json: #"{"includeAdmissionOptions":true}"#)
        guard plan.success, var options = plan.admissionOptions else {
            throw XDRemuxError.coreFailure(message: plan.errorMessage)
        }
        if plan.refusalKind == "unusable" { options.unusable = plan.convertError }
        return options
    }

    private func readPlan(path: String, json: String) async throws -> OutputPlan {
        try await runOnQueue {
            try withCPath(path) { p in
                try withCPath(json) { cfg in
                    try JSONReport(consuming: RustString(taking: xdremux_plan_output(p, cfg)))
                }
            }
        }.decode()
    }
}

extension XDRemuxEngine: PipelineBackend {
    public func runPipeline(input: String, output: String, config: ConversionConfig,
                            progress: @escaping @Sendable (Double) -> Void) async throws -> PipelineOutcome {
        // The core picks the HEVC encoder itself (`hevcEncoder` in the config).
        let r = try await convertPipeline(input: input, output: output, config: config) { progress($0.fraction) }
        return PipelineOutcome(success: r.success, stage: r.stage ?? "", cancelled: r.cancelled ?? false,
                               errorMessage: r.errorMessage,
                               outcome: ConversionOutcome(success: r.success, mode: r.mode, family: r.family,
                                                          edrScale: r.edrScale ?? 0, gainMapMax: r.gainMapMax ?? 0,
                                                          errorMessage: r.errorMessage, styles3Inference: r.styles3Inference,
                                                          styles3Mode: r.styles3Mode,
                                                          androidMotion: r.motion?.output(
                                                            for: config.androidMotion, container: r.container,
                                                            lossy: r.lossy, quality: r.jpegQuality)),
                               outputValid: r.outputValid, styles3Applied: r.styles3Applied ?? false)
    }
}
