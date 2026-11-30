# Directory structure

This document describes what belongs in each directory, so you can decide where a new file goes.

## Overview

```
Sources/
  SwiftCDCore/      Domain logic (library)
  swiftcd-server/   Executable that runs the reconcile loops, the HTTP API, and the Web UI
  swiftcd/          CLI that calls the server's API
Tests/
  SwiftCDCoreTests/ Unit tests for SwiftCDCore
examples/           Application definitions and a template for the demo manifests
scripts/            kind setup, demo repository creation, and E2E
docs/               Documentation for developers
```

## How the targets are split

Logic lives in `SwiftCDCore`. The executable targets only handle input and output.

| Target | Put here | Keep out |
|---|---|---|
| `SwiftCDCore` | Everything about Git, manifests, the cluster, and reconciliation | HTTP and command-line argument handling (no dependency on Hummingbird or ArgumentParser) |
| `swiftcd-server` | Startup options, routing, and the static files in `Public/` | Sync and assessment logic |
| `swiftcd` | Subcommands and output formatting | Cluster operations that bypass the server |

The server and the CLI share `SwiftCDCore` types such as `AppStatus`, along with `APICoding`, so that both use the same JSON shape.

## Inside SwiftCDCore

Directories are split by role, not by type-name suffix. For example, `Controller/` also holds types without `Controller` in their names, such as `AppStore` and `PrunePlanner`.

| Directory | Put here | Examples |
|---|---|---|
| `Model/` | `public` types for the Application definition and the status returned by the API, plus loading the definition files and defining the API's JSON format | `Application`, `AppStatus`, `ResourceRef`, `ApplicationLoader`, `APICoding` |
| `Shell/` | Running external commands | `CommandRunner`, `ProcessRunner` |
| `Git/` | Fetching Git repositories | `GitClient`, `CLIGitClient` |
| `Manifest/` | Turning the manifests in a repository into something the cluster accepts | `ManifestRenderer` |
| `Cluster/` | Reading from and writing to the cluster | `ClusterClient`, `KubectlClient` |
| `Health/` | Assessing health from live objects | `HealthAssessor` |
| `Controller/` | The reconcile flow that combines the parts above, and types used only within it | `AppController`, `AppStore`, `PrunePlanner`, `SyncState` |

### Guidelines for choosing a location

- Code that calls an external command keeps its protocol and implementation in the same file (`GitClient` and `CLIGitClient`, `ClusterClient` and `KubectlClient`). Tests replace the protocol with a fake.
- Code that only computes a result from its input goes in `static` functions on a stateless `enum` (`ManifestRenderer`, `HealthAssessor`, `PrunePlanner`).
- Types used by both the server and the CLI go in `Model/` as `public`. Types used within a single feature go in that feature's directory as `internal` (`SyncState` is used only by `AppController`, so it is in `Controller/`).
- `Controller/` may depend on the other directories, and the other directories do not depend on `Controller/`.

## Tests

`Tests/SwiftCDCoreTests/` has one `<Subject>Tests.swift` per subject under test. Fakes and test helpers are collected in `Fakes.swift`. `scripts/e2e.sh` runs the checks against a kind cluster.
