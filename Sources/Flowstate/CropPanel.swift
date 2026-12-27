import Grain
import SwiftUI

struct CropPanel: View {
    @Environment(\.accessibilityReduceMotion) private var still
    let lib: Library
    private var crop: CropSession { lib.crop }

    var body: some View {
        @Bindable var crop = lib.crop
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Text("Aspect").foregroundStyle(Color.quietInk).frame(width: Style.axis - 7, alignment: .trailing)
                StudioPicker("Aspect", selection: $crop.shape, options: CropShape.allCases) { $0.rawValue }
                button("arrow.left.arrow.right", "Swap width and height (X)") { crop.swap() }.disabled(!crop.canSwap)
                button(crop.locked ? "lock.fill" : "lock.open", crop.locked ? "Unlock the shape" : "Lock the shape", active: crop.locked) { crop.locked.toggle() }
            }
            DevelopSlider("Angle", value: $crop.angle, range: -45...45, digits: 2, unit: "°")
                .environment(\.finishEdit, { withAnimation(still ? nil : .easeOut(duration: 0.18)) { crop.finish() } })
            HStack(spacing: 6) {
                button("level", "Straighten, draw along the horizon (or hold ⌘ and drag)", name: "Straighten",
                       active: crop.levelling) { crop.toggleLevel() }
                button("rotate.left", "Rotate left (⌘[)", name: "Rotate left") { lib.rotateCrop(-1) }
                button("rotate.right", "Rotate right (⌘])", name: "Rotate right") { lib.rotateCrop(1) }
                Spacer(minLength: 0)
                Button("Cancel") { lib.send(.escape) }.help("Cancel crop (Esc)")
                Button("Done") { lib.send(.finishTool) }.buttonStyle(StudioButtonStyle(primary: true))
                    .help("Apply crop (Return)")
            }
            .buttonStyle(StudioButtonStyle()).padding(.top, 3)
        }
        .padding(.horizontal, Style.edge).padding(.vertical, 5)
        .adjustmentGroup("Crop")
    }

    private func button(_ icon: String, _ help: String, name: String? = nil, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 13)) }
            .buttonStyle(ToolButtonStyle(active: active, width: 24)).help(help).accessibilityLabel(name ?? help)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}
