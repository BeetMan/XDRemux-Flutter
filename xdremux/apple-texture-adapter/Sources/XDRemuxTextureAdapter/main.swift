// SPDX-License-Identifier: GPL-3.0-only
// Origin: XDRemux-upstream (09a907c9) Sources/XDRemuxAppleAdapter/TexturePrimitives.swift (adapted)
import Foundation
import Darwin
import XDTextureNative

#if !arch(arm64)
#error("xdremux-texture-adapter requires Apple Silicon (arm64) and macOS 27 or newer")
#endif

private let schemaVersion = 2

private struct TexturePrimitiveRequest: Codable {
    let maxDimension: UInt32?
    let contextPath: String?
    let personIndex: UInt32?
    let effect: String?
    let tuning: [String: String]?
    let width: UInt32?
    let height: UInt32?

    enum CodingKeys: String, CodingKey {
        case maxDimension = "max_dimension"
        case contextPath = "context_path"
        case personIndex = "person_index"
        case effect
        case tuning
        case width
        case height
    }
}

private struct AdapterRequest: Decodable {
    let schemaVersion: Int
    let operation: String
    let inputPath: String?
    let outputPath: String?
    let texture: TexturePrimitiveRequest?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case operation
        case inputPath = "input_path"
        case outputPath = "output_path"
        case texture
    }
}

private struct ProbeCapabilities: Encodable {
    let osSupported: Bool
    let arch: String
    let frameworks: [String: Bool]
    let classes: [String: Bool]
}

private struct AdapterResponse: Encodable {
    let schemaVersion: Int
    let ok: Bool
    let capabilities: ProbeCapabilities?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case ok
        case capabilities
    }
}

private func fail(_ message: String, status: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(status)
}

private func probeHost() -> (Bool, ProbeCapabilities) {
    let osOK = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    )
    let fwPaths: [(String, String)] = [
        ("CMImaging", "/System/Library/PrivateFrameworks/CMImaging.framework/CMImaging"),
        ("PhotoImaging", "/System/Library/PrivateFrameworks/PhotoImaging.framework/PhotoImaging"),
        ("NeutrinoCore", "/System/Library/PrivateFrameworks/NeutrinoCore.framework/NeutrinoCore"),
    ]
    var fwStatus: [String: Bool] = [:]
    for (name, path) in fwPaths {
        let h = dlopen(path, RTLD_NOW | RTLD_LOCAL)
        fwStatus[name] = (h != nil)
    }
    let requiredClasses = [
        "CMITextureStylesMattify",
        "CMITextureStylesUnderEyeBrighten",
        "CMITextureStylesSkinSmoothStandalone",
        "CMITextureStylesPersonInputData",
        "CMITextureStyleTuningLookup",
        "CMITextureStylesProcessor",
        "PITextureStyleProcessorKernel",
        "FigMetalAllocator",
        "NUAssetLoader",
        "NUSourceDefinition",
        "_NUSemanticStyleProperties",
        "VNGenerateHumanAttributesSegmentationRequest",
        "VNGenerateGlassesSegmentationRequest",
        "VNGeneratePersonInstanceMaskRequest",
        "VNGenerateFaceSegmentsRequest",
    ]
    var clsStatus: [String: Bool] = [:]
    for cls in requiredClasses {
        clsStatus[cls] = (NSClassFromString(cls) != nil)
    }
    let allOK = osOK && fwStatus.values.allSatisfy({ $0 }) && clsStatus.values.allSatisfy({ $0 })
    return (allOK, ProbeCapabilities(osSupported: osOK, arch: "arm64", frameworks: fwStatus, classes: clsStatus))
}

private func requireInput(_ path: String?) -> String {
    guard let p = path, !p.isEmpty else {
        fail("Missing required input_path")
    }
    guard FileManager.default.fileExists(atPath: p) else {
        fail("Input path does not exist: \(p)", status: 1)
    }
    return p
}

private func requireOutput(_ path: String?) -> String {
    guard let p = path, !p.isEmpty else {
        fail("Missing required output_path")
    }
    return p
}

private func main() throws {
    guard CommandLine.arguments.count == 1 else {
        fail("Unsupported arguments; send single-shot JSON request over stdin")
    }
    let inputData = FileHandle.standardInput.readDataToEndOfFile()
    guard !inputData.isEmpty else {
        fail("Empty stdin request")
    }
    let req = try JSONDecoder().decode(AdapterRequest.self, from: inputData)
    guard req.schemaVersion == schemaVersion else {
        fail("Unsupported schema_version \(req.schemaVersion)")
    }

    let osOK = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    )
    if req.operation == "probe" {
        let (allOK, caps) = probeHost()
        let resp = AdapterResponse(schemaVersion: schemaVersion, ok: allOK, capabilities: caps)
        var encoded = try JSONEncoder().encode(resp)
        encoded.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: encoded)
        return
    }
    guard osOK else {
        fail("macOS 27.0 or newer is required for native Apple Texture Styles inference", status: 3)
    }

    let status: Int32
    switch req.operation {
    case "texture-prepare":
        let input = requireInput(req.inputPath)
        let output = requireOutput(req.outputPath)
        guard let maxDim = req.texture?.maxDimension else {
            fail("texture-prepare requires texture.max_dimension")
        }
        status = input.withCString { ip in
            output.withCString { op in xdremux_texture_prepare(ip, op, maxDim) }
        }
    case "texture-infer":
        let input = requireInput(req.inputPath)
        let output = requireOutput(req.outputPath)
        status = input.withCString { ip in
            output.withCString { op in xdremux_texture_infer(ip, op) }
        }
    case "texture-statistics":
        let input = requireInput(req.inputPath)
        let output = requireOutput(req.outputPath)
        guard let ctx = req.texture?.contextPath, !ctx.isEmpty,
              let personIndex = req.texture?.personIndex,
              let effect = req.texture?.effect,
              ["Mattify", "UnderEyeBrighten", "SkinSmoothStandalone"].contains(effect),
              let tuning = req.texture?.tuning,
              ["hardware_model", "port_type", "capture_mode", "preset", "capture_type"]
                .allSatisfy({ tuning[$0] != nil }) else {
            fail("texture-statistics requires context_path, person_index, effect, and tuning")
        }
        let tuningData = try JSONSerialization.data(withJSONObject: tuning, options: [.sortedKeys])
        let tuningJSON = String(decoding: tuningData, as: UTF8.self)
        status = input.withCString { ip in
            output.withCString { op in
                ctx.withCString { cp in
                    effect.withCString { ep in
                        tuningJSON.withCString { tp in
                            xdremux_texture_statistics(ip, op, cp, personIndex, ep, tp)
                        }
                    }
                }
            }
        }
    case "texture-encode-l8":
        let input = requireInput(req.inputPath)
        let output = requireOutput(req.outputPath)
        guard let w = req.texture?.width, w > 0,
              let h = req.texture?.height, h > 0 else {
            fail("texture-encode-l8 requires texture.width and texture.height")
        }
        status = input.withCString { ip in
            output.withCString { op in xdremux_texture_encode_l8(ip, w, h, op) }
        }
    case "texture-readback":
        let input = requireInput(req.inputPath)
        let output = requireOutput(req.outputPath)
        status = input.withCString { ip in
            output.withCString { op in xdremux_texture_readback(ip, op) }
        }
    default:
        fail("Unsupported operation: \(req.operation)")
    }

    guard status == 0 else {
        fail("\(req.operation) failed (status \(status)); output: \(req.outputPath ?? "")", status: status == 1 ? 2 : status)
    }
    let resp = AdapterResponse(schemaVersion: schemaVersion, ok: true, capabilities: nil)
    var encoded = try JSONEncoder().encode(resp)
    encoded.append(0x0A)
    try FileHandle.standardOutput.write(contentsOf: encoded)
}

do {
    try main()
} catch {
    fail("Adapter request error: \(error)")
}
