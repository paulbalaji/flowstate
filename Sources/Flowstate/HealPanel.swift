import Grain
import GrainZig
import SwiftUI

extension Library {
    func repairSize(_ photo: Photo) -> (width: Int, height: Int) {
        let size = engineFrame(photo)?.originalSize ?? photo.uprightSize
        return (Int(size.width), Int(size.height))
    }
}

@MainActor @Observable
final class HealTool {
    var selected: Int?
    var hidden = false
    var showSpots = false
    var threshold = 50.0
    var brush = sg_repair(pin: sg_spot_pin(target: .init(), source: .init(), size: 0.025),
                          feather: 0.5, opacity: 1, clone: false)

    @ObservationIgnored weak var drag: HealInput.SpotView?
    @ObservationIgnored weak var staged: Library?

    @discardableResult
    func cancelDrag() -> Bool {
        let active = drag != nil || staged != nil
        drag?.clearPath()
        drag = nil
        staged?.draft = nil
        staged = nil
        return active
    }

    func clearSelection() {
        cancelDrag()
        selected = nil
        hidden = false
        showSpots = false
    }

    func item(_ photo: Photo) -> sg_repair {
        guard let selected, let record = photo.edits.repairs else { return brush }
        return (try? record.item(selected)) ?? brush
    }

    func stage(_ lib: Library, _ photo: Photo, command: Int, index: Int, item: sg_repair,
               path: [sg_spot_point] = [], guide: HealGuide? = nil) throws {
        let record = photo.edits.repairs ?? .empty
        let next = try lib.withRepairView(photo) { view, _, _ in
            let edge = max(view.width, view.height)
            return try record.editing(&view, command: command, index: index, item: item, path: path) { set in
                guard let guide else { throw Failure("Could not choose a source.") }
                try RepairRecord.check(sg_spots_choose(set, index, guide.rgb, guide.rgb.count,
                                                       guide.width, guide.height, edge, nil))
            }
        }
        var draft = photo
        draft.edits.repairs = next
        lib.before = false
        lib.draft = draft
        staged = lib
    }

    func finish(_ lib: Library) {
        guard staged === lib, let photo = lib.active, let draft = lib.draft, draft.id == photo.id else { return }
        var edits = photo.edits
        edits.repairs = draft.edits.repairs
        lib.draft = nil
        if photo.edits != edits { lib.commit(photo, edits) }
    }

    func update(_ lib: Library, _ change: (inout sg_repair) -> Void) {
        guard let photo = lib.active, lib.healing else { return }
        var setting = item(lib.previewPhoto(photo))
        change(&setting)
        if let selected, photo.edits.repairs != nil {
            do { try stage(lib, photo, command: SG_REPAIR_UPDATE, index: selected, item: setting) }
            catch { lib.status = error.localizedDescription; return }
        }
        brush = setting
    }

    func handle(_ action: WorkspaceShortcut, in lib: Library) -> Bool {
        switch action {
        case .escape: return cancelDrag()
        case .hideSpots: hidden.toggle()
        case .brushSize where drag != nil, .deleteSpot where drag != nil: return true
        case .brushSize(let step, _):
            update(lib) { $0.pin.size = min(0.08, max(0.001, $0.pin.size + Double(step) * 0.002)) }
            finish(lib)
        case .deleteSpot:
            if let photo = lib.active, let selected, lib.draft == nil {
                do {
                    try stage(lib, photo, command: SG_REPAIR_DELETE, index: selected, item: brush)
                    self.selected = nil
                    finish(lib)
                } catch { lib.status = error.localizedDescription }
            }
        default: return false
        }
        return true
    }
}

struct HealPanel: View {
    let lib: Library
    private var tool: HealTool { lib.heal }
    private var current: sg_repair {
        guard let photo = lib.active else { return tool.brush }
        return tool.item(lib.previewPhoto(photo))
    }

    private func percent(_ key: WritableKeyPath<sg_repair, Float>) -> Binding<Double> {
        Binding(get: { Double(current[keyPath: key]) * 100 }, set: { value in
            tool.update(lib) { $0[keyPath: key] = Float(value / 100) }
        })
    }

    var body: some View {
        @Bindable var tool = tool
        let mode = Binding(get: { current.clone }, set: { clone in
            tool.update(lib) { $0.clone = clone }
            tool.finish(lib)
        })
        let size = Binding(get: { current.pin.size * 1000 }, set: { value in
            tool.update(lib) { $0.pin.size = value / 1000 }
        })
        VStack(alignment: .leading, spacing: 0) {
            TabRow(items: [false, true], selection: mode) { $0 ? "Clone" : "Heal" }
                .frame(height: Style.headerHeight)
            DevelopSlider("Size", value: size, range: 1...80, neutral: 25)
            DevelopSlider("Feather", value: percent(\.feather), range: 0...100, neutral: 50)
            DevelopSlider("Opacity", value: percent(\.opacity), range: 0...100, neutral: 100)
            Toggle("Show Spots", isOn: $tool.showSpots)
                .padding(.leading, Style.axis).frame(height: Style.row).padding(.top, Style.groupGap)
            if tool.showSpots {
                DevelopSlider("Threshold", value: $tool.threshold, range: 0...100, neutral: 50)
            }
            HStack {
                Spacer(minLength: 0)
                Button("Done") { lib.send(.finishTool) }.buttonStyle(StudioButtonStyle(primary: true)).help("Close Heal (Return)")
            }.padding(.top, Style.groupGap)
        }
        .adjustmentGroup("Heal")
        .environment(\.finishEdit, { tool.finish(lib) })
        .padding(.horizontal, Style.edge).padding(.vertical, 5)
    }
}
