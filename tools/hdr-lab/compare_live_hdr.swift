// SPDX-License-Identifier: GPL-3.0-only
// Compare two renders of the same Live Photo, in coded orientation.
import AVFoundation
import CoreImage
import Foundation
import Metal

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

private struct Frame {
    let pts: CMTime
    let y: [Double]

    var mean: Double { y.reduce(0, +) / Double(y.count) }
    var p99: Double { y.sorted()[y.count * 99 / 100] }
}

private struct Meter {
    let linear: CGColorSpace
    let context: CIContext

    init() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else {
            fail("Metal and extended linear Display P3 are required")
        }
        linear = space
        context = CIContext(mtlDevice: device, options: [
            .workingColorSpace: space, .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false,
        ])
    }

    func sample(_ image: CIImage, area: CGRect, pts: CMTime) -> Frame {
        let width = 256, height = 192
        let scaled = image.transformed(by: CGAffineTransform(translationX: -area.minX, y: -area.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(width) / area.width,
                                                y: CGFloat(height) / area.height))
        var pixels = [Float](repeating: 0, count: width * height * 4)
        context.render(scaled, toBitmap: &pixels, rowBytes: width * 16,
                       bounds: CGRect(x: 0, y: 0, width: width, height: height),
                       format: .RGBAf, colorSpace: linear)
        // The Y row of the linear Display P3 to XYZ transform. SDR white is 1.
        let y = stride(from: 0, to: pixels.count, by: 4).map { i in
            let r = Double(pixels[i]), g = Double(pixels[i + 1]), b = Double(pixels[i + 2])
            return max(0, 0.22897456 * r + 0.69173855 * g + 0.07928691 * b)
        }
        return Frame(pts: pts, y: y)
    }

    @available(macOS 26.0, *)
    func read(_ url: URL) async throws -> [Frame] {
        if ["heic", "heif"].contains(url.pathExtension.lowercased()) {
            guard let image = CIImage(contentsOf: url, options: [.expandToHDR: true, .applyOrientationProperty: false]),
                  image.contentHeadroom > 1 else { fail("Cannot expand HDR still \(url.path)") }
            return [sample(image, area: image.extent, pts: .zero)]
        }

        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let format = try await track.load(.formatDescriptions).first,
              let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG),
              CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
                  as? String == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String else {
            fail("Expected an HLG primary video in \(url.path)")
        }
        let clean = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: false)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var frames = [Frame]()
        while let data = try await provider.next() {
            let frame = data.withUnsafeSampleBuffer { buffer -> Frame in
                guard let pixels = buffer.imageBuffer else { fail("Missing video pixels in \(url.path)") }
                let image = CIImage(cvPixelBuffer: pixels, options: [.applyCleanAperture: false, .colorSpace: hlg])
                return sample(image, area: clean, pts: buffer.presentationTimeStamp)
            }
            frames.append(frame)
        }
        guard !frames.isEmpty else { fail("Empty video in \(url.path)") }
        return frames
    }
}

guard CommandLine.arguments.count == 3 else {
    fail("Usage: compare_live_hdr <reference.mov> <candidate.mov> (or two HDR HEIC files)")
}
if #available(macOS 26.0, *) {
    do {
        let meter = Meter()
        let reference = try await meter.read(URL(fileURLWithPath: CommandLine.arguments[1]))
        let candidate = try await meter.read(URL(fileURLWithPath: CommandLine.arguments[2]))
        guard reference.count == candidate.count else { fail("Different frame counts") }
        var rows = [[String: Any]]()
        var total = 0.0
        for (i, (a, b)) in zip(reference, candidate).enumerated() {
            guard a.pts == b.pts else { fail("Different presentation times at frame \(i)") }
            let error = zip(a.y, b.y).reduce(0.0) { $0 + abs($1.0 - $1.1) } / Double(a.y.count)
            total += error
            rows.append(["index": i, "pts_seconds": a.pts.seconds, "reference_mean": a.mean,
                         "candidate_mean": b.mean, "reference_p99": a.p99, "candidate_p99": b.p99,
                         "mean_absolute_error": error])
        }
        let report: [String: Any] = ["frames": rows, "mean_absolute_error": total / Double(rows.count)]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    } catch {
        fail(error.localizedDescription)
    }
} else {
    fail("Requires macOS 26 or later")
}
