import Darwin
import Foundation
import Grain

struct CommandError: LocalizedError {
    enum Code: Int32 { case usage = 2, input = 3, processing = 4, output = 5 }
    let code: Code
    let errorDescription: String?

    init(_ code: Code, _ message: String) {
        self.code = code
        errorDescription = message
    }

    init(_ code: Code, file: URL, reason: String, next: String) {
        self.init(code, "\(file.path) · \(reason) \(next)")
    }
}

struct Arguments {
    private(set) var paths = [URL]()
    private var options = [String: String]()

    init(_ words: ArraySlice<String>, values: Set<String>, switches: Set<String> = []) throws {
        var remaining = words
        while let word = remaining.popFirst() {
            if word == "--" {
                paths += remaining.map { URL(fileURLWithPath: $0).standardizedFileURL }
                break
            }
            guard word.hasPrefix("--") else {
                paths.append(URL(fileURLWithPath: word).standardizedFileURL)
                continue
            }
            guard options[word] == nil else { throw CommandError(.usage, "Repeated option \(word).") }
            if switches.contains(word) { options[word] = "" }
            else if values.contains(word), let value = remaining.popFirst(), !value.hasPrefix("--") { options[word] = value }
            else { throw CommandError(.usage, "Unknown option or missing value for \(word). See flowstate --help.") }
        }
    }

    subscript(_ option: String) -> String? { options[option] }

    func file(_ option: String) -> URL? {
        self[option].map { URL(fileURLWithPath: $0).standardizedFileURL }
    }

    func onePath() throws -> URL {
        guard paths.count == 1 else { throw CommandError(.usage, "Supply exactly one input path.") }
        return paths[0]
    }
}

package enum FlowstateCommand {
    private static let commands: Set<String> = [
        "photos", "preview", "edits", "preset", "render", "mcp", "--help", "-h",
    ]

    package static var requested: Bool {
        guard let command = CommandLine.arguments.dropFirst().first else { return false }
        return commands.contains(command)
    }

    static let usage = """
        flowstate photos FOLDER|PROJECT
        flowstate preview FILE [--jpeg OUTPUT] [--numbers] [--edge PIXELS] [--region X,Y,WIDTH,HEIGHT] [--edits FILE | --record FILE | --preset FILE]
        flowstate edits [FILE [--edits FILE | --record FILE]]
        flowstate preset FILE [--edits FILE | --record FILE] --output OUTPUT.fspreset [--name NAME]
        flowstate render FILE --output OUTPUT [--edits FILE | --record FILE | --preset FILE]
        flowstate mcp --photos FOLDER --export FOLDER [--names] [--save-presets]

        Before connecting: your AI client may send previews off this Mac. By default it gets
        pictures, photo numbers, dimensions and numeric camera settings. --names also shares
        names, dates, GPS coordinates and lens text when present. Originals stay untouched.
        The MCP photos folder can contain up to 2,000 photos. Exports keep the capture time.
        MCP exports use new filenames. There is no delete tool. Add --save-presets to allow preset writes.
        """

    static func emit(_ result: some Encodable) throws {
        var json = try JSONEncoder().encode(result)
        json.append(10)
        try FileHandle.standardOutput.write(contentsOf: json)
    }

    @MainActor package static func run() async -> Int32 {
        reportCrashesHere()
        signal(SIGXFSZ, SIG_IGN)
        let arguments = CommandLine.arguments.dropFirst()
        do {
            switch arguments.first {
            case "--help", "-h":
                FileHandle.standardError.write(Data((usage + "\n").utf8))
            case "photos":
                try await emit(PhotosCommand.photos(Arguments(arguments.dropFirst(), values: [])))
            case "preview":
                let options = try Arguments(arguments.dropFirst(), values: ["--jpeg", "--edge", "--region", "--edits", "--record", "--preset"], switches: ["--numbers"])
                let session = ExportPreviewSession(imaging: PictureCommand.engine())
                try await emit(PictureCommand.preview(options, session: session))
            case "edits":
                try await emit(EditCommands.edits(Arguments(arguments.dropFirst(), values: ["--edits", "--record"])))
            case "preset":
                try await emit(EditCommands.preset(Arguments(arguments.dropFirst(), values: ["--edits", "--record", "--output", "--name"])))
            case "render" where arguments.dropFirst().first == "--pairs":
                let directory = try Arguments(arguments.dropFirst(2), values: []).onePath()
                try await emit(PairBatch.render(directory))
            case "render":
                try await emit(PictureCommand.render(Arguments(arguments.dropFirst(), values: ["--output", "--edits", "--record", "--preset"])))
            case "mcp":
                if ["--help", "-h"].contains(arguments.dropFirst().first ?? "") {
                    FileHandle.standardError.write(Data((usage + "\n").utf8))
                    return 0
                }
                let options = try Arguments(arguments.dropFirst(), values: ["--photos", "--export"], switches: ["--names", "--save-presets"])
                try await MCP(options).run()
            default: throw CommandError(.usage, "Choose a command. See flowstate --help.")
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return (error as? CommandError)?.code.rawValue ?? CommandError.Code.processing.rawValue
        }
        return 0
    }
}
