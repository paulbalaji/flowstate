import Darwin
import FlowstateCommand

@main enum CLIEntry {
    static func main() async {
        exit(await FlowstateCommand.run())
    }
}
