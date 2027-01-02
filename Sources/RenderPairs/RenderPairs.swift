import AppKit
import Grain

@main struct RenderPairs {
    private static func locate(_ arguments: [String], commit: Bool) async throws {
        guard arguments.count == 3 else {
            throw Failure("Supply a .flowstate project, the old path and a search folder or chosen replacement.")
        }
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }
        let paths = arguments.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let project = try Project.open(paths[0], cache: scratch)
        guard let photo = try project.load().first(where: { $0.url.path.utf8.elementsEqual(paths[1].path.utf8) }) else {
            throw Failure("The old path is not in this project.")
        }
        if commit {
            let updated = try await project.relink(photo, to: paths[2])
            print("Updated \(updated.count) project record(s).")
        } else {
            let engine = Imaging(previews: project.previews)
            let index = try RelinkIndex(files: await engine.files(in: [paths[2]]))
            let paths = index.matches(for: photo).map(\.path)
            print(String(decoding: try JSONEncoder().encode(paths), as: UTF8.self))
        }
    }

    static func main() async throws {
        reportCrashesHere()
        if let arg = CommandLine.arguments.dropFirst().first, let mode = NativeExport.Mode(rawValue: arg) {
            do {
                try await NativeExport.run(Array(CommandLine.arguments.dropFirst(2)), mode: mode)
            } catch {
                FileHandle.standardError.write(Data("\(mode.camera) export failed: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first?.hasPrefix("--r6-") == true {
            FileHandle.standardError.write(Data("R6 Mark III supports --r6-sdr at 0 or +1 EV only, or --r6-lens at 0 EV.\n".utf8))
            exit(1)
        }
        if let mode = CommandLine.arguments.dropFirst().first, mode == "--find-original" || mode == "--relink" {
            do {
                try await locate(Array(CommandLine.arguments.dropFirst(2)), commit: mode == "--relink")
            } catch {
                FileHandle.standardError.write(Data("Locate failed: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--mirror" {
            do {
                try await ProjectMirror.run(Array(CommandLine.arguments.dropFirst(2)))
            } catch {
                FileHandle.standardError.write(Data("Mirror failed: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        FileHandle.standardError.write(Data("Use flowstate render --pairs for a comparison manifest.\n".utf8))
        exit(2)
    }
}
