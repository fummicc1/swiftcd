import Foundation
import Testing
@testable import SwiftCDCore

@Suite struct SelfHealTests {
    let deployment = ResourceRef(group: "apps", kind: "Deployment", name: "web")
    let service = ResourceRef(group: "", kind: "Service", name: "web")

    private func makeController(
        selfHeal: Bool = true,
        prune: Bool = false,
        automated: Bool = true,
        git: FakeGit,
        cluster: FakeCluster,
        workDirectory: URL? = nil,
        log: LogRecorder = LogRecorder()
    ) throws -> AppController {
        let app = Application(
            name: "demo",
            source: .init(repoURL: "/unused", path: "manifests"),
            destination: .init(namespace: "demo"),
            syncPolicy: .init(automated: automated, prune: prune, selfHeal: selfHeal))
        return AppController(
            app: app, git: git, cluster: cluster, workDirectory: try workDirectory ?? temporaryDirectory(),
            log: { log.record($0) })
    }

    private func gitWithDeployment() -> FakeGit {
        FakeGit(files: ["manifests/deploy.yaml": deploymentYAML()])
    }

    @Test func noDriftMeansNoSelfHealApply() async throws {
        let cluster = FakeCluster()
        let controller = try makeController(git: gitWithDeployment(), cluster: cluster)
        await controller.refresh()

        let status = await controller.refresh()

        #expect(cluster.appliedCount == 1)
        #expect(status.sync == .synced)
    }

    @Test func changedFieldIsRevertedOnTheNextRefresh() async throws {
        let cluster = FakeCluster()
        let controller = try makeController(git: gitWithDeployment(), cluster: cluster)
        await controller.refresh()

        cluster.drift(deployment)
        let status = await controller.refresh()

        #expect(cluster.appliedCount == 2)
        #expect(status.sync == .synced)
        #expect(status.lastSyncedRevision == "aaaaaaa")
        #expect(status.error == nil)
    }

    @Test func deletedResourceIsRecreatedWithinOneRefresh() async throws {
        let cluster = FakeCluster()
        let controller = try makeController(git: gitWithDeployment(), cluster: cluster)
        await controller.refresh()

        cluster.remove(deployment)
        let status = await controller.refresh()

        #expect(cluster.appliedCount == 2)
        #expect(cluster.existingRefs.contains(deployment))
        #expect(status.sync == .synced)
        #expect(status.health == .healthy)
    }

    @Test func unmatchedDiffStillTriggersSelfHeal() async throws {
        let cluster = FakeCluster()
        let controller = try makeController(git: gitWithDeployment(), cluster: cluster)
        await controller.refresh()

        cluster.driftWithoutResource()
        let status = await controller.refresh()

        #expect(cluster.appliedCount == 2)
        #expect(status.sync == .synced)
    }

    @Test func handCreatedResourceIsPrunedWhenPruneIsOn() async throws {
        let cluster = FakeCluster()
        let controller = try makeController(prune: true, git: gitWithDeployment(), cluster: cluster)
        await controller.refresh()

        cluster.create(service)
        let status = await controller.refresh()

        #expect(cluster.deleted == [service])
        #expect(cluster.appliedCount == 2)
        #expect(status.sync == .synced)
    }

    @Test func handCreatedResourceIsKeptWhenPruneIsOff() async throws {
        let cluster = FakeCluster()
        let controller = try makeController(prune: false, git: gitWithDeployment(), cluster: cluster)
        await controller.refresh()

        cluster.create(service)
        await controller.refresh()
        let status = await controller.refresh()

        #expect(cluster.appliedCount == 1)
        #expect(cluster.deleted.isEmpty)
        #expect(status.sync == .outOfSync)
        #expect(status.resources.first { $0.ref == service }?.requiresPruning == true)
    }

    @Test func selfHealWritesALogLine() async throws {
        let cluster = FakeCluster()
        let log = LogRecorder()
        let controller = try makeController(git: gitWithDeployment(), cluster: cluster, log: log)
        await controller.refresh()

        cluster.drift(deployment)
        await controller.refresh()

        #expect(log.messages == ["self-heal: demo drifted from aaaaaaa, applying it again"])
    }

    @Test func withoutSelfHealNothingIsLogged() async throws {
        let cluster = FakeCluster()
        let log = LogRecorder()
        let controller = try makeController(selfHeal: false, git: gitWithDeployment(), cluster: cluster, log: log)
        await controller.refresh()

        cluster.drift(deployment)
        await controller.refresh()

        #expect(cluster.appliedCount == 1)
        #expect(log.messages.isEmpty)
    }

    @Test(arguments: [true, false])
    func statusExposesSelfHeal(selfHeal: Bool) async throws {
        let controller = try makeController(selfHeal: selfHeal, git: gitWithDeployment(), cluster: FakeCluster())

        #expect(await controller.status.selfHeal == selfHeal)
    }

    @Test func newRevisionIsStillSyncedByTheExistingRule() async throws {
        let git = gitWithDeployment()
        let cluster = FakeCluster()
        let log = LogRecorder()
        let controller = try makeController(git: git, cluster: cluster, log: log)
        await controller.refresh()

        git.commit(files: ["manifests/deploy.yaml": deploymentYAML(replicas: 3)], sha: "bbbbbbb")
        let status = await controller.refresh()

        #expect(cluster.appliedCount == 2)
        #expect(status.lastSyncedRevision == "bbbbbbb")
        #expect(log.messages.isEmpty)
    }

    @Test func selfHealWithoutAutomatedDoesNothing() async throws {
        let cluster = FakeCluster()
        let controller = try makeController(automated: false, git: gitWithDeployment(), cluster: cluster)
        await controller.sync()

        cluster.remove(deployment)
        let status = await controller.refresh()

        #expect(cluster.appliedCount == 1)
        #expect(status.sync == .outOfSync)
    }

    @Test func failedSelfHealIsReportedAndRetried() async throws {
        let cluster = FakeCluster()
        let controller = try makeController(git: gitWithDeployment(), cluster: cluster)
        await controller.refresh()

        cluster.drift(deployment)
        cluster.applyError = SwiftCDError.invalidManifest("boom")
        let failed = await controller.refresh()

        #expect(failed.error?.contains("boom") == true)
        #expect(failed.sync == .unknown)
        #expect(cluster.appliedCount == 1)

        cluster.applyError = nil
        let retried = await controller.refresh()

        #expect(retried.error == nil)
        #expect(retried.sync == .synced)
        #expect(cluster.appliedCount == 2)
    }

    @Test func manualSyncIsUnaffected() async throws {
        let cluster = FakeCluster()
        let controller = try makeController(prune: false, git: gitWithDeployment(), cluster: cluster)
        await controller.refresh()

        cluster.create(service)
        await controller.sync()

        #expect(cluster.appliedCount == 2)
        #expect(cluster.deleted.isEmpty)
    }

    @Test func selfHealAppliesAfterRestart() async throws {
        let git = gitWithDeployment()
        let cluster = FakeCluster()
        let workDirectory = try temporaryDirectory()
        try await makeController(git: git, cluster: cluster, workDirectory: workDirectory).refresh()

        cluster.drift(deployment)
        let status = try await makeController(git: git, cluster: cluster, workDirectory: workDirectory).refresh()

        #expect(cluster.appliedCount == 2)
        #expect(status.sync == .synced)
    }

    @Test func stateWrittenBeforeSelfHealStillLoads() async throws {
        let git = gitWithDeployment()
        let cluster = FakeCluster()
        let workDirectory = try temporaryDirectory()
        try await makeController(selfHeal: false, git: git, cluster: cluster, workDirectory: workDirectory).refresh()
        try removeSelfHealKey(from: workDirectory.appendingPathComponent("state.json"))

        let restarted = try makeController(selfHeal: false, git: git, cluster: cluster, workDirectory: workDirectory)
        cluster.drift(deployment)
        let status = await restarted.refresh()

        #expect(status.lastSyncedRevision == "aaaaaaa")
        #expect(cluster.appliedCount == 1)
        #expect(status.sync == .outOfSync)
    }

    @Test func enablingSelfHealDiscardsTheSavedRecordWithoutApplying() async throws {
        let git = gitWithDeployment()
        let cluster = FakeCluster()
        let workDirectory = try temporaryDirectory()
        try await makeController(selfHeal: false, git: git, cluster: cluster, workDirectory: workDirectory).refresh()

        let restarted = try makeController(selfHeal: true, git: git, cluster: cluster, workDirectory: workDirectory)
        #expect(await restarted.status.lastSyncedRevision == nil)
        let status = await restarted.refresh()

        #expect(cluster.appliedCount == 1)
        #expect(status.sync == .synced)
    }

    /// Rewrites the file into the shape written before `selfHeal` existed.
    private func removeSelfHealKey(from file: URL) throws {
        var state = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var app = try #require(state["app"] as? [String: Any])
        var syncPolicy = try #require(app["syncPolicy"] as? [String: Any])
        #expect(syncPolicy.removeValue(forKey: "selfHeal") != nil)
        app["syncPolicy"] = syncPolicy
        state["app"] = app
        try JSONSerialization.data(withJSONObject: state).write(to: file)
    }
}
