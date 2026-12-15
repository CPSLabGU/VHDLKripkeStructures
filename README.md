# VHDLKripkeStructures

[![Swift Coverage Test](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/cov.yml/badge.svg)](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/cov.yml)
[![Swift Lint](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/swiftlint.yml/badge.svg)](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/swiftlint.yml)
[![Linux CI](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/ci-linux.yml/badge.svg)](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/ci-linux.yml)
[![MacOS CI](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/ci-macOS.yml/badge.svg)](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/ci-macOS.yml)
[![Windows CI](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/ci-windows.yml/badge.svg)](https://github.com/CPSLabGU/VHDLKripkeStructures/actions/workflows/ci-windows.yml)

A `Swift` package for defining Kripke Structures for formally verifying VHDL Logic-Labelled Finite-State
Machines ([LLFSMs](https://github.com/mipalgu/VHDLMachines)).

## Supported Platforms

- Swift version 5.7 or later.
- MacOS 14 or later (earlier versions are likely to work).
- Linux (Ubuntu 22.04) or later.
- Windows 10 or later.
- Windows Server Edition 2022 or later.

## Using this Package

### SQLite Storage

`VHDLKripkeStructureStorage` provides an actor-isolated `SQLiteStore`. Install SQLite development
headers (`libsqlite3-dev` on Ubuntu or `sqlite3` with Homebrew) for the `CSQLite` system-library target.
Other platforms must supply a compatible SQLite library and headers.

```swift
import Foundation
import VHDLKripkeStructureStorage

let store = try SQLiteStore(fileURL: URL(fileURLWithPath: "graph.sqlite"))
let sourceID = try await store.addNode(node: source)
let targetIDs = try await store.addEdges(node: sourceID, edges: outgoingEdges)
try await store.writeJSONLines(to: URL(fileURLWithPath: "graph.jsonl"))
await store.close()
```

Opening starts with an empty graph by default. Use `reset: false` to reopen a completed graph with
its UUIDs, edges, and initial markers intact. Only databases created by `SQLiteStore` are accepted;
unrelated SQLite databases are not overwritten. A nil `fileURL` creates an ephemeral SQLite database
in memory. Edge insertion automatically registers missing targets and returns their UUIDs in input order.
Bulk writes are transactional, and edge pages contain complete adjacency lists.

Disk-backed storage does not retain a whole-graph node cache. Indexed-vector identities use a coarse
lookup key followed by exact node equality, so workloads dominated by indexed expressions can have slower
lookups. Passing the store to arrangement construction still materializes the returned `KripkeStructure`
in memory; legacy GPU exploration also retains its compact traversal data.

### Store-to-Store Arrangement Folding

Use `Arrangement.buildKripkeStructure(componentStores:into:engine:)` to fold component stores directly
into an output store. It returns `Void`, without creating component or combined `KripkeStructure` objects.
Given an arrangement and component stores keyed by machine instance:

```swift
import VHDLArrangementStructures

let output = try SQLiteStore(fileURL: URL(fileURLWithPath: "combined.sqlite"))
try await arrangement.buildKripkeStructure(
    componentStores: componentStores,
    into: output,
    engine: .default
)
try await output.writeJSONLines(to: URL(fileURLWithPath: "combined.jsonl"))
await output.close()
```

The original `KripkeStructure` arrangement initializers and their in-memory folding algorithm remain
available and unchanged. The native store path uses component point reads on CPU. GPU execution retains
packed output in dynamically growing Metal buffers and only spills when the device working-set budget,
buffer limits, or allocations require it. The default budget leaves a quarter of the device's recommended
working set as headroom for traversal growth. Remaining output is dumped after exploration completes.
The dump decodes complete source lists in bounded batches rather than creating a whole CPU graph.
Writes use batches of up to 4,096 sources and 32,768 targets. A single high-degree source may exceed
the target limit.
Unsupported GPU preparation falls back to store-based CPU folding.
Write progress identifies why cached output is being written and whether exploration will resume.
Its count and ETA apply to the current write phase, not to the total graph or later exploration.

Set `VHDL_KRIPKE_PROFILE=1` in the calling process to print GPU preparation timings and cumulative
SQLite write timings approximately every ten seconds (when a batch or page completes) and at completion.
For example, launch a terminal program with `VHDL_KRIPKE_PROFILE=1 your-command`, or set the variable in
the Xcode scheme's environment. Write measurements count source lists, incoming packed keys and attempted
edges (not necessarily distinct inserted nodes or edges). Sink
throughput uses active batch time; SQLite wait includes transaction time and actor scheduling. SQLite
node and edge timings are parts of the transaction. Transaction overhead includes the separately reported
`BEGIN` and `COMMIT` timings; `COMMIT` includes any automatic WAL checkpoint. Database and WAL sizes are
file lengths sampled at each report. Preparation
reports SQLite adjacency reads and decoding separately; other store reads include their decoding.
Component node-ID loading is not included in the preparation breakdown.
Profiling adds overhead and is disabled by default. It applies to GPU store-to-store folding, not CPU
fallback or standalone storage operations.

To compare automatic WAL checkpoint thresholds without changing the batch size, set
`VHDL_KRIPKE_WAL_AUTOCHECKPOINT_PAGES` to a positive page count in the GPU folding process, for example
`VHDL_KRIPKE_PROFILE=1 VHDL_KRIPKE_WAL_AUTOCHECKPOINT_PAGES=8192 your-command`. This changes only the
output SQLite connection's threshold; without it SQLite's default is retained. Profile output reports the
actual threshold and page size. Compare equivalent runs on fresh output databases, including total time and
peak WAL size. A larger threshold can increase disk usage and, with SQLite's existing `synchronous=NORMAL`,
the amount of committed work vulnerable to power loss. Long-lived readers or large transactions can cause
the WAL to exceed the threshold. WAL file length is not necessarily the amount awaiting checkpoint.

Component stores must stay immutable and must not share physical storage with the output, even through
different SQLite connections or wrappers. The output requires exclusive access and is reset before
folding. Errors or cancellation can leave a partial output graph. Pending component UUID tuples and
visited output UUIDs remain in RAM; GPU exploration also retains packed component tables and visited keys.
On Apple silicon, Metal shared buffers use unified memory and contribute to resident memory; GPU caching
is not separate free memory. One high-degree source still requires its complete adjacency list in memory.
No constant-memory or
runtime improvement is implied; benchmark the native store path with your workload.

### Package Dependency

To include this package in your `Swift` projects, place it as a dependency within your package manifest.

```swift
// swift-tools-version: 5.7

import PackageDescription

let package = Package(
    name: <package name>,
    products: [
        <products>
    ],
    dependencies: [
        // Dependencies declare other packages that this package depends on.
        // .package(url: /* package url */, from: "1.0.0"),
        .package(url: "https://github.com/CPSLabGU/VHDLKripkeStructures", from: "1.4.0")
    ],
    targets: [
        .target(
            name: <target name>,
            dependencies: [.product(name: "VHDLKripkeStructures", package: "VHDLKripkeStructures")]
        )
    ]
)
```
