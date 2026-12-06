import ArgumentParser
import Foundation
import Hummingbird
import SwiftCDCore

@main
struct SwiftCDServer: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "swiftcd-server",
        abstract: "A mini ArgoCD server that syncs manifests from Git to a local Kubernetes cluster")

    @Option(help: "Directory containing the Application definitions (*.yaml)")
    var apps: String = "examples/apps"

    @Option(help: "Host to listen on")
    var host: String = "127.0.0.1"

    @Option(help: "Port to listen on")
    var port: Int = 8080

    @Option(help: "Reconcile interval in seconds")
    var interval: Int = 30

    @Option(help: "Timeout in seconds for each git or kubectl command")
    var commandTimeout: Int = 120

    @Option(help: "Working directory for clones and state")
    var workDir: String = "~/.swiftcd"

    // Defaults to the kind context so that nothing is applied to an everyday or production cluster by mistake.
    @Option(help: "kubectl context")
    var context: String = "kind-swiftcd"

    func run() async throws {
        let appsURL = URL(fileURLWithPath: apps).standardizedFileURL
        let applications = try ApplicationLoader.load(from: appsURL)
        print("loaded \(applications.count) application(s) from \(appsURL.path): \(applications.map(\.name).joined(separator: ", "))")

        let runner = ProcessRunner(timeout: .seconds(commandTimeout))
        let store = AppStore(
            apps: applications,
            git: CLIGitClient(runner: runner),
            cluster: KubectlClient(runner: runner, context: context),
            workDirectory: URL(fileURLWithPath: NSString(string: workDir).expandingTildeInPath),
            interval: .seconds(interval),
            // print is block-buffered when stdout is a pipe or a file, which would delay log lines until exit.
            log: { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) })
        await store.startAll()

        let router = Router()
        Routes.register(on: router, store: store)

        let app = Hummingbird.Application(
            router: router,
            configuration: .init(address: .hostname(host, port: port)))
        print("SwiftCD UI: http://\(host):\(port)")
        try await app.runService()
        await store.stopAll()
    }
}
