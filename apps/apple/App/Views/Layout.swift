import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Platform-aware layout metrics for the views shared by iOS and macOS.
/// A Mac window has room for wider margins and columns than the phone and
/// iPad layouts those views also serve, and its controls read better at the
/// regular size.
enum Layout {
    /// Outer margin of a page or of a sheet's content.
    static var pagePadding: CGFloat {
        #if os(macOS)
        20
        #else
        16
        #endif
    }

    /// Gap between the photo column and the controls column of the detail
    /// page.
    static var columnSpacing: CGFloat {
        #if os(macOS)
        20
        #else
        16
        #endif
    }

    /// Width of the detail page's controls column.
    static var controlsColumnWidth: CGFloat {
        #if os(macOS)
        340
        #else
        300
        #endif
    }

    /// Sidebar width of the split view: the iOS cap keeps room for the
    /// two-column detail on an unfolded phone; a Mac window can afford a
    /// wider list so file names are not truncated.
    static var sidebarMinWidth: CGFloat {
        #if os(macOS)
        260
        #else
        240
        #endif
    }

    static var sidebarIdealWidth: CGFloat {
        #if os(macOS)
        320
        #else
        280
        #endif
    }

    static var sidebarMaxWidth: CGFloat {
        #if os(macOS)
        420
        #else
        300
        #endif
    }

    /// The one prominent action of a controls column.
    static var primaryControlSize: ControlSize {
        #if os(macOS)
        .regular
        #else
        .large
        #endif
    }

    /// Widest the stacked page's column may get.
    static let stackedColumnWidth: CGFloat = 720

    /// Height below which the Mac window cannot go. The sheets are laid out
    /// for 820pt, but a display shorter than that gets what fits on it: a
    /// window taller than the screen cannot be scrolled to.
    static var windowMinHeight: CGFloat {
        #if os(macOS)
        min(820, (NSScreen.main?.visibleFrame.height ?? 820) - 40)
        #else
        0
        #endif
    }

    /// Corner radius of the cards of a page: the preview and every panel
    /// are drawn with this one, so a page reads as a single set.
    static let cardCornerRadius: CGFloat = 12

    static var cardBackground: some ShapeStyle {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        HierarchicalShapeStyle.quaternary
        #endif
    }

    /// Inset of a panel's content from the panel's own edge.
    #if os(iOS)
    @MainActor static let phoneLayout = UIDevice.current.userInterfaceIdiom == .phone
    @MainActor static let panelPadding: CGFloat = phoneLayout ? 20 : 12
    @MainActor static let panelSpacing: CGFloat = phoneLayout ? 16 : 8
    #else
    static let panelPadding: CGFloat = 12
    static let panelSpacing: CGFloat = 8
    #endif

    @MainActor static var detailHorizontalPadding: CGFloat? {
        #if os(iOS)
        if phoneLayout { return nil }
        #endif
        return panelPadding
    }

    /// Round button of the full-screen viewer (close, paging arrows).
    static var viewerButtonSize: CGFloat {
        #if os(macOS)
        40
        #else
        36
        #endif
    }
}

/// The card a panel of a page is drawn in: one corner radius and one inset
/// for all of them.
struct PanelCard<Content: View>: View {
    var horizontalPadding: CGFloat? = Layout.panelPadding
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, Layout.panelPadding)
            .background(RoundedRectangle(cornerRadius: Layout.cardCornerRadius).fill(Layout.cardBackground))
    }
}

/// `GroupBox` draws a background and an inset of its own, which differ from
/// the preview's; the panels use this style to share `PanelCard`.
struct PanelGroupBoxStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        PanelCard(horizontalPadding: Layout.detailHorizontalPadding) {
            VStack(alignment: .leading, spacing: Layout.panelSpacing) {
                configuration.label.font(.headline)
                configuration.content
            }
        }
    }
}
