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

    private func change(_ command: Int, _ style: UInt32) {
        guard WorkspaceKeys.finishEntry() else { return }
        var list = value?.value ?? sg_glow_list()
        lib.selectedGlow = sg_glow_edit(&list, lib.selectedGlow, UInt32(command), style)
        guard command != SG_GLOW_SELECT else { return }
        value = list.count == 0 ? nil : GlowList(list)
        folded = false
        finish()
    }

    private func slider(_ title: String, _ key: WritableKeyPath<sg_glow, Float>,
                        _ range: ClosedRange<Double> = 0...100, neutral: Double = 0) -> some View {
        let binding = Binding<Double>(get: {
            value?.shown(lib.selectedGlow).map { Double($0[keyPath: key]) } ?? neutral
        }, set: { amount in
            guard let style = value?.shown(lib.selectedGlow)?.style else { return }
            value = value?.setting(key, to: Float(amount), on: style)
        })
        return DevelopSlider(title, value: binding, range: range, neutral: neutral)
    }

    private func row(_ item: sg_glow, shown: Bool) -> some View {
        let name = styles[Int(item.style)]
        return HStack(spacing: Style.groupGap) {
            SidebarRow(title: name, selected: shown) { change(SG_GLOW_SELECT, item.style) }
                .simultaneousGesture(TapGesture(count: 2).onEnded { change(SG_GLOW_RESET, item.style) })
                .help("Double-click to reset " + name)
            Button { change(SG_GLOW_TOGGLE, item.style) } label: {
                Image(systemName: item.enabled ? "eye" : "eye.slash")
            }.help((item.enabled ? "Hide " : "Show ") + name).accessibilityLabel((item.enabled ? "Hide " : "Show ") + name)
            Button { change(SG_GLOW_REMOVE, item.style) } label: {
                Image(systemName: "trash")
            }.help("Delete " + name).accessibilityLabel("Delete " + name)
        }.foregroundStyle(item.enabled ? Color.ink : .quietInk).frame(height: Style.row)
            .padding(.leading, Style.axis - Style.indent)
    }

    var body: some View {
        let glows = value?.glows ?? [], shown = value?.shown(lib.selectedGlow)
        let count = glows.count, open = count > 0 && !folded
        VStack(spacing: 0) {
            Button { folded.toggle() } label: { SectionHeader(title: "Glow", open: count > 0 ? open : nil) }
                .disabled(count == 0).foregroundStyle(count > 0 ? Color.ink : .quietInk)
                .accessibilityValue(count == 0 ? "Empty" : open ? "Expanded" : "Collapsed")
                .overlay(alignment: .leading) { PanelEye(title: "Glow", lib: lib, inUse: value?.active == true) }
                .overlay(alignment: .trailing) {
                    HeadingMenu(title: "Add a glow", shown: true, photo: lib.current) { close in
                        ForEach(styles.indices.filter { i in !glows.contains { $0.style == i } }, id: \.self) { i in
                            Button(styles[i]) { close(); change(SG_GLOW_ADD, UInt32(i)) }
                        }
                    }
                    .disabled(count == styles.count)
                    .padding(.trailing, layout.panelInset + (count > 0 ? 18 : 0))
                }
            if open {
                VStack(spacing: 0) {
                    ForEach(glows, id: \.style) { row($0, shown: $0.style == shown?.style) }
                    if let item = shown {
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
        .onChange(of: count) { folded = false }
        .onChange(of: lib.current) { if folded { folded = false } }
    }
}

extension sg_glow {
    /// Motion and Streak alone have a direction and a width across it.
    var directional: Bool { style == 3 || style == 4 }
}
