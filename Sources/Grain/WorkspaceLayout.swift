import Foundation
import GrainZig

private extension sg_extent {
    var size: CGSize { CGSize(width: width, height: height) }
}

/// SwiftUI supplies the measured space in points. Zig returns a complete
/// snapshot for each workspace, viewport or panel layout pass.
package struct WorkspaceLayout {
    private static let defaults = sg_layout_config()
    package static let minimum = defaults.minimum.size
    package static let defaultSize = defaults.initial.size

    package static func initialSize(available: CGSize) -> CGSize {
        sg_initial_size(available.width, available.height).size
    }

    private let metrics: sg_workspace_metrics

    package init(size: CGSize, leftVisible: Bool, rightVisible: Bool) {
        metrics = sg_workspace_layout(size.width, size.height, leftVisible ? 1 : 0, rightVisible ? 1 : 0)
    }

    package var left: CGFloat { metrics.left }
    package var right: CGFloat { metrics.right }
    package var canvas: CGFloat { metrics.canvas }
    package var gap: CGFloat { metrics.gap }
    package var navigator: CGFloat { metrics.navigator }
    /// The most that the project's button in the top bar takes.
    package var project: CGFloat { metrics.project }
    package var compactToolbar: Bool { metrics.compact_toolbar != 0 }
    package var toolbarHeight: CGFloat { metrics.toolbar_height }
    package var toolbarSpacing: CGFloat { metrics.toolbar_spacing }
    package var thumbnailRail: CGFloat { metrics.thumbnail_rail }
    package var statusHeight: CGFloat { metrics.status_height }
    package var strip: CGFloat { metrics.strip }
    package var stripGap: CGFloat { metrics.strip_gap }
    package var stripInset: CGFloat { metrics.strip_inset }
    package var stripCell: CGSize { metrics.strip_cell.size }

    package struct Grid {
        package static let thumbnailRange = defaults.thumbnail_min...defaults.thumbnail_max
        package static let defaultThumbnail = defaults.thumbnail_default

        package static func resized(_ current: Double, direction: Int) -> Double {
            sg_resize_thumbnail(current, Int32(clamping: direction))
        }

        private let metrics: sg_grid_metrics
        package var columns: Int { Int(metrics.columns) }
        package var cell: CGFloat { metrics.cell }
        package var height: CGFloat { metrics.height }
        package var gap: CGFloat { metrics.gap }
        package var inset: CGFloat { metrics.inset }

        package init(width: CGFloat, preferred: CGFloat = defaultThumbnail, height: CGFloat = 0, style: UInt8 = 0) {
            metrics = sg_grid_layout(width, preferred, height, style)
        }

        package init(reviewing photos: Int, size: CGSize, style: UInt8, frame: CGSize) {
            metrics = sg_review_layout(size.width, size.height, style, photos, frame.width, frame.height)
        }
    }

    /// A panel over the photo. Its place counts from the top right corner.
    package struct Floating {
        private let metrics: sg_floating_metrics
        package var right: CGFloat { metrics.right }
        package var top: CGFloat { metrics.top }
        package var height: CGFloat { metrics.height }
        package var tight: Bool { metrics.tight != 0 }

        package init(stage: CGSize, panel: CGSize, right: CGFloat, top: CGFloat, margin: CGFloat) {
            metrics = sg_floating_layout(stage.width, stage.height, panel.width, panel.height, right, top, margin)
        }
    }

    /// Where the marks on a photo go, in points of its frame.
    package struct Marks {
        private let places: sg_mark_places
        package var flag: CGPoint { CGPoint(x: places.flag_x, y: places.top) }
        package var warningRight: CGFloat { places.warning_right }
        package var warningRoom: CGFloat { places.warning_room }
        package var lift: CGFloat { places.lift }
        package var centreTop: CGFloat { places.centre_y }
        package var smallCount: Bool { places.small != 0 }

        package init(frame: CGSize, photo: CGSize, flag: CGSize, warning: CGFloat, below: CGFloat, small: CGFloat, centre: CGSize) {
            func extent(_ size: CGSize) -> sg_extent { sg_extent(width: size.width, height: size.height) }
            places = sg_place_marks(extent(frame), extent(photo), extent(flag), warning, below, small, extent(centre))
        }
    }

    package struct Comparison {
        private let metrics: sg_comparison_metrics
        package var stacked: Bool { metrics.stacked != 0 }
        package var gap: CGFloat { metrics.gap }

        package init(size: CGSize, width: Int, height: Int, turns: Int) {
            metrics = sg_comparison_layout(size.width, size.height, Double(width), Double(height),
                                           Int32(truncatingIfNeeded: turns))
        }
    }

    package static func stackComparison(size: CGSize, aspect: CGFloat) -> Bool {
        sg_comparison_layout(size.width, size.height, aspect, 1, 0).stacked != 0
    }

    package static func viewport(photo: CGSize, backing: CGSize, centre: CGPoint, zoom: Int) -> CGRect {
        let v = sg_viewport_pixels(photo.width, photo.height, backing.width, backing.height, centre.x, centre.y, Int32(zoom))
        return CGRect(x: v.x, y: v.y, width: v.width, height: v.height)
    }

    package struct Inspector: Sendable {
        private let metrics: sg_inspector_metrics
        package var histogram: CGFloat { metrics.histogram }
        package var toolbox: CGFloat { metrics.toolbox }
        package var footer: CGFloat { metrics.footer }
        package var panelInset: CGFloat { metrics.panel_inset }
        package var wheel: CGFloat { metrics.wheel }
        package var singleWheel: CGFloat { metrics.single_wheel }
        package var detailInset: CGFloat { metrics.detail_inset }
        package var detailMagnified: CGFloat { metrics.detail_magnified }

        package init(size: CGSize, panelWidth: CGFloat = 0) {
            metrics = sg_inspector_layout(size.width, size.height, panelWidth)
        }
    }
}
