// EXPERIMENT (apple-drop-x265 phase 0) -- never merge.
// External encoder for XDREMUX_EXP_ENCODER: reads a job directory written by
// the core (job.txt + in_<i>.raw) and writes out_<i>.hevc (Annex-B, parameter
// sets + one picture) using only public VideoToolbox API.
//
// Build: swiftc -O tools/exp/vtenc.swift -o /tmp/vtenc
// Env:   VTENC_SW=1        force the software encoder (macOS only)
//        VTENC_Q_MONO / VTENC_Q_RGB / VTENC_Q_10   Quality 0...1
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("vtenc: \(message)\n".data(using: .utf8)!)
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 2 else { fail("usage: vtenc <job-dir>") }
let dir = URL(fileURLWithPath: args[1])
guard let jobText = try? String(contentsOf: dir.appendingPathComponent("job.txt"), encoding: .utf8) else { fail("no job.txt") }
var job: [String: String] = [:]
for line in jobText.split(separator: "\n") {
    let parts = line.split(separator: "=", maxSplits: 1)
    if parts.count == 2 { job[String(parts[0])] = String(parts[1]) }
}
let kind = job["kind"] ?? ""
guard let width = Int(job["width"] ?? ""), let height = Int(job["height"] ?? ""), let count = Int(job["count"] ?? "") else { fail("bad job") }
let fullRange = job["full_range"] == "1"
let env = ProcessInfo.processInfo.environment
func quality(_ key: String, _ fallback: Double) -> Double { env[key].flatMap(Double.init) ?? fallback }

let profile: CFString
let format: OSType
let q: Double
switch kind {
case "mono8":
    profile = kVTProfileLevel_HEVC_Monochrome_AutoLevel
    format = kCVPixelFormatType_OneComponent8
    q = quality("VTENC_Q_MONO", 0.9)
case "yuv420_8":
    profile = kVTProfileLevel_HEVC_Main_AutoLevel
    format = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    q = quality("VTENC_Q_RGB", 0.9)
case "yuv420_10":
    profile = kVTProfileLevel_HEVC_Main10_AutoLevel
    format = fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    q = quality("VTENC_Q_10", 0.9)
default:
    fail("unknown kind \(kind)")
}

var spec: [CFString: Any] = [:]
#if os(macOS)
if env["VTENC_SW"] == "1" {
    spec[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = false
}
#endif
var sessionOut: VTCompressionSession?
var status = VTCompressionSessionCreate(
    allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
    encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
    outputCallback: nil, refcon: nil, compressionSessionOut: &sessionOut)
guard status == noErr, let session = sessionOut else { fail("session create \(status)") }
status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
guard status == noErr else { fail("profile \(status)") }
VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse)
VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1 as CFNumber)
VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: q as CFNumber)
let primaries: [String: CFString] = [
    "bt709": kCVImageBufferColorPrimaries_ITU_R_709_2,
    "bt470bg": kCVImageBufferColorPrimaries_EBU_3213,
]
let transfers: [String: CFString] = [
    "bt709": kCVImageBufferTransferFunction_ITU_R_709_2,
    "srgb": kCVImageBufferTransferFunction_sRGB,
]
let matrices: [String: CFString] = [
    "bt709": kCVImageBufferYCbCrMatrix_ITU_R_709_2,
    "smpte170m": kCVImageBufferYCbCrMatrix_ITU_R_601_4,
]

// VUI colour description comes from session properties, not buffer attachments.
if let p = primaries[job["primaries"] ?? ""] { VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: p) }
if let t = transfers[job["transfer"] ?? ""] { VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: t) }
if let m = matrices[job["matrix"] ?? ""] { VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: m) }
status = VTCompressionSessionPrepareToEncodeFrames(session)
guard status == noErr else { fail("prepare \(status)") }

func makeBuffer(_ raw: Data) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let cr = CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
    guard cr == kCVReturnSuccess, let buf = pb else { fail("pixel buffer \(cr)") }
    CVPixelBufferLockBaseAddress(buf, [])
    defer { CVPixelBufferUnlockBaseAddress(buf, []) }
    let cw = (width + 1) / 2, ch = (height + 1) / 2
    raw.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
        switch kind {
        case "mono8":
            precondition(raw.count == width * height, "mono size")
            let dst = CVPixelBufferGetBaseAddress(buf)!
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            for y in 0..<height { memcpy(dst + y * bpr, src.baseAddress! + y * width, width) }
        case "yuv420_8":
            precondition(raw.count == width * height + 2 * cw * ch, "420 size")
            let dy = CVPixelBufferGetBaseAddressOfPlane(buf, 0)!
            let bprY = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
            for y in 0..<height { memcpy(dy + y * bprY, src.baseAddress! + y * width, width) }
            let dc = CVPixelBufferGetBaseAddressOfPlane(buf, 1)!.assumingMemoryBound(to: UInt8.self)
            let bprC = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
            let u = width * height, v = u + cw * ch
            for y in 0..<ch { for x in 0..<cw {
                dc[y * bprC + 2 * x] = src[u + y * cw + x]
                dc[y * bprC + 2 * x + 1] = src[v + y * cw + x]
            } }
        default: // yuv420_10: little-endian u16 samples, 10 significant bits -> MSB-aligned
            precondition(raw.count == 2 * (width * height + 2 * cw * ch), "420-10 size")
            let s = src.bindMemory(to: UInt16.self)
            let dy = CVPixelBufferGetBaseAddressOfPlane(buf, 0)!
            let bprY = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
            for y in 0..<height {
                let row = (dy + y * bprY).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width { row[x] = UInt16(littleEndian: s[y * width + x]) << 6 }
            }
            let dc = CVPixelBufferGetBaseAddressOfPlane(buf, 1)!
            let bprC = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
            let u = width * height, v = u + cw * ch
            for y in 0..<ch {
                let row = (dc + y * bprC).assumingMemoryBound(to: UInt16.self)
                for x in 0..<cw {
                    row[2 * x] = UInt16(littleEndian: s[u + y * cw + x]) << 6
                    row[2 * x + 1] = UInt16(littleEndian: s[v + y * cw + x]) << 6
                }
            }
        }
    }
    if let p = primaries[job["primaries"] ?? ""] { CVBufferSetAttachment(buf, kCVImageBufferColorPrimariesKey, p, .shouldPropagate) }
    if let t = transfers[job["transfer"] ?? ""] { CVBufferSetAttachment(buf, kCVImageBufferTransferFunctionKey, t, .shouldPropagate) }
    if let m = matrices[job["matrix"] ?? ""] { CVBufferSetAttachment(buf, kCVImageBufferYCbCrMatrixKey, m, .shouldPropagate) }
    return buf
}

let startCode: [UInt8] = [0, 0, 0, 1]
var outputs = [Data](repeating: Data(), count: count)
var errors: [String] = []
let lock = NSLock()

for i in 0..<count {
    guard let raw = try? Data(contentsOf: dir.appendingPathComponent("in_\(i).raw")) else { fail("missing in_\(i).raw") }
    let buf = makeBuffer(raw)
    status = VTCompressionSessionEncodeFrame(
        session, imageBuffer: buf, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 1),
        duration: CMTime(value: 1, timescale: 1),
        frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary, infoFlagsOut: nil
    ) { st, _, sample in
        guard st == noErr, let sample, let fd = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else {
            lock.lock(); errors.append("frame \(i): \(st)"); lock.unlock(); return
        }
        var out = Data()
        var n = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &n, nalUnitHeaderLengthOut: nil)
        for p in 0..<n {
            var ptr: UnsafePointer<UInt8>?; var size = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: p, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            out.append(contentsOf: startCode); out.append(ptr!, count: size)
        }
        var len = 0; var base: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &base) == noErr, let base else {
            lock.lock(); errors.append("frame \(i): block"); lock.unlock(); return
        }
        let bytes = UnsafeRawBufferPointer(start: base, count: len)
        var cur = 0
        while cur + 4 <= len {
            let size = Int(bytes[cur]) << 24 | Int(bytes[cur + 1]) << 16 | Int(bytes[cur + 2]) << 8 | Int(bytes[cur + 3])
            let type = Int(bytes[cur + 4] >> 1) & 0x3f
            if type < 32 { // VCL only: drop SEI / AUD
                out.append(contentsOf: startCode)
                out.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[(cur + 4)..<(cur + 4 + size)]))
            }
            cur += 4 + size
        }
        lock.lock(); outputs[i] = out; lock.unlock()
    }
    guard status == noErr else { fail("encode \(i): \(status)") }
}
VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
VTCompressionSessionInvalidate(session)
guard errors.isEmpty else { fail(errors.joined(separator: "; ")) }
for i in 0..<count {
    guard !outputs[i].isEmpty else { fail("no output for \(i)") }
    do { try outputs[i].write(to: dir.appendingPathComponent("out_\(i).hevc")) } catch { fail("write \(i): \(error)") }
}
