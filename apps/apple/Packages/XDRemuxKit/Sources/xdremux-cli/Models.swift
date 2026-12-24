import ArgumentParser
import Foundation
import XDRemuxKit

struct Models: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Inspect local Portable models without downloading files.",
        subcommands: [ListModels.self, VerifyModels.self])
}

private struct ModelOptions: ParsableArguments {
    @Option(name: .long, help: "Folder containing models.json (defaults to XDREMUX_MODELS_DIR).",
            completion: .directory)
    var modelsDir: String?
    @Flag(name: .long, help: "Print one JSON report.")
    var json = false

    func report(profile: String? = nil, allowResearch: Bool = false) async throws -> JSONReport {
        let directory = modelsDir ?? ProcessInfo.processInfo.environment["XDREMUX_MODELS_DIR"] ?? ""
        let report = try await XDRemuxEngine.shared.modelsReport(
            directory: directory, profile: profile, allowResearchModels: allowResearch)
        if json { print(report.raw) }
        do {
            return try report.checked()
        } catch {
            if json { throw ExitCode.failure }
            throw error
        }
    }
}

private struct ListModels: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list", abstract: "List declared profiles and licenses without loading weights or ONNX Runtime.")
    @OptionGroup var options: ModelOptions

    struct Inventory: Decodable {
        struct Profile: Decodable {
            struct Role: Decodable {
                let role, kind, license, path: String
                let researchOnly: Bool
            }
            let name: String
            let roles: [Role]
        }
        let profiles: [Profile]
    }

    func run() async throws {
        let report = try await options.report()
        guard !options.json else { return }
        let inventory = try report.decode(Inventory.self)
        if inventory.profiles.isEmpty { print("No profiles declared.") }
        for profile in inventory.profiles {
            print(profile.name)
            for role in profile.roles {
                let restriction = role.researchOnly ? " (research only)" : ""
                print("  \(role.role)  \(role.kind)  \(role.license)\(restriction)  \(role.path)")
            }
        }
    }
}

private struct VerifyModels: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "verify", abstract: "Verify local weights, open ONNX sessions and run each available Styles adapter.",
        discussion: "Set ORT_DYLIB_PATH to select an ONNX Runtime library.")
    @OptionGroup var options: ModelOptions
    @Option(name: .long, help: "Profile to verify.")
    var modelProfile = "standard"
    @Flag(name: .long, help: "Include models marked for research use in the selected profile.")
    var allowResearchModels = false

    struct Verification: Decodable {
        let profile, runtimeLibrary: String
        let loadedRoles, missingStylesRoles: [String]
        let yuNetRan: Bool
    }

    func run() async throws {
        let report = try await options.report(profile: modelProfile, allowResearch: allowResearchModels)
        guard !options.json else { return }
        let result = try report.decode(Verification.self)
        print("ONNX Runtime  \(result.runtimeLibrary)")
        print("\(result.profile)  \(result.loadedRoles.joined(separator: ", "))")
        if result.yuNetRan { print("YuNet inference passed.") }
        if !result.missingStylesRoles.isEmpty {
            print("Missing Styles roles  \(result.missingStylesRoles.joined(separator: ", "))")
        }
    }
}
