import Foundation
import XDRemuxModel

/// A single round, including the destinations reserved for embedded videos.
/// Dismissing the review discards the entire request before any writes.
struct ConversionReview: Identifiable {
    struct Output {
        let plan: AndroidMotionOutput
        let still: URL
        let replaces: Bool
    }

    let id = UUID()
    let defaults: ConversionConfig
    let root: URL
    var items: [PhotoItem] = []
    var outputs: [PhotoItem.ID: Output] = [:]

    var requiresConfirmation: Bool {
        outputs.values.contains { $0.replaces || $0.plan.lossy || $0.plan.requiresFallbackConfirmation == true }
    }
}
