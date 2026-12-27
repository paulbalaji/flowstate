import Grain
import GrainZig
import SwiftUI

struct GlowPanel: View {
    @Binding var value: GlowList?
    let lib: Library
    @Environment(\.inspectorLayout) private var layout
    @Environment(\.finishEdit) private var finish
    @ViewState private var folded = false
    private let styles = ["Diffusion", "Bloom", "Halation", "Motion", "Streak"]

    private func change(_ command: Int, _ index: UInt32) {
        guard WorkspaceKeys.finishEntry() else { return }
        var list = value?.value ?? sg_glow_list()
        lib.selectedGlow = sg_glow_edit(&list, lib.selectedGlow, UInt32(command), index)
        guard command != SG_GLOW_SELECT, let next = try? GlowList(list) else { return }
        value = list.count == 0 ? nil : next
        folded = false
        finish()
    }

    private func slider(_ title: String, _ key: WritableKeyPath<sg_glow, Float>,
                        _ range: ClosedRange<Double> = 0...100, neutral: Double = 0) -> some View {
        let binding = Binding<Double>(get: {
            guard let entry = value?.entry(lib.selectedGlow) else { return neutral }
            return Double(entry[keyPath: key])
        }, set: { amount in
            guard var list = value?.value, lib.selectedGlow < list.count else { return }
            withUnsafeMutableBytes(of: &list.entries) {
                $0.bindMemory(to: sg_glow.self)[Int(lib.selectedGlow)][keyPath: key] = Float(amount)
            }
            if let next = try? GlowList(list) { value = next }
        })
        return DevelopSlider(title, value: binding, range: range, neutral: neutral)
    }

    private func row(_ index: UInt32, _ item: sg_glow) -> some View {
        let name = styles[Int(item.style)]
        return HStack(spacing: Style.groupGap) {
            SidebarRow(title: name, selected: index == lib.selectedGlow) { change(SG_GLOW_SELECT, index) }
                .simultaneousGesture(TapGesture(count: 2).onEnded { change(SG_GLOW_RESET, index) })
                .help("Double-click to reset " + name)
            Button { change(SG_GLOW_TOGGLE, index) } label: {
                Image(systemName: item.enabled ? "eye" : "eye.slash")
            }.help((item.enabled ? "Hide " : "Show ") + name).accessibilityLabel((item.enabled ? "Hide " : "Show ") + name)
            Button { change(SG_GLOW_REMOVE, index) } label: {
                Image(systemName: "trash")
            }.help("Delete " + name).accessibilityLabel("Delete " + name)
        }.foregroundStyle(item.enabled ? Color.ink : .quietInk).frame(height: Style.row)
            .padding(.leading, Style.axis - Style.indent)
    }

    var body: some View {
        let count = value?.value.count ?? 0
        let open = count > 0 && !folded
        VStack(spacing: 0) {
            Button { folded.toggle() } label: { SectionHeader(title: "Glow", open: count > 0 ? open : nil) }
                .disabled(count == 0).foregroundStyle(count > 0 ? Color.ink : .quietInk)
                .accessibilityValue(count == 0 ? "Empty" : open ? "Expanded" : "Collapsed")
                .overlay(alignment: .leading) { PanelEye(title: "Glow", lib: lib, inUse: value?.active == true) }
                .overlay(alignment: .trailing) {
                    HeadingMenu(title: "Add a glow", shown: true) { close in
                        ForEach(styles.indices, id: \.self) { i in
                            Button(styles[i]) { close(); change(SG_GLOW_ADD, UInt32(i)) }
                        }
                    }
                    .disabled(count >= SG_MAX_GLOWS)
                    .padding(.trailing, layout.panelInset + (count > 0 ? 18 : 0))
                }
            if open {
                VStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { index in
                        if let entry = value?.entry(index) { row(index, entry) }
                    }
                    if let item = value?.entry(lib.selectedGlow) {
                        VStack(spacing: 0) {
                            slider("Amount", \.amount)
                            slider("Range", \.range, neutral: 50)
                            slider("Spread", \.spread, neutral: 50)
                            slider("Warmth", \.warmth, -100...100)
                            if item.directional {
                                slider("Softness", \.softness, neutral: 50)
                                slider("Direction", \.direction, -180...180)
                            }
                        }.adjustmentGroup("Glow").padding(.top, Style.groupGap)
                    }
                }.padding(.horizontal, layout.panelInset).padding(.bottom, 14)
            }
        }
        .onChange(of: count) {
            var list = value?.value ?? sg_glow_list()
            lib.selectedGlow = sg_glow_edit(&list, lib.selectedGlow, UInt32(SG_GLOW_SELECT), lib.selectedGlow)
            folded = false
        }
    }
}

extension sg_glow {
    /// Motion and Streak alone have a direction and a width across it.
    var directional: Bool { style == 3 || style == 4 }
}

extension GlowList {
    func entry(_ index: UInt32) -> sg_glow? {
        let list = value
        guard index < list.count else { return nil }
        return withUnsafeBytes(of: list.entries) { $0.bindMemory(to: sg_glow.self)[Int(index)] }
    }
}
