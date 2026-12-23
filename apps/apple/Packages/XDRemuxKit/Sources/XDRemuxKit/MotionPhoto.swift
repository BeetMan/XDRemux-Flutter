import Foundation
import XDRemuxCoreC
import XDRemuxModel

/// Decoded `xdremux_motion_photo_inspect` report (keys from
/// `xdremux/rust/src/motion_photo.rs`). Only the fields the app shows are
/// modelled; `raw` keeps the full report for diagnostics.
public struct MotionPhotoReport: Decodable, Equatable, Sendable {
    public var isMotionPhoto: Bool
    public var errorMessage: String?
    public var sourceKind: String?
    public var isDualStream: Bool?
    public var stillStart: Int?
    public var stillEnd: Int?
    public var videoStart: Int?
    public var videoEnd: Int?
    public var presentationTimestampUs: Int?
    public var videoWidth: Int?
    public var videoHeight: Int?
    public var durationMs: Int?
    public var fps: Double?
    public var frameCount: Int?
    public var videoCodec: String?
    public var hasAudio: Bool?
    public var audioCodec: String?

    public var videoBytes: Int? {
        guard let videoStart, let videoEnd else { return nil }
        return videoEnd - videoStart
    }

    var info: MotionPhotoInfo? {
        guard isMotionPhoto else { return nil }
        return MotionPhotoInfo(sourceKind: sourceKind ?? "motionPhoto", isDualStream: isDualStream ?? false,
                               durationMs: durationMs, videoWidth: videoWidth, videoHeight: videoHeight, hasAudio: hasAudio)
    }
}

struct LivePhotoReport: Decodable {
    var success: Bool
    var errorMessage: String?
    var stillPath: String?
    var videoPath: String?
    var contentIdentifier: String?
    /// `xdremux_publish_live_photo_pair` without replace found a file there.
    var targetExists: Bool?
}

struct SplitReport: Decodable {
    var success: Bool
    var errorMessage: String?
    var stillPath: String?
    var videoPath: String?
    var primaryVideoPath: String?
}

extension XDRemuxEngine {
    /// `xdremux_motion_photo_inspect`.
    public func motionPhotoReport(path: String) async throws -> MotionPhotoReport {
        try await photoReport(path: path) { xdremux_motion_photo_inspect($0) }.decode()
    }

    /// `xdremux_make_live_photo`: `<stem>.heic` + `<stem>.mov` into `outputDirectory`.
    public func makeLivePhotoFiles(source: String, still: String, outputDirectory: String) async throws -> LivePhotoFiles {
        let report: LivePhotoReport = try await withCPaths(source, still, outputDirectory) { s, t, o in
            try JSONReport(consuming: RustString(taking: xdremux_make_live_photo(s, t, o)))
        }.decode()
        guard report.success, let stillPath = report.stillPath, let videoPath = report.videoPath else {
            throw XDRemuxError.coreFailure(message: report.errorMessage)
        }
        return LivePhotoFiles(stillPath: stillPath, videoPath: videoPath, contentIdentifier: report.contentIdentifier)
    }

    /// `xdremux_publish_live_photo_pair`: copies a composed pair to `toStill` +
    /// `toVideo`, replacing files there when `replace` is true. Without it an
    /// existing file throws `LivePhotoTargetExists` when rollback completed
    /// and left the destination untouched. The core reads the copies back and
    /// checks them before reporting success; on failure it removes what it
    /// wrote and restores what it replaced.
    public func publishLivePhotoPairFiles(still: String, video: String, toStill: String, toVideo: String,
                                          replace: Bool) async throws -> LivePhotoFiles {
        let report: LivePhotoReport = try await runOnQueue {
            try withCPath(still) { s in
                try withCPath(video) { v in
                    try withCPath(toStill) { o in
                        try withCPath(toVideo) { m in
                            try JSONReport(consuming: RustString(taking:
                                xdremux_publish_live_photo_pair(s, v, o, m, replace ? 1 : 0)))
                        }
                    }
                }
            }
        }.decode()
        if report.targetExists == true {
            throw LivePhotoTargetExists(message: report.errorMessage ?? "\(toStill) already exists")
        }
        guard report.success, let stillPath = report.stillPath, let videoPath = report.videoPath else {
            throw XDRemuxError.coreFailure(message: report.errorMessage)
        }
        return LivePhotoFiles(stillPath: stillPath, videoPath: videoPath, contentIdentifier: report.contentIdentifier)
    }

    /// `xdremux_live_photo_pair_valid`.
    public func livePhotoPairValid(still: String, video: String) async throws -> Bool {
        try await runOnQueue {
            withCPath(still) { s in withCPath(video) { v in xdremux_live_photo_pair_valid(s, v) != 0 } }
        }
    }

    /// `xdremux_live_photo_bundle_valid`: XML version-1 `metadata.plist` and
    /// matching still + MOV pair inside one Apple `.pvt` bundle.
    public func livePhotoBundleValid(bundle: String) async throws -> Bool {
        try await runOnQueue {
            withCPath(bundle) { b in xdremux_live_photo_bundle_valid(b) != 0 }
        }
    }

    /// `xdremux_motion_photo_split`: returns the exported video paths
    /// (`<stem>.video.mp4`, plus `<stem>.primary.mp4` for dual-stream sources).
    public func splitMotionPhoto(path: String, outputDirectory: String) async throws -> [String] {
        let report: SplitReport = try await withCPaths(path, outputDirectory, outputDirectory) { p, o, _ in
            try JSONReport(consuming: RustString(taking: xdremux_motion_photo_split(p, o)))
        }.decode()
        guard report.success else { throw XDRemuxError.coreFailure(message: report.errorMessage) }
        return [report.videoPath, report.primaryVideoPath].compactMap { $0 }
    }

    // MARK: helpers

    private func photoReport(path: String, _ fn: @escaping @Sendable (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?) async throws -> JSONReport {
        try await runOnQueue { try withCPath(path) { try JSONReport(consuming: RustString(taking: fn($0))) } }
    }

    private func withCPaths<R: Sendable>(_ a: String, _ b: String, _ c: String,
                                         _ body: @escaping @Sendable (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) throws -> R) async throws -> R {
        try await runOnQueue {
            try withCPath(a) { pa in try withCPath(b) { pb in try withCPath(c) { pc in try body(pa, pb, pc) } } }
        }
    }
}

extension XDRemuxEngine: MotionPhotoBackend {
    public func motionPhotoInfo(path: String) async throws -> MotionPhotoInfo? {
        try await motionPhotoReport(path: path).info
    }

    public func makeLivePhoto(source: String, still: String, outputDirectory: String) async throws -> LivePhotoFiles {
        do {
            return try await makeLivePhotoFiles(source: source, still: still, outputDirectory: outputDirectory)
        } catch XDRemuxError.coreFailure(let message) {
            throw ConversionJobError.livePhotoFailed(message)
        }
    }

    public func publishLivePhotoPair(still: String, video: String, toStill: String, toVideo: String,
                                     replace: Bool) async throws {
        do {
            _ = try await publishLivePhotoPairFiles(still: still, video: video, toStill: toStill,
                                                    toVideo: toVideo, replace: replace)
        } catch XDRemuxError.coreFailure(let message) {
            throw ConversionJobError.livePhotoFailed(message)
        }
    }

    public func splitMotionPhotoVideos(path: String, outputDirectory: String) async throws -> [String] {
        do {
            return try await splitMotionPhoto(path: path, outputDirectory: outputDirectory)
        } catch XDRemuxError.coreFailure(let message) {
            throw ConversionJobError.coreFailed(message)
        }
    }
}

public struct AppleMovieDiscovery: Decodable, Sendable {
    public let found: Bool
    public let moviePath: String?
    public let presentationTimestampUs: Int?
    public let presentationTimestampSource: String?
}

public struct ApplePairVerification: Decodable, Sendable {
    public let paired: Bool
    public let errorMessage: String?
}

extension XDRemuxEngine: AppleLiveBackend {
    public func discoverAppleLiveMovie(still: String) async throws -> AppleMovieDiscovery {
        try await photoReport(path: still) { xdremux_discover_apple_live_movie($0) }.decode()
    }

    public func verifyAppleLivePair(still: String, movie: String) async throws -> ApplePairVerification {
        try await runOnQueue {
            try withCPath(still) { s in
                try withCPath(movie) { m in
                    try JSONReport(consuming: RustString(taking: xdremux_verify_apple_live_pair(s, m)))
                }
            }
        }.decode()
    }

    public func pairAppleLiveMovie(still: String, sourceMovie: String, bundle: Bool) async throws -> LivePhotoFiles {
        let report: LivePhotoReport = try await runOnQueue {
            try withCPath(still) { s in
                try withCPath(sourceMovie) { m in
                    try JSONReport(consuming: RustString(taking: xdremux_pair_apple_live_movie(s, m, bundle ? 1 : 0)))
                }
            }
        }.decode()
        guard report.success, let photo = report.stillPath, let video = report.videoPath else {
            throw ConversionJobError.livePhotoFailed(report.errorMessage)
        }
        return LivePhotoFiles(stillPath: photo, videoPath: video)
    }

    public func exportGoogleMotionPhoto(still: String, movie: String, output: String, target: String,
                                         jpegQuality: Int) async throws {
        let report: LivePhotoReport = try await withCPaths(still, movie, output) { s, m, o in
            try withCPath(target) { t in
                let quality = UInt8(min(100, max(1, jpegQuality)))
                return try JSONReport(consuming: RustString(taking:
                    xdremux_export_google_motion_photo_with_quality(s, m, o, t, quality)))
            }
        }.decode()
        guard report.success else { throw ConversionJobError.livePhotoFailed(report.errorMessage) }
    }

    public func verifyGoogleMotionPhotoOutput(path: String, target: String) async throws -> Bool {
        try await runOnQueue {
            withCPath(path) { p in withCPath(target) { xdremux_verify_google_motion_photo_output(p, $0) } }
        }
    }

    public func verifyHDRJPEGOutput(path: String) async throws -> Bool {
        try await runOnQueue { withCPath(path) { xdremux_verify_hdr_jpeg_output($0) } }
    }

    public func verifyStyles3Output(path: String) async throws -> Bool {
        try await runOnQueue { withCPath(path) { xdremux_verify_styles3_output($0) } }
    }
}
