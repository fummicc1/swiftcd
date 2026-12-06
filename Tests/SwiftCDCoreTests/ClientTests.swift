import Foundation
import Testing
@testable import SwiftCDCore

@Suite struct KubectlClientTests {
    @Test func identifiesChangedResourcesFromDiffOutput() {
        let output = """
        diff -u -N /tmp/LIVE-123/apps.v1.Deployment.demo.web /tmp/MERGED-123/apps.v1.Deployment.demo.web
        --- /tmp/LIVE-123/apps.v1.Deployment.demo.web
        +++ /tmp/MERGED-123/apps.v1.Deployment.demo.web
        -  replicas: 1
        +  replicas: 3
        diff -u -N /tmp/LIVE-123/v1.ConfigMap.demo.web /tmp/MERGED-123/v1.ConfigMap.demo.web
        """
        let deployment = ResourceRef(group: "apps", kind: "Deployment", name: "web")
        let service = ResourceRef(group: "", kind: "Service", name: "web")
        let configMap = ResourceRef(group: "", kind: "ConfigMap", name: "web")

        let result = KubectlClient.parseDiffTargets(output, candidates: [deployment, service, configMap], namespace: "demo")

        #expect(result == [deployment, configMap])
    }

    @Test func aResourceWhoseNameOnlySharesASuffixIsNotMarkedChanged() {
        let output = "diff -u -N /tmp/LIVE-1/v1.Service.demo.guest.book /tmp/MERGED-1/v1.Service.demo.guest.book"
        let book = ResourceRef(group: "", kind: "Service", name: "book")
        let guestBook = ResourceRef(group: "", kind: "Service", name: "guest.book")

        let result = KubectlClient.parseDiffTargets(output, candidates: [book, guestBook], namespace: "demo")

        #expect(result == [guestBook])
    }

    @Test func resourcesWithTheSameKindAndNameInDifferentGroupsAreDistinguished() {
        let output = "diff -u -N /tmp/LIVE-1/example.com.v1.Deployment.demo.web /tmp/MERGED-1/example.com.v1.Deployment.demo.web"
        let apps = ResourceRef(group: "apps", kind: "Deployment", name: "web")
        let core = ResourceRef(group: "", kind: "Deployment", name: "web")
        let custom = ResourceRef(group: "example.com", kind: "Deployment", name: "web")

        let result = KubectlClient.parseDiffTargets(output, candidates: [apps, core, custom], namespace: "demo")

        #expect(result == [custom])
    }

    @Test func fileNamesFromAnotherNamespaceAreIgnored() {
        let output = "diff -u -N /tmp/LIVE-1/v1.Service.other.web /tmp/MERGED-1/v1.Service.other.web"
        let service = ResourceRef(group: "", kind: "Service", name: "web")

        #expect(KubectlClient.parseDiffTargets(output, candidates: [service], namespace: "demo").isEmpty)
    }

    @Test func clusterScopedResourcesAreMatchedByAnEmptyNamespace() {
        let output = """
        diff -u -N /tmp/LIVE-1/rbac.authorization.k8s.io.v1.ClusterRole..reader /tmp/MERGED-1/rbac.authorization.k8s.io.v1.ClusterRole..reader
        """
        let clusterRole = ResourceRef(group: "rbac.authorization.k8s.io", kind: "ClusterRole", name: "reader")

        #expect(KubectlClient.parseDiffTargets(output, candidates: [clusterRole], namespace: "demo") == [clusterRole])
    }

    @Test func parsesGetOutputAsSingleObjectOrList() throws {
        let single = #"{"apiVersion":"v1","kind":"Service","metadata":{"name":"web"}}"#
        #expect(try KubectlClient.parseLiveObjects(Data(single.utf8)).map(\.ref) == [
            ResourceRef(group: "", kind: "Service", name: "web"),
        ])

        let list = #"{"apiVersion":"v1","kind":"List","items":[{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"a"}},{"apiVersion":"v1","kind":"Service","metadata":{"name":"b"}}]}"#
        #expect(try KubectlClient.parseLiveObjects(Data(list.utf8)).map(\.ref.name) == ["a", "b"])
    }
}

@Suite struct ProcessRunnerTests {
    @Test func commandFinishingInTimeReturnsItsResult() async throws {
        let result = try await ProcessRunner(timeout: .seconds(5)).run(["echo", "hello"], in: nil)

        #expect(result.exitCode == 0)
        #expect(result.stdout == "hello\n")
    }

    @Test func commandExceedingTheTimeoutIsTerminatedWithAnError() async throws {
        let runner = ProcessRunner(timeout: .milliseconds(200))
        let clock = ContinuousClock()

        let elapsed = await clock.measure {
            await #expect(throws: CommandTimeoutError.self) {
                try await runner.run(["sleep", "10"], in: nil)
            }
        }

        #expect(elapsed < .seconds(5))
    }
}

@Suite struct CLIGitClientTests {
    private let runner = ProcessRunner()

    private func makeRepo() async throws -> URL {
        let repo = try temporaryDirectory()
        try await runner.runChecked(["git", "init", "--quiet", "-b", "main", repo.path])
        try await commit(in: repo, file: "a.txt", content: "v1", message: "first")
        return repo
    }

    private func commit(in repo: URL, file: String, content: String, message: String) async throws {
        try content.write(to: repo.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await runner.runChecked(["git", "-C", repo.path, "add", "."])
        try await runner.runChecked([
            "git", "-C", repo.path, "-c", "user.name=test", "-c", "user.email=test@example.com",
            "commit", "--quiet", "-m", message,
        ])
    }

    @Test func clonesChecksOutLatestCommitAndFetchesNewCommits() async throws {
        let repo = try await makeRepo()
        let checkout = try temporaryDirectory().appendingPathComponent("checkout")
        let git = CLIGitClient()

        let first = try await git.checkout(repoURL: repo.path, revision: "main", into: checkout)
        #expect(first.message == "first")
        #expect(try String(contentsOf: checkout.appendingPathComponent("a.txt"), encoding: .utf8) == "v1")

        try await commit(in: repo, file: "a.txt", content: "v2", message: "second")
        let second = try await git.checkout(repoURL: repo.path, revision: "main", into: checkout)
        #expect(second.message == "second")
        #expect(second.sha != first.sha)
        #expect(try String(contentsOf: checkout.appendingPathComponent("a.txt"), encoding: .utf8) == "v2")

        let head = try await git.checkout(repoURL: repo.path, revision: "HEAD", into: checkout)
        #expect(head.sha == second.sha)
    }

    @Test func unknownRevisionThrows() async throws {
        let repo = try await makeRepo()
        let checkout = try temporaryDirectory().appendingPathComponent("checkout")

        await #expect(throws: SwiftCDError.revisionNotFound("nope")) {
            try await CLIGitClient().checkout(repoURL: repo.path, revision: "nope", into: checkout)
        }
    }
}

@Suite struct ApplicationLoaderTests {
    @Test func loadsDefinitionsAndExpandsRelativeRepoURL() throws {
        let dir = try temporaryDirectory()
        try """
        name: guestbook
        source:
          repoURL: ../repo
          path: guestbook
        destination:
          namespace: guestbook
        syncPolicy:
          automated: true
        """.write(to: dir.appendingPathComponent("guestbook.yaml"), atomically: true, encoding: .utf8)

        let apps = try ApplicationLoader.load(from: dir)

        #expect(apps.count == 1)
        #expect(apps[0].source.repoURL == dir.deletingLastPathComponent().appendingPathComponent("repo").standardizedFileURL.path)
        #expect(apps[0].source.targetRevision == "HEAD")
        #expect(apps[0].syncPolicy.automated)
        #expect(!apps[0].syncPolicy.selfHeal)
    }

    private func load(syncPolicy: String) throws -> [Application] {
        let dir = try temporaryDirectory()
        try """
        name: heal
        source: { repoURL: ../repo }
        destination: { namespace: heal }
        syncPolicy: \(syncPolicy)
        """.write(to: dir.appendingPathComponent("heal.yaml"), atomically: true, encoding: .utf8)
        return try ApplicationLoader.load(from: dir)
    }

    @Test func loadsSelfHeal() throws {
        let apps = try load(syncPolicy: "{ automated: true, selfHeal: true }")

        #expect(apps[0].syncPolicy.selfHeal)
    }

    @Test(arguments: ["{ selfHeal: true }", "{ automated: false, selfHeal: true }"])
    func selfHealWithoutAutomatedIsRejected(syncPolicy: String) throws {
        #expect(throws: SwiftCDError.invalidManifest("application 'heal': selfHeal requires automated: true")) {
            try load(syncPolicy: syncPolicy)
        }
    }

    @Test func keepsURLRepoURLAsIs() {
        let base = URL(fileURLWithPath: "/base")
        #expect(ApplicationLoader.resolveRepoURL("https://github.com/a/b.git", relativeTo: base) == "https://github.com/a/b.git")
        #expect(ApplicationLoader.resolveRepoURL("/abs/repo", relativeTo: base) == "/abs/repo")
    }
}
