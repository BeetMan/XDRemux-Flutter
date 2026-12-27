// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XDRemuxCoreC

extension XDRemuxEngine {
    /// Plan or export a HEIC, optionally with a verified Live Photo movie.
    /// With a movie, output names the HEIC of a sibling pair or the PVT package.
    public func hdrLook(input: String, output: String, movie: String? = nil, deLTM: Bool = true,
                        hdrUpconvert: Bool = true, dryRun: Bool = false) async throws -> JSONReport {
        let handle = xdremux_progress_begin()
        defer { xdremux_progress_end(handle) }
        let report = try await withTaskCancellationHandler {
            try await runOnQueue {
                try withCPath(input) { source in
                    try withCPath(output) { destination in
                        func render(_ video: UnsafePointer<CChar>?) throws -> JSONReport {
                            try JSONReport(consuming: RustString(taking: xdremux_hdr_look_with_progress(
                                source, video, destination, deLTM, hdrUpconvert, dryRun, handle)))
                        }
                        if let movie { return try withCPath(movie, render) }
                        return try render(nil)
                    }
                }
            }
        } onCancel: {
            xdremux_progress_cancel(handle)
        }
        if Task.isCancelled, (try? report.checked()) == nil {
            throw CancellationError()
        }
        return report
    }
}
