import CardVaultCore
import Darwin
import Foundation
import Testing

/// Measures whether reading a destination copy back for verification reaches the
/// device or is answered from the unified buffer cache. A read served from cache
/// proves the kernel holds the right bytes, not that the media does.
///
/// Opt-in: copies real files with `LocalFileSystem`, the coordinator's own I/O path.
///
///     CARDVAULT_CACHE_PROBE_SOURCE=/Volumes/CARD/DCIM/100EOSR7 \
///     CARDVAULT_CACHE_PROBE_DEST=/Volumes/Drive \
///     CARDVAULT_CACHE_PROBE_BYTES=6000000000 \
///     swift test --disable-sandbox --filter VerificationCacheProbe
@Suite("Verification cache residency probe",
       .enabled(if: ProcessInfo.processInfo.environment["CARDVAULT_CACHE_PROBE_DEST"] != nil),
       .serialized)
struct VerificationCacheProbe {
    @Test func residencyAtVerification() async throws {
        let env = ProcessInfo.processInfo.environment
        let sourceRoot = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_SOURCE"]), directoryHint: .isDirectory)
        let destParent = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_DEST"]), directoryHint: .isDirectory)
        let budget = Int64(env["CARDVAULT_CACHE_PROBE_BYTES"] ?? "") ?? 6_000_000_000

        let candidates = try FileManager.default.contentsOfDirectory(
            at: sourceRoot, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var sources: [(url: URL, size: Int64)] = []
        var total: Int64 = 0
        for url in candidates where total < budget {
            let size = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            guard size > 0 else { continue }
            sources.append((url, size))
            total += size
        }
        try #require(!sources.isEmpty)

        let dest = destParent.appending(path: ".cardvault-cache-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dest) }

        let fs = LocalFileSystem()
        let mem = ProcessInfo.processInfo.physicalMemory
        print("probe: \(sources.count) files, \(mb(total)) MB, RAM \(mb(Int64(mem))) MB, dest \(destParent.path)")

        // Copy phase, exactly as the coordinator does it: hash pass, then copy.
        var checksums: [String] = []
        var postCopyResidency: [Double] = []
        let copyStart = Date()
        for (index, source) in sources.enumerated() {
            let sum = try await fs.checksum(source.url, expectedSize: source.size)
            let target = dest.appending(path: source.url.lastPathComponent)
            let failures = try await fs.copyExclusive(from: source.url, to: [target], expectedSize: source.size,
                                                      expectedChecksum: sum)
            try #require(failures == [nil], "copy failed: \(String(describing: failures))")
            checksums.append(sum)
            postCopyResidency.append(try residency(target))
            if index % 50 == 0 { print("probe: copied \(index + 1)/\(sources.count)") }
        }
        let copySeconds = Date().timeIntervalSince(copyStart)
        print("probe: copy phase \(fmt(copySeconds)) s, \(fmt(Double(total) / 1e6 / copySeconds)) MB/s of photos")

        // Verify phase, in the coordinator's order: residency just before each read-back.
        var rows: [(name: String, size: Int64, resident: Double, mbps: Double)] = []
        for (index, source) in sources.enumerated() {
            let target = dest.appending(path: source.url.lastPathComponent)
            let resident = try residency(target)
            let start = Date()
            let sum = try await fs.checksum(target, expectedSize: source.size)
            let seconds = Date().timeIntervalSince(start)
            #expect(sum == checksums[index])
            rows.append((source.url.lastPathComponent, source.size, resident, Double(source.size) / 1e6 / seconds))
        }

        // Cold baseline: a file written with F_NOCACHE, then checked for residency and read.
        let coldSource = sources[sources.count / 2]
        let coldTarget = dest.appending(path: "nocache-" + coldSource.url.lastPathComponent)
        try writeNoCache(from: coldSource.url, to: coldTarget)
        let coldResidency = try residency(coldTarget)
        let coldStart = Date()
        _ = try await fs.checksum(coldTarget, expectedSize: coldSource.size)
        let coldMBps = Double(coldSource.size) / 1e6 / Date().timeIntervalSince(coldStart)

        // Does F_NOCACHE on the read side bypass pages that are already resident?
        let warm = rows.last!
        let warmURL = dest.appending(path: warm.name)
        let warmBefore = try residency(warmURL)
        let ncStart = Date()
        try readNoCache(warmURL)
        let ncMBps = Double(warm.size) / 1e6 / Date().timeIntervalSince(ncStart)

        print("\nprobe: post-copy residency (what a pipelined verify would see)")
        print("probe:   mean \(pct(mean(postCopyResidency))), min \(pct(postCopyResidency.min()!))")
        print("\nprobe: verify phase, in order (deciles of the transfer)")
        print("probe:   decile  files  resident  read MB/s (median)")
        let decile = max(1, rows.count / 10)
        for start in stride(from: 0, to: rows.count, by: decile) {
            let slice = Array(rows[start..<min(start + decile, rows.count)])
            let res = slice.map(\.resident)
            let speeds = slice.map(\.mbps).sorted()
            print("probe:   \(String(format: "%5d", start / decile + 1))  \(String(format: "%5d", slice.count))  "
                  + "\(String(format: "%8s", (pct(mean(res)) as NSString).utf8String!))  \(fmt(speeds[speeds.count / 2]))")
        }
        let cachedBytes = rows.reduce(0.0) { $0 + Double($1.size) * $1.resident }
        print("\nprobe: bytes verified from cache: \(pct(cachedBytes / Double(total)))")
        print("probe: cold baseline (F_NOCACHE write): residency \(pct(coldResidency)), read \(fmt(coldMBps)) MB/s")
        print("probe: F_NOCACHE read of a \(pct(warmBefore))-resident file: \(fmt(ncMBps)) MB/s")
    }
}

/// Fraction of a file's pages resident in memory, from mincore over a mapping
/// that is never touched, so measuring does not fault anything in.
func residency(_ url: URL) throws -> Double {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_size > 0 else { return 0 }
    let length = Int(st.st_size)
    guard let map = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else {
        throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }
    defer { munmap(map, length) }
    let page = Int(getpagesize())
    let pages = (length + page - 1) / page
    var vec = [CChar](repeating: 0, count: pages)
    guard mincore(map, length, &vec) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    return Double(vec.count { $0 & CChar(MINCORE_INCORE) != 0 }) / Double(pages)
}

private func writeNoCache(from source: URL, to target: URL) throws {
    let input = open(source.path, O_RDONLY)
    let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    guard input >= 0, output >= 0 else { throw POSIXError(.EIO) }
    defer { close(input); close(output) }
    _ = fcntl(output, F_NOCACHE, 1)
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    while true {
        let n = read(input, &buffer, buffer.count)
        guard n > 0 else { break }
        guard write(output, buffer, n) == n else { throw POSIXError(.EIO) }
    }
    fsync(output)
}

private func readNoCache(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { close(fd) }
    _ = fcntl(fd, F_NOCACHE, 1)
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    while read(fd, &buffer, buffer.count) > 0 {}
}

private func mean(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count) }
private func mb(_ bytes: Int64) -> Int64 { bytes / 1_000_000 }
private func fmt(_ value: Double) -> String { String(format: "%.1f", value) }
private func pct(_ value: Double) -> String { String(format: "%.1f%%", value * 100) }

extension VerificationCacheProbe {
    /// How long a freshly copied file stays resident, sampled over time with nothing else running.
    @Test func residencyDecay() async throws {
        let env = ProcessInfo.processInfo.environment
        let sourceRoot = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_SOURCE"]), directoryHint: .isDirectory)
        let destParent = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_DEST"]), directoryHint: .isDirectory)
        let source = try FileManager.default.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "CR3" }.sorted { $0.lastPathComponent < $1.lastPathComponent }[40]
        let size = Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let dest = destParent.appending(path: ".cardvault-cache-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dest) }
        let fs = LocalFileSystem()
        let target = dest.appending(path: source.lastPathComponent)
        _ = try await fs.copyExclusive(from: source, to: [target], expectedSize: size)
        let start = Date()
        var line = "probe: decay \(mb(size)) MB file:"
        for wait in [0.0, 0.5, 1, 2, 4, 8, 16, 30] {
            let elapsed = Date().timeIntervalSince(start)
            if wait > elapsed { try await Task.sleep(for: .seconds(wait - elapsed)) }
            line += " t=\(fmt(wait))s \(pct(try residency(target)))"
        }
        print(line)
        let readStart = Date()
        _ = try await fs.checksum(target, expectedSize: size)
        print("probe: decay read-back after 30 s: \(fmt(Double(size) / 1e6 / Date().timeIntervalSince(readStart))) MB/s, "
              + "residency after read \(pct(try residency(target)))")
    }
}

private enum WriteMode: String, CaseIterable, Sendable {
    case cached = "cached"
    case noCache = "F_NOCACHE"
    case noCacheAligned = "F_NOCACHE, aligned"
}

/// Copies the way `copyExclusive` does — 1 MiB reads through FileHandle, a write
/// per chunk, synchronize, close — differing only in how the output is opened.
private func probeCopy(from source: URL, to target: URL, mode: WriteMode) throws {
    guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw POSIXError(.EEXIST) }
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    switch mode {
    case .cached, .noCache:
        let output = try FileHandle(forWritingTo: target)
        if mode == .noCache { _ = fcntl(output.fileDescriptor, F_NOCACHE, 1) }
        while let data = try input.read(upToCount: 1 << 20), !data.isEmpty { try output.write(contentsOf: data) }
        try output.synchronize()
        try output.close()
    case .noCacheAligned:
        let fd = open(target.path, O_WRONLY)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var raw: UnsafeMutableRawPointer?
        posix_memalign(&raw, 16384, 1 << 20)
        defer { free(raw) }
        while true {
            let n = read(input.fileDescriptor, raw, 1 << 20)
            guard n > 0 else { break }
            guard write(fd, raw, n) == n else { throw POSIXError(.EIO) }
        }
        fsync(fd)
    }
}

extension VerificationCacheProbe {
    /// What F_NOCACHE costs a copy. Each mode copies its own slice of the card,
    /// so no mode benefits from source pages another mode left in cache; the
    /// slices rotate between rounds so no mode always gets the same files.
    @Test func noCacheWriteCost() async throws {
        let env = ProcessInfo.processInfo.environment
        let sourceRoot = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_SOURCE"]), directoryHint: .isDirectory)
        let destParent = URL(filePath: try #require(env["CARDVAULT_CACHE_PROBE_DEST"]), directoryHint: .isDirectory)
        let sliceBudget = Int64(env["CARDVAULT_CACHE_PROBE_BYTES"] ?? "") ?? 1_000_000_000
        let rounds = Int(env["CARDVAULT_CACHE_PROBE_ROUNDS"] ?? "") ?? 2
        let modes = WriteMode.allCases

        var all = try FileManager.default.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: [.fileSizeKey])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        // Skip what earlier probes read, so every slice starts cold.
        all = Array(all.dropFirst(Int(env["CARDVAULT_CACHE_PROBE_SKIP"] ?? "") ?? 400))
        var slices: [[(URL, Int64)]] = []
        var cursor = all.startIndex
        for _ in 0..<(modes.count * rounds) {
            var slice: [(URL, Int64)] = []
            var bytes: Int64 = 0
            while bytes < sliceBudget, cursor < all.endIndex {
                let size = Int64(try all[cursor].resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                slice.append((all[cursor], size)); bytes += size; cursor += 1
            }
            try #require(bytes >= sliceBudget, "card has too few files for \(modes.count * rounds) slices")
            slices.append(slice)
        }

        let dest = destParent.appending(path: ".cardvault-cache-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dest) }

        var results: [WriteMode: [(mbps: Double, resident: Double)]] = [:]
        var sliceIndex = 0
        for round in 0..<rounds {
            let order = round % 2 == 0 ? modes : modes.reversed()
            for mode in order {
                let slice = slices[sliceIndex]; sliceIndex += 1
                let folder = dest.appending(path: "\(round)-\(mode)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let bytes = slice.reduce(Int64(0)) { $0 + $1.1 }
                let start = Date()
                for (url, _) in slice { try probeCopy(from: url, to: folder.appending(path: url.lastPathComponent), mode: mode) }
                let mbps = Double(bytes) / 1e6 / Date().timeIntervalSince(start)
                let residencies = try slice.map { try residency(folder.appending(path: $0.0.lastPathComponent)) }
                // Correctness: the copy must read back identical to the source.
                let fs = LocalFileSystem()
                let probe = slice[slice.count / 2].0
                #expect(try await fs.checksum(probe) == fs.checksum(folder.appending(path: probe.lastPathComponent)))
                results[mode, default: []].append((mbps, mean(residencies)))
                print("probe: round \(round + 1) \(mode.rawValue): \(fmt(mbps)) MB/s, \(mb(bytes)) MB, "
                      + "resident after copy \(pct(mean(residencies)))")
                try FileManager.default.removeItem(at: folder)
            }
        }

        // Same comparison with the card out of the way: sources already in memory,
        // so the destination's write path is the only thing being timed.
        let warm = slices[0].prefix(12).map(\.0)
        for url in warm { _ = try Data(contentsOf: url) }
        print("probe: write-only (sources in memory, \(warm.count) files):")
        for _ in 0..<rounds {
            for mode in modes {
                let folder = dest.appending(path: "warm-\(mode)-\(UUID().uuidString)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let bytes = try warm.reduce(Int64(0)) { $0 + Int64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
                let start = Date()
                for url in warm { try probeCopy(from: url, to: folder.appending(path: url.lastPathComponent), mode: mode) }
                print("probe:   \(mode.rawValue): \(fmt(Double(bytes) / 1e6 / Date().timeIntervalSince(start))) MB/s")
                try FileManager.default.removeItem(at: folder)
            }
        }
    }
}
