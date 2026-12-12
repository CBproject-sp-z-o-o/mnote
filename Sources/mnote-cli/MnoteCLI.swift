import ArgumentParser
import MnoteCore

@main struct MnoteCLI: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mnote-cli", abstract: "mnote command line (rnote-cli parity)")
}
