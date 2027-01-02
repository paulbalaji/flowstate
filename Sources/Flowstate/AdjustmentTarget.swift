import Grain
import SwiftUI

typealias TargetAdjustment = @MainActor (String, Binding<Double>, ClosedRange<Double>, Int) -> Void

private struct TargetKey: EnvironmentKey {
    static let defaultValue: TargetAdjustment = { _, _, _, _ in }
}

private struct SectionKey: EnvironmentKey {
    static let defaultValue = ""
}

private struct ActiveKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var targetAdjustment: TargetAdjustment {
        get { self[TargetKey.self] }
        set { self[TargetKey.self] = newValue }
    }

    var adjustmentSection: String {
        get { self[SectionKey.self] }
        set { self[SectionKey.self] = newValue }
    }

    var activeAdjustment: String? {
        get { self[ActiveKey.self] }
        set { self[ActiveKey.self] = newValue }
    }
}

// Rows such as “Amount” recur in several sections. Qualify each label on the
// way out and strip the matching prefix on the way back to the selected row.
private struct AdjustmentGroup: ViewModifier {
    let name: String
    @Environment(\.adjustmentSection) private var parent
    @Environment(\.targetAdjustment) private var target
    @Environment(\.activeAdjustment) private var active

    func body(content: Content) -> some View {
        // VoiceOver needs the full section name on a slider. The path already includes its panel.
        let section = name.hasPrefix(parent + " ") ? String(name.dropFirst(parent.count + 1)) : name
        let prefix = section + "/"
        content
            .environment(\.adjustmentSection, name)
            .environment(\.targetAdjustment, { title, value, range, digits in
                target(prefix + title, value, range, digits)
            })
            .environment(\.activeAdjustment, active.flatMap {
                $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil
            })
    }
}

extension View {
    func adjustmentGroup(_ name: String) -> some View { modifier(AdjustmentGroup(name: name)) }
}

extension Photo {
    var temperatureRange: ClosedRange<Double> { (isRaw ? EditControl.rawTemperature : .temperature).slider.range }
}

struct AdjustmentTarget {
    let name: String
    let value: Binding<Double>
    let scale: SliderScale

    // Keep the target across profile and photo changes, but pause hidden controls.
    @MainActor func available(in lib: Library) -> AdjustmentTarget? {
        guard let photo = lib.active, !lib.originalOffline else { return nil }
        // Only sliders on show move. A tool hides the panels, and the panels its sliders.
        let tools = [("Crop/", lib.cropTool), ("Heal/", lib.healing), (MaskPanel.group + "/", lib.masking)]
        for (group, open) in tools where name.hasPrefix(group) != open { return nil }
        let edits = lib.previewPhoto(photo).edits
        if name.hasPrefix("Glow/") {
            guard let glow = edits.glow?.shown(lib.selectedGlow),
                  glow.directional || name != "Glow/Softness" && name != "Glow/Direction" else { return nil }
        }
        if lib.masking {
            guard let mask = lib.masks.selected, !mask.locked, !lib.masks.newBrush else { return nil }
            if name == MaskPanel.group + "/Feather" {
                guard let part = lib.masks.selectedPartIndex, mask.parts[part].gradient?.radial == true else { return nil }
            }
        }
        if name == "Heal/Threshold" && !lib.heal.showSpots { return nil }
        let profile = edits.profile
        if name.hasPrefix(EditGroup.grayMixer.title + "/") { return profile.isMonochrome ? self : nil }
        if profile.isMonochrome {
            if name == "Basic/Vibrance" || name == "Basic/Saturation" || name.hasPrefix(EditGroup.mixer.title + "/") {
                return nil
            }
        }
        return self
    }

    @MainActor func step(_ direction: Int, coarse: Bool, fine: Bool, in lib: Library) {
        guard let photo = lib.active, lib.draft == nil else { return }
        // The target can outlive the crop panel.
        let crop = name.hasPrefix("Crop/")
        guard !crop || lib.cropTool else { return }
        let current = value.wrappedValue
        let currentScale = name == "Basic/Temp" ? SliderScale(photo.temperatureRange, digits: scale.digits) : scale
        let next = currentScale.stepped(current, direction: direction, coarse: coarse, fine: fine)
        guard next != current else { return }
        value.wrappedValue = next
        if lib.masking { return lib.masks.finishSlider() }
        if crop { lib.crop.finish() }
        else { lib.finishAdjustment(on: photo.id) }
    }
}
