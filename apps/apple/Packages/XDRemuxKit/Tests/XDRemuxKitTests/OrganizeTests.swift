import XCTest
import XDRemuxKit
import XDRemuxModel

final class OrganizeTests: XCTestCase {
    let engine = XDRemuxEngine.shared
    let fm = FileManager.default
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let layout = OrganizePlanner.Layout(stillFolder: "静态照片", liveFolder: "实况照片")

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
    }

    func write(_ name: String, bytes: String = "KEEP") throws {
        let url = root.appendingPathComponent(name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes.utf8).write(to: url)
    }

    func testDiscoveryAndLateStillConflict() async throws {
        try write("a.jpg", bytes: "a")
        try write("d/b.heic", bytes: "b")
        try write("d/notes")
        try write("d/live.PVT/preview.HEIC")
        try write("out/nested/previous.jpg")
        let out = root.appendingPathComponent("out")
        let shallow = try await engine.organizePlan(inputs: [root], output: out, layout: layout, recursive: false).entries
        XCTAssertEqual(shallow.map { $0.item.sourceURL.lastPathComponent }, ["a.jpg"])
        let plan = try await engine.organizePlan(inputs: [root, root.appendingPathComponent("a.jpg")],
                                                output: out, layout: layout, recursive: true).entries
        XCTAssertEqual(plan.map { $0.item.sourceURL.lastPathComponent }, ["a.jpg", "b.heic"])
        XCTAssertFalse(fm.fileExists(atPath: out.appendingPathComponent(layout.stillFolder).path))
        try write("out/静态照片/a.jpg")
        let result = await engine.copyOrganized(plan)
        XCTAssertEqual(result.failed.map(\.0), [plan[0].item.sourceURL])
        XCTAssertEqual(result.copied, 1)
        XCTAssertEqual(try Data(contentsOf: plan[0].destination), Data("KEEP".utf8))
        XCTAssertEqual(try Data(contentsOf: plan[1].destination), Data("b".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: plan[0].destination.deletingLastPathComponent().path).sorted(),
                       ["a.jpg", "b.heic"])
    }

    func testOriginalPairsAndRollback() async throws {
        guard let media = ProcessInfo.processInfo.environment["XDREMUX_MEDIA_ROOT"] else {
            throw XCTSkip("Set XDREMUX_MEDIA_ROOT to the Live Photo test collection")
        }
        let a = "sources/iphone-18-pro-live/IMG_0004/IMG_0004"
        let b = "sources/iphone-live-3715/IMG_3715"
        func add(_ source: String, _ name: String) throws {
            let dest = root.appendingPathComponent(name)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: URL(fileURLWithPath: media).appendingPathComponent(source), to: dest)
        }
        try add(a + ".HEIC", "one/A.HEIC")
        try add(a + ".MOV", "one/A.MOV")
        try add(b + ".HEIC", "two/A.HEIC")
        try add(b + ".mov", "two/A.mov")
        try add(b + ".HEIC", "wrong.HEIC")
        try add(a + ".MOV", "wrong.mov")
        try write("实况照片/A.mov")
        let occupied = root.appendingPathComponent("实况照片/A (2).HEIC")
        try fm.createSymbolicLink(at: occupied, withDestinationURL: root.appendingPathComponent("missing"))
        let plan = try await engine.organizePlan(inputs: [root], output: root, layout: layout, recursive: true).entries
        XCTAssertEqual(plan.map { $0.destination.lastPathComponent }, ["A (3).HEIC", "A (4).HEIC", "wrong.HEIC"])
        XCTAssertNil(plan.last?.videoDestination)
        let pairs = plan.filter { $0.item.isLivePhoto }
        XCTAssertEqual(pairs.count, 2)
        try write("实况照片/A (3).mov")
        try write("实况照片/A (4).HEIC")
        let blocked = await engine.copyOrganized(plan)
        XCTAssertEqual(blocked.failed.count, 2)
        XCTAssertEqual(blocked.copied, 1)
        let live = root.appendingPathComponent(layout.liveFolder)
        let names = try fm.contentsOfDirectory(atPath: live.path)
        XCTAssertEqual(Set(names), ["A.mov", "A (2).HEIC", "A (3).mov", "A (4).HEIC"])
        XCTAssertTrue(try fm.destinationOfSymbolicLink(atPath: occupied.path).hasSuffix("/missing"))
        for name in names where name != occupied.lastPathComponent {
            XCTAssertEqual(try Data(contentsOf: live.appendingPathComponent(name)), Data("KEEP".utf8))
        }
        try fm.removeItem(at: live.appendingPathComponent("A (3).mov"))
        try fm.removeItem(at: live.appendingPathComponent("A (4).HEIC"))
        let result = await engine.copyOrganized(pairs)
        XCTAssertEqual(result.copied, 2)
        for pair in pairs {
            let video = try XCTUnwrap(pair.videoDestination)
            let source = try XCTUnwrap(pair.item.pairedVideoURL)
            XCTAssertEqual(source.deletingLastPathComponent().path, pair.item.sourceURL.deletingLastPathComponent().path)
            XCTAssertTrue(fm.contentsEqual(atPath: pair.item.sourceURL.path, andPath: pair.destination.path))
            XCTAssertTrue(fm.contentsEqual(atPath: source.path, andPath: video.path))
            let valid = try await engine.livePhotoPairValid(still: pair.destination.path, video: video.path)
            XCTAssertTrue(valid)
        }
        let published = Set(plan.flatMap { [$0.destination, $0.videoDestination].compactMap { $0 } })
        let again = try await engine.organizePlan(inputs: [root], output: root.appendingPathComponent("other"),
                                                 layout: layout, recursive: true, excluding: published)
        XCTAssertEqual(again.entries.map(\.item), plan.map(\.item))
    }
}
