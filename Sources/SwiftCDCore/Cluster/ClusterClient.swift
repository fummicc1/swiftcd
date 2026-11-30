import Foundation

public struct DiffResult: Sendable, Equatable {
    public var outOfSync: Set<ResourceRef>
    public var hasDiff: Bool

    public init(outOfSync: Set<ResourceRef>, hasDiff: Bool) {
        self.outOfSync = outOfSync
        self.hasDiff = hasDiff
    }
}

public struct LiveObject: Sendable, Equatable {
    public var ref: ResourceRef
    /// The object's JSON as fetched from the cluster.
    public var json: Data

    public init(ref: ResourceRef, json: Data) {
        self.ref = ref
        self.json = json
    }
}

public protocol ClusterClient: Sendable {
    func namespaceExists(_ namespace: String) async throws -> Bool
    func ensureNamespace(_ namespace: String) async throws
    func diff(_ manifests: RenderedManifests, namespace: String) async throws -> DiffResult
    func apply(_ manifests: RenderedManifests, namespace: String) async throws -> String
    func liveObjects(_ manifests: RenderedManifests, namespace: String) async throws -> [LiveObject]
    /// Every resource in the namespace labeled `swiftcd.io/app=<appName>`.
    func managedObjects(appName: String, namespace: String) async throws -> [LiveObject]
    func delete(_ objects: [LiveObject], namespace: String) async throws -> String
}

public struct KubectlClient: ClusterClient {
    public static let fieldManager = "swiftcd"

    private let runner: CommandRunner
    private let context: String?

    public init(runner: CommandRunner = ProcessRunner(), context: String? = nil) {
        self.runner = runner
        self.context = context
    }

    private func kubectl(_ args: [String]) -> [String] {
        ["kubectl"] + (context.map { ["--context", $0] } ?? []) + args
    }

    public func namespaceExists(_ namespace: String) async throws -> Bool {
        let result = try await runner.run(kubectl(["get", "namespace", namespace, "--ignore-not-found", "-o", "name"]), in: nil)
        guard result.exitCode == 0 else {
            throw CommandError(command: ["kubectl", "get", "namespace", namespace], result: result)
        }
        return !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func ensureNamespace(_ namespace: String) async throws {
        if try await namespaceExists(namespace) {
            return
        }
        try await runner.runChecked(kubectl(["create", "namespace", namespace]))
    }

    public func diff(_ manifests: RenderedManifests, namespace: String) async throws -> DiffResult {
        // kubectl fails with "no objects passed" on an empty List; skipping it keeps pruning possible when every manifest is removed from Git.
        guard !manifests.resources.isEmpty else {
            return DiffResult(outOfSync: [], hasDiff: false)
        }
        let args = kubectl([
            "diff", "--server-side", "--force-conflicts", "--field-manager=\(Self.fieldManager)",
            "-n", namespace, "-f", manifests.file.path,
        ])
        let result = try await runner.run(args, in: nil)
        switch result.exitCode {
        case 0:
            return DiffResult(outOfSync: [], hasDiff: false)
        case 1:
            let refs = Self.parseDiffTargets(result.stdout, candidates: manifests.resources, namespace: namespace)
            return DiffResult(outOfSync: refs.isEmpty ? Set(manifests.resources) : refs, hasDiff: true)
        default:
            throw CommandError(command: args, result: result)
        }
    }

    /// `kubectl diff` prints lines like `diff -u -N /tmp/LIVE-x/<group>.<version>.<Kind>.<namespace>.<name> /tmp/MERGED-x/...`,
    /// so the changed resources are identified from those file names.
    /// The leading `<group>.` is absent for the core group, and `<namespace>` is empty for cluster-scoped resources.
    static func parseDiffTargets(_ output: String, candidates: [ResourceRef], namespace: String) -> Set<ResourceRef> {
        let targets = output.split(separator: "\n")
            .filter { $0.hasPrefix("diff ") }
            .compactMap { $0.split(separator: " ").last?.split(separator: "/").last.map(String.init) }

        return Set(candidates.filter { ref in
            targets.contains { target in
                [namespace, ""].contains { diffFileName(target, matches: ref, namespace: $0) }
            }
        })
    }

    private static func diffFileName(_ fileName: String, matches ref: ResourceRef, namespace: String) -> Bool {
        let prefix = ref.group.isEmpty ? "" : "\(ref.group)."
        let suffix = ".\(ref.kind).\(namespace).\(ref.name)"
        guard fileName.hasPrefix(prefix), fileName.hasSuffix(suffix),
              fileName.count > prefix.count + suffix.count else {
            return false
        }
        // Group and name may contain dots but the version never does, so a single dot-free segment must remain between them.
        return !fileName.dropFirst(prefix.count).dropLast(suffix.count).contains(".")
    }

    public func apply(_ manifests: RenderedManifests, namespace: String) async throws -> String {
        guard !manifests.resources.isEmpty else {
            return ""
        }
        let result = try await runner.runChecked(kubectl([
            "apply", "--server-side", "--force-conflicts", "--field-manager=\(Self.fieldManager)",
            "-n", namespace, "-f", manifests.file.path,
        ]))
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func liveObjects(_ manifests: RenderedManifests, namespace: String) async throws -> [LiveObject] {
        guard !manifests.resources.isEmpty else {
            return []
        }
        let result = try await runner.runChecked(kubectl([
            "get", "-n", namespace, "-f", manifests.file.path, "--ignore-not-found", "-o", "json",
        ]))
        let text = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return []
        }
        return try Self.parseLiveObjects(Data(text.utf8))
    }

    /// Types that merely inherit labels. They would be excluded anyway, so they are never queried.
    static let skippedResourceTypes: Set<String> = [
        "endpoints", "endpointslices.discovery.k8s.io", "events", "events.events.k8s.io",
    ]

    public func managedObjects(appName: String, namespace: String) async throws -> [LiveObject] {
        let types = try await runner.runChecked(kubectl([
            "api-resources", "--verbs=list,delete", "--namespaced=true", "-o", "name",
        ])).stdout
            .split(separator: "\n")
            .map(String.init)
            .filter { !Self.skippedResourceTypes.contains($0) }
        guard !types.isEmpty else {
            return []
        }
        let result = try await runner.runChecked(kubectl([
            "get", types.joined(separator: ","), "-n", namespace,
            "-l", "\(ManifestRenderer.appLabel)=\(appName)", "-o", "json",
        ]))
        return try Self.parseLiveObjects(Data(result.stdout.utf8))
    }

    public func delete(_ objects: [LiveObject], namespace: String) async throws -> String {
        guard !objects.isEmpty else {
            return ""
        }
        // Passing the live objects as-is would carry unrelated fields, so keep only what identifies each object.
        let items: [[String: Any]] = objects.compactMap { object in
            guard let json = try? JSONSerialization.jsonObject(with: object.json) as? [String: Any],
                  let metadata = json["metadata"] as? [String: Any] else {
                return nil
            }
            return [
                "apiVersion": json["apiVersion"] ?? "",
                "kind": json["kind"] ?? "",
                "metadata": ["name": metadata["name"] ?? "", "namespace": namespace],
            ]
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("swiftcd-prune-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: ["apiVersion": "v1", "kind": "List", "items": items]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let result = try await runner.runChecked(kubectl([
            "delete", "-n", namespace, "-f", file.path, "--ignore-not-found",
        ]))
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseLiveObjects(_ data: Data) throws -> [LiveObject] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        // kubectl returns a bare object for a single result and a `kind: List` for several.
        let items = (root["kind"] as? String == "List") ? (root["items"] as? [[String: Any]] ?? []) : [root]
        return try items.compactMap { item in
            guard let apiVersion = item["apiVersion"] as? String,
                  let kind = item["kind"] as? String,
                  let name = (item["metadata"] as? [String: Any])?["name"] as? String else {
                return nil
            }
            return LiveObject(
                ref: ResourceRef(apiVersion: apiVersion, kind: kind, name: name),
                json: try JSONSerialization.data(withJSONObject: item))
        }
    }
}
