// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XDRemuxCoreC

extension XDRemuxEngine {
    /// Plans or exports a single HEIC. The destination must be new, even when
    /// the input already has an HDR gain map.
    public func hdrLook(input: String, output: String, deLTM: Bool = true,
                        hdrUpconvert: Bool = true, dryRun: Bool = false) async throws -> JSONReport {
        try await runOnQueue {
            try withCPath(input) { source in
                try withCPath(output) { destination in
                    try JSONReport(consuming: RustString(taking:
                        xdremux_hdr_look(source, destination, deLTM, hdrUpconvert, dryRun)))
                }
            }
        }
    }
}
