import Foundation
import Grain

enum PhotosCommand {
    struct Row: Encodable {
        let id, name, time, camera: String
        let iso: Double?
        let flag: Flag
        let stars: Int

        init(_ photo: Photo) {
            (id, name, time, camera) = (photo.id.value, photo.name, photo.displayCapture, photo.displayCamera)
            (iso, flag, stars) = (photo.cameraSettings.iso, photo.flag, photo.rating)
        }
    }

    static func photos(_ arguments: Arguments) async throws -> [Row] {
        let path = try arguments.onePath().resolvingSymlinksInPath()
        do {
            let info = try path.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if info.isDirectory == true {
                let engine = PictureCommand.engine()
                let files = try await engine.files(in: [path])
                var rows = [Row]()
                for file in files {
                    do { rows.append(try await Row(engine.inspect(file))) }
                    catch {
                        throw CommandError(.input, file: file, reason: error.localizedDescription,
                                           next: "Check the original in flowstate or list a folder with supported photos.")
                    }
                }
                return rows
            }
            guard info.isRegularFile == true, path.pathExtension.lowercased() == "flowstate" else {
                throw Failure("Choose a folder or a closed .flowstate project.")
            }
            return try Project.read(path, cache: PictureCommand.cache()).map(Row.init)
        } catch let error as CommandError {
            throw error
        } catch {
            let next = path.pathExtension.lowercased() == "flowstate"
                ? "Open the project in a compatible flowstate version, close it and retry."
                : "Choose a readable folder or a closed .flowstate project."
            throw CommandError(.input, file: path, reason: error.localizedDescription, next: next)
        }
    }
}
