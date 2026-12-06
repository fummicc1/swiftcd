# SwiftCD

A local-only mini ArgoCD written in Swift. It syncs the manifests in a Git repository to a local Kubernetes cluster created with kind.

## How it works

```
Application definitions (examples/apps/*.yaml)
        │
        ▼
AppController (one actor per app, every 30 seconds by default)
  1. git clone / fetch, then check out targetRevision      … GitClient
  2. Read the YAML, add the label, bundle into a JSON List … ManifestRenderer
  3. Detect differences with kubectl diff --server-side    … ClusterClient
  4. If automated, and the revision is not synced yet or self-heal finds drift, kubectl apply --server-side
  5. Assess health from the live state                     … HealthAssessor
        │
        ▼
AppStore ── HTTP API (Hummingbird) ── Web UI / swiftcd CLI
```

| ArgoCD concept | SwiftCD implementation |
|---|---|
| Application CRD | `examples/apps/*.yaml` |
| repo-server | `ManifestRenderer` (plain YAML only) |
| application-controller | `AppController` |
| Sync Status | Exit code of `kubectl diff` (0 = Synced, 1 = OutOfSync) |
| Health Status | `HealthAssessor` (Deployment / StatefulSet / ReplicaSet / Pod) |
| Identifying managed resources | Label `swiftcd.io/app=<name>` |

The source directory layout is described in [docs/directory-structure.md](docs/directory-structure.md).

### Prune

When a manifest is removed from Git, a refresh marks the resource as requiring pruning and the app becomes OutOfSync. SwiftCD looks for resources in the namespace that carry the `swiftcd.io/app=<name>` label but are no longer in Git. Objects with `ownerReferences` (such as ReplicaSets created by a Deployment) are excluded, as are Endpoints / EndpointSlices, which inherit a Service's labels.

Nothing is deleted by default. SwiftCD deletes resources only in these two cases:

- A manual sync with prune (`swiftcd app sync <name> --prune`, the "Sync + Prune" button in the UI, or `POST /api/apps/:name/sync?prune=true`)
- `syncPolicy.prune: true` in the Application definition (this also applies to automated syncs)

### Automated sync and self-heal

As in ArgoCD, automated sync applies only revisions that have not been synced yet. A manual change such as `kubectl scale` on the synced revision is shown as OutOfSync and left alone.

To revert such changes, enable self-heal:

```yaml
syncPolicy:
  automated: true
  selfHeal: true
```

On each refresh, an app with self-heal applies the synced revision again if the cluster has drifted from it: a field that Git sets was changed in the cluster, or a resource in Git was deleted from the cluster. The server prints `self-heal: <app> drifted from <revision>, applying it again` when it does.

- `selfHeal` requires `automated: true`. The server refuses to start if an app sets `selfHeal` without it.
- Self-heal uses server-side apply, which touches only the fields that the manifests in Git set, so other fields keep their values. If Git sets a field that another controller also manages, such as `spec.replicas` under an HPA, the two overwrite each other on every refresh. Leave such fields out of Git.
- With `prune: true`, self-heal also deletes resources that carry the app's label but are not in Git. Without it, they are only marked as requiring pruning, and they do not trigger self-heal on their own.

## Requirements

- Swift 6.x bundled with Xcode (`.swift-version` selects `xcode` for swiftly)
- Docker running (Docker Desktop or similar)
- `kind`, `kubectl`, and `git`

## Usage

```bash
# 1. Create the kind cluster "swiftcd"
./scripts/setup-kind.sh

# 2. Start the server (the kubectl context defaults to kind-swiftcd)
swift run swiftcd-server --apps examples/apps
# → open http://127.0.0.1:8080 in a browser

# 3. Use the CLI from another terminal
swift run swiftcd app list
swift run swiftcd app get guestbook
swift run swiftcd app sync guestbook-staging

# 4. Change the manifests repository, push, and watch it sync automatically
cd ../swiftcd-demo-manifests
perl -pi -e 's/replicas: 1/replicas: 3/' guestbook/deployment.yaml
git commit -am "scale to 3" && git push
```

The apps in `examples/apps/*.yaml` poll the public GitHub repository [fummicc1/swiftcd-demo-manifests](https://github.com/fummicc1/swiftcd-demo-manifests) over HTTPS (no authentication needed). `guestbook` is an example of automated sync, and `guestbook-staging` of manual sync (sync it with the Sync button in the UI or with the CLI).

`repoURL` also accepts a local path. To try SwiftCD without GitHub, create `~/.swiftcd/demo-repo` with `./scripts/init-demo-repo.sh` and set `repoURL: ~/.swiftcd/demo-repo` (the E2E test uses a local repository the same way).

Run `swift run swiftcd-server --help` to see the server options (`--interval`, `--port`, `--context`, `--work-dir`, `--command-timeout`).

## Tests

```bash
swift test          # Unit tests (fakes are used, so no cluster is needed)
./scripts/e2e.sh    # E2E on kind (initial sync → automated sync → drift detection → self-heal → manual sync → prune)
```

## API

| Method | Path | Description |
|---|---|---|
| GET | `/api/apps` | Status of every app |
| GET | `/api/apps/:name` | Status of one app |
| POST | `/api/apps/:name/refresh` | Compare Git with the cluster again |
| POST | `/api/apps/:name/sync` | Sync the app |

## Possible future work

- Pruning cluster-scoped resources (such as ClusterRoles)
- Git webhooks
- Kustomize / Helm rendering
- A REST-based `ClusterClient` that does not use kubectl
- Application as a CRD
