import Foundation

/// Picks the labeled live resources that are no longer in the Git manifests (the prune targets).
public enum PrunePlanner {
    /// Kinds that only inherit a Service's labels and are never applied by SwiftCD.
    static let excludedKinds: Set<String> = ["Endpoints", "EndpointSlice", "Event"]

    public static func orphans(desired: [ResourceRef], managed: [LiveObject]) -> [LiveObject] {
        let desiredSet = Set(desired)
        return managed.filter { object in
            !desiredSet.contains(object.ref)
                && !excludedKinds.contains(object.ref.kind)
                && !hasOwner(object)
        }
    }

    /// Objects with ownerReferences (such as a ReplicaSet created by a Deployment) go away with their owner, so they are never deleted directly.
    private static func hasOwner(_ object: LiveObject) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: object.json) as? [String: Any],
              let metadata = json["metadata"] as? [String: Any],
              let owners = metadata["ownerReferences"] as? [Any] else {
            return false
        }
        return !owners.isEmpty
    }
}
