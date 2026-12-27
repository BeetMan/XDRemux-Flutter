// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), XDRemuxAppleAdapter/VideoToolboxMain10.swift.
import AVFoundation
import CoreGraphics
import CoreImage
import Metal
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

private func main10Error(_ message: String, status: OSStatus = -1) -> NSError {
    NSError(
        domain: "XDRemuxTextureAdapter.VideoToolbox",
        code: Int(status),
        userInfo: [NSLocalizedDescriptionKey: message]
    )
}

private func checkMain10Status(_ status: OSStatus, _ message: String) throws {
    guard status == noErr else {
        throw main10Error("\(message): OSStatus \(status)", status: status)
    }
}

private struct LivePhotoHLGManifest: Decodable {
    let width: Int
    let height: Int
    let movieTimescale: Int32
    let mediaTimescale: Int32
    let presentationTicks: [Int64]
    let movieDuration: Int64
    let targetBps: Int

    enum CodingKeys: String, CodingKey {
        case width, height
        case movieTimescale = "movie_timescale"
        case mediaTimescale = "media_timescale"
        case presentationTicks = "presentation_ticks"
        case movieDuration = "movie_duration"
        case targetBps = "target_bps"
    }
}

/// Encode only the new picture samples. The Rust writer owns the final
/// track headers, display aperture, and all companion media.
func encodeLivePhotoHLG(manifestPath: String, outputPath: String) throws {
    let manifestURL = URL(fileURLWithPath: manifestPath)
    let manifest = try JSONDecoder().decode(LivePhotoHLGManifest.self, from: Data(contentsOf: manifestURL))
    let width = manifest.width
    let height = manifest.height
    let stamps = manifest.presentationTicks
    guard (2...8192).contains(width), (2...8192).contains(height),
          width % 2 == 0, height % 2 == 0, manifest.movieTimescale > 0, manifest.mediaTimescale > 0,
          manifest.targetBps > 0, let first = stamps.first, first == 0,
          zip(stamps, stamps.dropFirst()).allSatisfy({ $0 < $1 }) else {
        throw main10Error("invalid Live Photo HLG encode geometry or timestamps")
    }
    let end = CMTime(value: manifest.movieDuration, timescale: manifest.movieTimescale)
    guard let last = stamps.last, end > CMTime(value: last, timescale: manifest.mediaTimescale) else {
        throw main10Error("primary presentation duration does not contain the last frame")
    }
    guard let device = MTLCreateSystemDefaultDevice(),
          let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
          let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG) else {
        throw main10Error("Metal and the BT.2100 HLG color space are required")
    }
    let context = CIContext(mtlDevice: device, options: [
        .workingColorSpace: linear, .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false,
    ])
    let output = URL(fileURLWithPath: outputPath)
    let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
    writer.movieTimeScale = manifest.movieTimescale
    // Camera Live Photos are 30-60 fps, and the encoder needs a plausible
    // source cadence before it will place B-frames instead of coding every
    // sample as an IDR or a P frame.
    let durationSec = max(CMTimeGetSeconds(end), 0.1)
    let expectedFps = max(15, min(60, Int((Double(stamps.count) / durationSec).rounded())))
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc,
        AVVideoWidthKey: width, AVVideoHeightKey: height,
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
        ],
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: manifest.targetBps,
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel,
            AVVideoAllowFrameReorderingKey: true,
            AVVideoExpectedSourceFrameRateKey: expectedFps,
        ],
    ])
    input.mediaTimeScale = manifest.mediaTimescale
    let attributes: [String: Any] = [
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var bufferPool: CVPixelBufferPool?
    try checkMain10Status(CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &bufferPool),
                          "cannot allocate Main 10 buffer pool")
    guard let pool = bufferPool else { throw main10Error("HLG encoder has no video buffer pool") }
    guard writer.canAdd(input) else { throw main10Error("cannot attach the HLG Main 10 writer input") }
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? main10Error("HLG encoder did not start") }
    defer { if writer.status == .writing { writer.cancelWriting() } }
    writer.startSession(atSourceTime: .zero)
    let canvas = CGRect(x: 0, y: 0, width: width, height: height)
    for (index, tick) in stamps.enumerated() {
        try autoreleasepool {
            let file = manifestURL.deletingLastPathComponent().appendingPathComponent("hdr-\(index).f16")
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            guard data.count == width * height * 8 else { throw main10Error("incomplete linear HDR frame \(index)") }
            let image = CIImage(bitmapData: data, bytesPerRow: width * 8, size: canvas.size,
                                format: .RGBAh, colorSpace: linear)
            var pixelBuffer: CVPixelBuffer?
            try checkMain10Status(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer),
                                  "cannot allocate Main 10 frame")
            guard let pixelBuffer else { throw main10Error("empty Main 10 pixel buffer") }
            // Core Image reads the destination YCbCr matrix while converting
            // linear Display P3 to HLG. Set it before writing any pixels.
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            context.render(image, to: pixelBuffer, bounds: canvas, colorSpace: hlg)
            let deadline = DispatchTime.now() + .seconds(30)
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, DispatchTime.now() < deadline else {
                    throw writer.error ?? main10Error("HLG writer stalled")
                }
                Thread.sleep(forTimeInterval: 0.001)
            }
            // The last frame of a variable-rate clip can differ in duration
            // from the preceding one. Give the encoder the exact end of each sample.
            let pts = CMTime(value: tick, timescale: manifest.mediaTimescale)
            let next = index + 1 < stamps.count
                ? CMTime(value: stamps[index + 1], timescale: manifest.mediaTimescale) : end
            let timing = CMSampleTimingInfo(duration: next - pts, presentationTimeStamp: pts,
                                            decodeTimeStamp: .invalid)
            let sample = try CMSampleBuffer(imageBuffer: pixelBuffer,
                                            formatDescription: CMVideoFormatDescription(imageBuffer: pixelBuffer),
                                            sampleTiming: timing)
            guard input.append(sample) else {
                throw writer.error ?? main10Error("HLG encoder rejected frame \(index)")
            }
        }
    }
    writer.endSession(atSourceTime: end)
    input.markAsFinished()
    let completion = DispatchSemaphore(value: 0)
    writer.finishWriting { completion.signal() }
    guard completion.wait(timeout: .now() + .seconds(60)) == .success, writer.status == .completed else {
        throw writer.error ?? main10Error("HLG encoding did not finish")
    }
}
