import ArgumentParser
import Foundation

struct SwiftTool: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ops", subcommands: [Manage.self])
    @Flag var dryRun = false
    func run() {
        let env = ProcessInfo.processInfo.environment["ROOT"]
        let ignored = other.getenv("CLIENT_ONLY")
        let sample = CommandLine.arguments[0]
    }
}

struct Manage: ParsableCommand {
    static let configuration = CommandConfiguration(subcommands: [ListUsers.self])
    @Option(name: [.short, .customLong("server")]) var host: String
    func run() {
        let token = getenv("TOKEN")
        let arg = CommandLine.arguments[
            2
        ]
    }
}

struct ListUsers: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: #"list"#)
    @Argument var teamID: String
    @Flag(name: .customShort("x")) var extended = false
    func run() async throws {
        let key = ProcessInfo.processInfo.environment[
            #"API_KEY"#
        ]
        let other = client.ProcessInfo.processInfo.environment["NOT_ENV"]
        let ignored = client.CommandLine.arguments[4]
    }
}

struct Unregistered: ParsableCommand {
    @Flag var ghost = false
}
struct Document {
    @Option var unrelated: String
}
