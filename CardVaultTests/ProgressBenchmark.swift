#if CARDVAULT_BENCHMARK
import Foundation
import Testing
@testable import CardVaultCore

/// Not part of the normal suite. Run with:
/// `swift test -Xswiftc -DCARDVAULT_BENCHMARK --filter ProgressBenchmark`
/// and record the printed lines in `Docs/progress-performance.md`.
@Suite("Progress publication benchmark", .serialized)
struct ProgressBenchmark {
    @Test("Measure published snapshots per gigabyte")
    func measure() async throws {
        try await run(label: "single-destination", destinationCount: 1, tuning: .default)
    }

    @Test("Measure sequential and bounded-concurrency verification")
    func measureConcurrency() async throws {
        try await run(label: "dual-sequential", destinationCount: 2,
                      tuning: TransferTuning(destinationConcurrency: 1, overlapVerification: false))
        try await run(label: "dual-concurrent", destinationCount: 2,
                      tuning: TransferTuning(destinationConcurrency: 2, overlapVerification: false))
    }

    @Test("Measure verification that overlaps the copy against verification after it")
    func measureOverlap() async throws {
        for _ in 0..<3 {
            try await run(label: "dual-after-copy", destinationCount: 2,
                          tuning: TransferTuning(overlapVerification: false))
            try await run(label: "dual-overlapped", destinationCount: 2, tuning: .default)
        }
    }

    /// A local primary plus a backup on a network mount, the shape where per-file
    /// manifest saves cost a round trip each. Opt-in: set
    /// `CARDVAULT_BENCH_NETWORK_DESTINATION` to a writable folder on the share.
    /// Each run works in its own new subfolder there and removes it afterwards.
    @Test("Measure a local primary with a network backup",
          .enabled(if: ProcessInfo.processInfo.environment["CARDVAULT_BENCH_NETWORK_DESTINATION"] != nil))
    func measureNetworkBackup() async throws {
        let share = URL(filePath: ProcessInfo.processInfo.environment["CARDVAULT_BENCH_NETWORK_DESTINATION"] ?? "",
                        directoryHint: .isDirectory)
        let root = FileManager.default.temporaryDirectory.appending(path: "CardVaultBench-\(UUID().uuidString)")
        let remote = share.appending(path: "CardVaultBench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "source/DCIM"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "primary"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: remote)
        }
        // Raw-photo-sized files: per-file overhead is what this run is about.
        for index in 0..<64 {
            try Data(repeating: UInt8(index), count: 6 * 1_048_576)
                .write(to: root.appending(path: "source/DCIM/IMG_\(index).CR3"))
        }
        let files = try SourceScanner().scan(root: root.appending(path: "source"), mode: .preserveCard).files
        let plan = TransferPlan(
            name: "Bench", mode: .preserveCard, sourceRootPath: root.appending(path: "source").path,
            sourceVolume: VolumeIdentity(displayName: "CARD", isRemovable: true), files: files,
            destinations: [
                DestinationPlan(label: "Primary", rootPath: root.appending(path: "primary").path,
                                volume: VolumeIdentity(displayName: "primary", physicalStoreIdentifier: "disk0")),
                DestinationPlan(label: "Backup", rootPath: remote.path,
                                volume: VolumeIdentity(displayName: "share", isLocal: false)),
            ])
        // Before: every copy read back after the last one is written, one
        // destination at a time. After: the defaults, which overlap read-back
        // with the copy and read a local disk and a share back together.
        let runs: [(String, TransferTuning)] = [
            ("after-copy", TransferTuning(separateDeviceConcurrency: 1, overlapVerification: false)),
            ("overlapped", .default),
        ]
        for (label, tuning) in runs {
            for destination in [root.appending(path: "primary"), remote] {
                for item in try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil) {
                    try FileManager.default.removeItem(at: item)
                }
            }
            let start = Date()
            let outcome = try await TransferCoordinator(tuning: tuning).execute(plan: plan)
            let elapsed = Date().timeIntervalSince(start)
            let megabytes = Double(plan.totalBytes) / 1_000_000
            print("BENCH network-backup-\(label) state=\(outcome.state) files=\(files.count) bytes=\(plan.totalBytes) elapsed=\(String(format: "%.1f", elapsed))s payload=\(String(format: "%.1f", megabytes / elapsed))MBps perFile=\(String(format: "%.2f", elapsed / Double(files.count)))s")
        }
    }

    /// A real card into real destinations, verification after the copy against
    /// verification alongside it. Opt-in: set `CARDVAULT_BENCH_SOURCE` to a folder on the
    /// card and `CARDVAULT_BENCH_PRIMARY` (and optionally `CARDVAULT_BENCH_BACKUP`) to
    /// writable folders. Each run copies its own slice of the card
    /// (`CARDVAULT_BENCH_SLICE_BYTES`, default 2 GB) so no run reads source pages an
    /// earlier one left in memory, and the two shapes alternate which goes first.
    /// Nothing on the card is written; each destination run works in a new
    /// subfolder and removes it afterwards.
    @Test("Measure overlap on real hardware",
          .enabled(if: ProcessInfo.processInfo.environment["CARDVAULT_BENCH_SOURCE"] != nil))
    func measureRealHardware() async throws {
        let env = ProcessInfo.processInfo.environment
        let source = URL(filePath: try #require(env["CARDVAULT_BENCH_SOURCE"]), directoryHint: .isDirectory)
        let parents = [env["CARDVAULT_BENCH_PRIMARY"], env["CARDVAULT_BENCH_BACKUP"]].compactMap { $0 }.filter { !$0.isEmpty }
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
        try #require(!parents.isEmpty)
        let sliceBytes = Int64(env["CARDVAULT_BENCH_SLICE_BYTES"] ?? "") ?? 2_000_000_000
        let rounds = Int(env["CARDVAULT_BENCH_ROUNDS"] ?? "") ?? 2
        let skip = Int(env["CARDVAULT_BENCH_SKIP"] ?? "") ?? 0
        let resolver = VolumeIdentityResolver(provider: DiskArbitrationTopologyProvider())
        // Disk Arbitration answers only for a mount point, so identity is read at each
        // destination's volume root rather than at the folder inside it.
        func volumeRoot(_ url: URL) -> URL { (try? url.resourceValues(forKeys: [.volumeURLKey]).volume) ?? url }
        let volumes = parents.map { resolver.identity(for: volumeRoot($0), defaultName: $0.lastPathComponent) }
        let separate = volumes.count > 1 && volumes[0].isOnSeparateHardware(from: volumes[1])
        for (url, volume) in zip(parents, volumes) {
            print("BENCH volume \(url.path) local=\(volume.isLocal) store=\(volume.physicalStoreIdentifier ?? "-") "
                  + "source=\(volume.identitySource) fs=\(volume.fileSystem ?? "-")")
        }
        print("BENCH destinations provably on separate hardware: \(separate)")

        let skipBytes = Int64(env["CARDVAULT_BENCH_SKIP_BYTES"] ?? "") ?? 0
        var all = Array(try SourceScanner().scan(root: source, mode: .preserveCard).files
            .sorted { $0.relativePath < $1.relativePath }.dropFirst(skip))
        // Skips whole files until that many bytes are passed, so successive
        // configurations each start on photos no earlier run has read.
        var skipped: Int64 = 0
        while skipped < skipBytes, let first = all.first { skipped += first.byteCount; all.removeFirst() }
        // `CARDVAULT_BENCH_COMPARE=prefetch` compares hashing the next file while
        // this one is written against hashing it only once this one is done.
        // `CARDVAULT_BENCH_COMPARE=defer` compares committing each copy inline
        // against committing it while the next file writes (#116).
        let shapes: [(String, TransferTuning)] = env["CARDVAULT_BENCH_COMPARE"] == "defer" ? [
            ("inline-commit", TransferTuning(deferCopyCommit: false)),
            ("deferred-commit", TransferTuning(deferCopyCommit: true)),
        ] : env["CARDVAULT_BENCH_COMPARE"] == "prefetch" ? [
            ("no-prefetch", TransferTuning(prefetchSourceHash: false)),
            ("prefetch", TransferTuning(prefetchSourceHash: true)),
        ] : [
            ("after-copy", TransferTuning(overlapVerification: false, prefetchSourceHash: false)),
            ("overlapped", TransferTuning(overlapVerification: true, prefetchSourceHash: false)),
        ]
        var cursor = all.startIndex
        for round in 0..<rounds {
            for (label, tuning) in round % 2 == 0 ? shapes : shapes.reversed() {
                var slice: [SourceFile] = []
                var bytes: Int64 = 0
                while bytes < sliceBytes, cursor < all.endIndex {
                    slice.append(all[cursor]); bytes += all[cursor].byteCount; cursor += 1
                }
                try #require(bytes >= sliceBytes, "the card has too few unread files for another slice")
                let roots = parents.map { $0.appending(path: "CardVaultBench-\(UUID().uuidString)") }
                for root in roots { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
                defer { for root in roots { try? FileManager.default.removeItem(at: root) } }
                let plan = TransferPlan(
                    name: "Bench", mode: .preserveCard, sourceRootPath: source.path,
                    sourceVolume: resolver.identity(for: source, defaultName: "CARD", assumeRemovable: true),
                    files: slice,
                    destinations: zip(roots, volumes).enumerated().map { index, pair in
                        DestinationPlan(label: index == 0 ? "Primary" : "Backup", rootPath: pair.0.path, volume: pair.1)
                    })
                let start = Date()
                let outcome = try await TransferCoordinator(tuning: tuning).execute(plan: plan)
                let elapsed = Date().timeIntervalSince(start)
                let t = outcome.timings
                print("BENCH real-\(label) round=\(round + 1) state=\(outcome.state) files=\(slice.count) "
                      + "bytes=\(bytes) elapsed=\(String(format: "%.1f", elapsed))s "
                      + "payload=\(String(format: "%.1f", Double(bytes) / 1e6 / elapsed))MBps "
                      + "copy=\(t.map { "\($0.copy)" } ?? "-") verify=\(t.map { "\($0.verify)" } ?? "-")")
                if outcome.state != .verified {
                    for destination in outcome.destinations {
                        print("BENCH   \(destination.label): verified=\(destination.verifiedFiles) failed=\(destination.failedFiles)")
                        guard let url = destination.manifestURL,
                              let manifest = try? await ManifestStore().load(from: url) else { continue }
                        for error in manifest.errors.prefix(3) { print("BENCH     manifest error: \(error)") }
                        let bad = manifest.files.compactMap { file in
                            file.destinations[destination.id].flatMap { result in
                                result.verification == .verified ? nil
                                    : "\(file.relativeSourcePath) copy=\(result.copyState) verify=\(result.verification) \(result.error ?? "")"
                            }
                        }
                        for line in bad.prefix(3) { print("BENCH     \(line)") }
                    }
                }
                #expect(outcome.state == .verified)
            }
        }
    }

    private func run(label: String, destinationCount: Int, tuning: TransferTuning) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "CardVaultBench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "source/DCIM"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let chunk = Data(repeating: 9, count: 8 * 1_048_576)
        for index in 0..<16 {
            let url = root.appending(path: "source/DCIM/clip-\(index).mov")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            for _ in 0..<4 { try handle.write(contentsOf: chunk) }
            try handle.close()
        }
        let files = try SourceScanner().scan(root: root.appending(path: "source"), mode: .preserveCard).files
        let destinations = (0..<destinationCount).map { root.appending(path: "destination-\($0)") }
        for destination in destinations {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        }
        let plan = TransferPlan(name: "Bench", mode: .preserveCard,
                                sourceRootPath: root.appending(path: "source").path,
                                sourceVolume: VolumeIdentity(displayName: "CARD", isRemovable: true),
                                files: files,
                                destinations: destinations.enumerated().map { index, url in
                                    DestinationPlan(label: index == 0 ? "Primary" : "Backup", rootPath: url.path,
                                                    volume: VolumeIdentity(displayName: url.lastPathComponent,
                                                                           physicalStoreIdentifier: "disk\(index)"))
                                })
        let counter = Counter()
        let start = Date()
        let outcome = try await TransferCoordinator(tuning: tuning).execute(plan: plan) { await counter.record($0) }
        let elapsed = Date().timeIntervalSince(start)
        let count = await counter.count
        let peak = await counter.peakRate
        let gigabytes = Double(plan.totalBytes) / 1_073_741_824
        print("BENCH \(label) state=\(outcome.state) bytes=\(plan.totalBytes) elapsed=\(String(format: "%.2f", elapsed))s snapshots=\(count) perGB=\(String(format: "%.0f", Double(count) / gigabytes)) perSecond=\(String(format: "%.1f", Double(count) / elapsed)) withRate=\(await counter.withRate) peakReportedRate=\(String(format: "%.0f", peak / 1_048_576))MBps")
    }
}

private actor Counter {
    private(set) var count = 0
    private(set) var peakRate: Double = 0
    private(set) var withRate = 0
    func record(_ snapshot: TransferProgress) {
        count += 1
        peakRate = max(peakRate, snapshot.bytesPerSecond ?? 0)
        if snapshot.bytesPerSecond != nil { withRate += 1 }
    }
}

extension ProgressBenchmark {
    /// What honest verification costs on a network destination.
    ///
    /// Read-back overlaps the next copy, so the read-back's own slowdown is not
    /// the transfer's slowdown, and a single pair of runs cannot tell the two
    /// apart: the same configuration and the same bytes have measured 17.2 s and
    /// 32.4 s against one NFSv3 share. So each round runs both settings and
    /// alternates which goes first, and the summary reports medians rather than
    /// one number per setting.
    ///
    ///     CARDVAULT_BENCH_NETWORK_DESTINATION=/Volumes/share \
    ///       swift test --disable-sandbox -Xswiftc -DCARDVAULT_BENCHMARK \
    ///       --filter ProgressBenchmark/measureNetworkCacheHint
    @Test("Measure what keeping network copies out of the cache costs",
          .enabled(if: ProcessInfo.processInfo.environment["CARDVAULT_BENCH_NETWORK_DESTINATION"] != nil))
    func measureNetworkCacheHint() async throws {
        let env = ProcessInfo.processInfo.environment
        let share = URL(filePath: env["CARDVAULT_BENCH_NETWORK_DESTINATION"] ?? "", directoryHint: .isDirectory)
        let rounds = Int(env["CARDVAULT_BENCH_ROUNDS"] ?? "") ?? 3
        let fileCount = Int(env["CARDVAULT_BENCH_FILES"] ?? "") ?? 64
        let root = FileManager.default.temporaryDirectory.appending(path: "CardVaultBench-\(UUID().uuidString)")
        let remote = share.appending(path: "CardVaultBench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "source/DCIM"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "primary"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: remote)
        }
        for index in 0..<fileCount {
            try Data(repeating: UInt8(index), count: 6 * 1_048_576)
                .write(to: root.appending(path: "source/DCIM/IMG_\(index).CR3"))
        }
        let files = try SourceScanner().scan(root: root.appending(path: "source"), mode: .preserveCard).files
        let plan = TransferPlan(
            name: "Bench", mode: .preserveCard, sourceRootPath: root.appending(path: "source").path,
            sourceVolume: VolumeIdentity(displayName: "CARD", isRemovable: true),
            files: files,
            destinations: [
                DestinationPlan(label: "Primary", rootPath: root.appending(path: "primary").path,
                                volume: VolumeIdentity(displayName: "primary", physicalStoreIdentifier: "disk0")),
                DestinationPlan(label: "Backup", rootPath: remote.path,
                                volume: VolumeIdentity(displayName: "share", isLocal: false)),
            ])

        // Both settings run the shipped shape; only the write-side cache hint on
        // the network destination differs.
        let settings: [(String, Bool)] = [("cached", false), ("nocache", true)]
        var elapsedBySetting: [String: [TimeInterval]] = [:]
        for round in 0..<rounds {
            for (label, hint) in round % 2 == 0 ? settings : settings.reversed() {
                for destination in [root.appending(path: "primary"), remote] {
                    for item in try FileManager.default.contentsOfDirectory(at: destination,
                                                                           includingPropertiesForKeys: nil) {
                        try FileManager.default.removeItem(at: item)
                    }
                }
                let coordinator = TransferCoordinator(
                    fileSystem: LocalFileSystem(keepNetworkCopiesOutOfCache: hint), tuning: .default)
                let start = Date()
                let outcome = try await coordinator.execute(plan: plan)
                let elapsed = Date().timeIntervalSince(start)
                #expect(outcome.state == .verified)
                elapsedBySetting[label, default: []].append(elapsed)
                print("BENCH network-cache-hint round=\(round + 1) setting=\(label) "
                      + "elapsed=\(String(format: "%.1f", elapsed))s "
                      + "payload=\(String(format: "%.1f", Double(plan.totalBytes) / 1e6 / elapsed))MBps "
                      + "perFile=\(String(format: "%.2f", elapsed / Double(files.count)))s")
            }
        }
        func median(_ values: [TimeInterval]) -> TimeInterval {
            let sorted = values.sorted()
            return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        }
        let cached = median(elapsedBySetting["cached"] ?? [])
        let nocache = median(elapsedBySetting["nocache"] ?? [])
        print("BENCH network-cache-hint SUMMARY rounds=\(rounds) files=\(files.count) "
              + "cached_median=\(String(format: "%.1f", cached))s "
              + "nocache_median=\(String(format: "%.1f", nocache))s "
              + "delta=\(String(format: "%+.1f", (nocache - cached) / max(cached, 0.001) * 100))%")
        // The spread within one setting bounds what a difference between the two
        // can be read as: a delta smaller than this says nothing.
        for (label, values) in elapsedBySetting.sorted(by: { $0.key < $1.key }) {
            let spread = (values.max()! - values.min()!) / max(median(values), 0.001) * 100
            print("BENCH network-cache-hint spread setting=\(label) "
                  + "runs=\(values.map { String(format: "%.1f", $0) }.joined(separator: ",")) "
                  + "spread=\(String(format: "%.0f", spread))%")
        }
    }
}
extension ProgressBenchmark {
    /// Committing each copy inline against handing the open handle to the
    /// verification step (#116). Alternates which setting goes first each round
    /// and reports medians, for the reason `measureNetworkCacheHint` gives.
    ///
    /// `CARDVAULT_BENCH_SHAPE=network-only` (default) copies to the share alone,
    /// the shape #88's harness measured; `backup` adds a local primary.
    ///
    ///     CARDVAULT_BENCH_NETWORK_DESTINATION=/Volumes/share \
    ///       swift test --disable-sandbox -Xswiftc -DCARDVAULT_BENCHMARK \
    ///       --filter ProgressBenchmark/measureDeferredCommit
    @Test("Measure committing each copy while the next one writes",
          .enabled(if: ProcessInfo.processInfo.environment["CARDVAULT_BENCH_NETWORK_DESTINATION"] != nil))
    func measureDeferredCommit() async throws {
        let env = ProcessInfo.processInfo.environment
        let share = URL(filePath: env["CARDVAULT_BENCH_NETWORK_DESTINATION"] ?? "", directoryHint: .isDirectory)
        let rounds = Int(env["CARDVAULT_BENCH_ROUNDS"] ?? "") ?? 3
        let fileCount = Int(env["CARDVAULT_BENCH_FILES"] ?? "") ?? 32
        let withLocal = env["CARDVAULT_BENCH_SHAPE"] == "backup"
        let root = FileManager.default.temporaryDirectory.appending(path: "CardVaultBench-\(UUID().uuidString)")
        let remote = share.appending(path: "CardVaultBench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "source/DCIM"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "primary"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: remote)
        }
        for index in 0..<fileCount {
            try Data(repeating: UInt8(index), count: 6 * 1_048_576)
                .write(to: root.appending(path: "source/DCIM/IMG_\(index).CR3"))
        }
        let files = try SourceScanner().scan(root: root.appending(path: "source"), mode: .preserveCard).files
        var destinations = [DestinationPlan(label: "Backup", rootPath: remote.path,
                                            volume: VolumeIdentity(displayName: "share", isLocal: false))]
        if withLocal {
            destinations.insert(DestinationPlan(label: "Primary", rootPath: root.appending(path: "primary").path,
                                                volume: VolumeIdentity(displayName: "primary",
                                                                       physicalStoreIdentifier: "disk0")), at: 0)
        }
        let plan = TransferPlan(name: "Bench", mode: .preserveCard, sourceRootPath: root.appending(path: "source").path,
                                sourceVolume: VolumeIdentity(displayName: "CARD", isRemovable: true),
                                files: files, destinations: destinations)
        let settings: [(String, Bool)] = [("inline", false), ("deferred", true)]
        var elapsedBySetting: [String: [TimeInterval]] = [:]
        for round in 0..<rounds {
            for (label, deferring) in round % 2 == 0 ? settings : settings.reversed() {
                for destination in [root.appending(path: "primary"), remote] {
                    for item in try FileManager.default.contentsOfDirectory(at: destination,
                                                                           includingPropertiesForKeys: nil) {
                        try FileManager.default.removeItem(at: item)
                    }
                }
                let coordinator = TransferCoordinator(tuning: TransferTuning(deferCopyCommit: deferring))
                let start = Date()
                let outcome = try await coordinator.execute(plan: plan)
                let elapsed = Date().timeIntervalSince(start)
                if outcome.state != .verified, let url = outcome.destinations.first?.manifestURL,
                   let manifest = try? await ManifestStore().load(from: url) {
                    print("BENCH   not verified: \(manifest.errors.prefix(2)) "
                          + "\(manifest.files.first?.destinations.values.first.map { "\($0.copyState) \($0.verification) \($0.error ?? "")" } ?? "")")
                }
                #expect(outcome.state == .verified)
                elapsedBySetting[label, default: []].append(elapsed)
                print("BENCH deferred-commit shape=\(withLocal ? "backup" : "network-only") round=\(round + 1) "
                      + "setting=\(label) elapsed=\(String(format: "%.1f", elapsed))s "
                      + "payload=\(String(format: "%.1f", Double(plan.totalBytes) / 1_048_576 / elapsed))MiBps")
            }
        }
        func median(_ values: [TimeInterval]) -> TimeInterval {
            let sorted = values.sorted()
            return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        }
        let inline = median(elapsedBySetting["inline"] ?? [])
        let deferred = median(elapsedBySetting["deferred"] ?? [])
        print("BENCH deferred-commit SUMMARY share=\(share.lastPathComponent) shape=\(withLocal ? "backup" : "network-only") "
              + "rounds=\(rounds) files=\(files.count) inline_median=\(String(format: "%.1f", inline))s "
              + "deferred_median=\(String(format: "%.1f", deferred))s "
              + "delta=\(String(format: "%+.1f", (deferred - inline) / max(inline, 0.001) * 100))%")
        for (label, values) in elapsedBySetting.sorted(by: { $0.key < $1.key }) {
            let spread = (values.max()! - values.min()!) / max(median(values), 0.001) * 100
            print("BENCH deferred-commit spread setting=\(label) "
                  + "runs=\(values.map { String(format: "%.1f", $0) }.joined(separator: ",")) "
                  + "spread=\(String(format: "%.0f", spread))%")
        }
    }
}
#endif
