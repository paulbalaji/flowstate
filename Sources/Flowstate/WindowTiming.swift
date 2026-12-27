#if TIMING
import AppKit
import QuartzCore
import Grain

/// Hooks for WindowBench. The app is built without the TIMING flag, so none of this ships.
/// Views report what they show and how long they waited for it. No hook knows which renderer ran.
@MainActor package enum WindowTiming {
    package enum Area: Sendable { case canvas, histogram, thumbnail }

    /// Pixels or a plot that a view has just put into the window for the first time.
    package struct Update {
        package let area: Area
        package let photo: String
        /// The newest input this picture answers.
        package let input: Double
        /// When the view first asked for it. Nil when it was already in memory.
        package let requested: Double?
        /// False while a smaller placeholder stands in for the full preview.
        package let complete: Bool
    }

    /// Set to the event timestamp as each input is dispatched.
    package static var input = 0.0
    package static var sliders = [String: CGRect]()
    package static var shown: (Update) -> Void = { _ in }
    /// Every wait for a renderer, however it ended.
    package static var waited: (Area, _ start: Double, _ end: Double) -> Void = { _, _, _ in }
    /// The selected photo according to the library, not to the view being timed.
    package static var current: () -> String? = { nil }

    private static var answers = [ObjectIdentifier: (input: Double, requested: Double)]()
    package static var submitted: (Update, CAMetalDrawable) -> Void = { _, _ in }
    private static var plot: (input: Double, requested: Double, photo: String)?

    static func rendered(_ image: CGImage, input: Double, requested: Double) {
        answers[ObjectIdentifier(image)] = (input, requested)
    }

    static func thumbnail(_ image: CGImage?, photo: String) {
        guard let image, let answer = answers.removeValue(forKey: ObjectIdentifier(image)) else { return }
        shown(Update(area: .thumbnail, photo: photo, input: answer.input, requested: answer.requested, complete: true))
    }

    static func plotted(photo: String, input: Double, requested: Double) { plot = (input, requested, photo) }

    /// Called while the histogram draws.
    static func drewHistogram() {
        guard let plot else { return }
        self.plot = nil
        shown(Update(area: .histogram, photo: plot.photo, input: plot.input, requested: plot.requested, complete: true))
    }
}
#endif
