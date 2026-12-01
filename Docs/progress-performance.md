# Progress reporting, transfer rate, and estimated time

CardVault publishes performance information without letting a fast drive drive
SwiftUI invalidation. This document records the design, the chosen thresholds,
the measurements behind them, and the measurements that still require hardware.

## Where the numbers come from

`LocalFileSystem` reports every chunk it reads or writes through an optional
`ByteHandler`. Those reports go to the `TransferCoordinator` actor, which owns a
`ProgressAggregator` for the phase in flight. The aggregator keeps the precise
counters and releases a `TransferProgress` snapshot only when a threshold is
crossed. Nothing reaches the main actor between snapshots, so chunk frequency and
UI invalidation frequency are decoupled.

Copy and verification each get their own aggregator. They never share counters,
rate samples, or throttling state, and `AppModel` stores them in separate
properties so a verification update does not invalidate the copy view.

### Work bytes

`completedBytes` and `totalBytes` count *work* bytes rather than payload bytes.
A file that is hashed at the source and written to two destinations contributes
its size three times to the copy phase, and twice to the verification phase. The
bar and the estimate therefore describe the same quantity, and a resumed
transfer credits skipped work so the bar still reaches 100 percent.

### Rate and estimate

The rate is the slope across a sliding window of samples: committed samples are
spaced at least `rateSampleInterval` apart to bound memory, and the most recent
observation is always included so the estimate stays current between them. A
window shorter than one sampling interval reports no rate at all — a single
fast chunk read from cache would otherwise be published as tens of gigabytes per
second. The estimate is simply the remaining work bytes divided by that rate.

The rate the UI shows is not that work rate. With two destinations every byte
counts three times while copying, so a transfer delivering 2.2 MB/s of photos to
each drive would read as 6.5 MB/s, and the same card would appear to speed up
when a backup was added. Each snapshot carries the phase's `passesPerFile` (the
hash plus one write per destination when copying, one read-back per destination
when verifying), and `photoBytesPerSecond` divides it out: photo bytes per
second, what each destination is receiving or having read back. The estimate
stays on work bytes, because the work is what has to finish.

Both values are estimates and are labelled as such in the UI ("Estimated ·
140 MB/s · 2 min remaining"). Neither is used for any correctness decision.

## Chosen thresholds

| Knob | Value | Why |
| --- | --- | --- |
| `progressInterval` | 0.2 s | Hard cap of five UI snapshots per second per phase. Fast enough to read as live motion, slow enough that SwiftUI invalidation is not measurable against I/O. |
| `rateWindow` | 5 s | Long enough to absorb per-file boundaries and manifest writes; short enough that a card slowing down shows up within a few seconds. |
| `rateSampleInterval` | 0.1 s | Bounds retained samples to about 50 per phase, and sets the shortest window a rate may be computed from. |
| `chunkBytes` | 1 MiB | Unchanged from V1. Large enough to keep syscall overhead irrelevant on SD cards, small enough to keep cancellation responsive at chunk granularity. |
| `destinationConcurrency` | 1 | Sequential by default. See below. |
| `separateDeviceConcurrency` | 2 | Used instead when every destination is provably on its own hardware. See "Verification alongside the copy". |
| `overlapVerification` | true | File N is read back while file N+1 copies. See "Verification alongside the copy". |
| `prefetchSourceHash` | true | File N+1 is hashed on the card while file N is written. See "Hashing the next file during the write". |
| `networkManifestBatchFiles` | 16 | A network destination's record is saved once per this many files. See "Work per file in the copy phase". |
| `networkManifestBatchBytes` | 512 MiB | Caps a batch of large video files, so a crash mid-batch costs at most this much re-copying. |
| `localManifestBatchFiles` | 64 | A local destination's record is saved once per this many files. See "Local destinations". |
| `localManifestBatchBytes` | 512 MiB | The same cap for local destinations: at SSD speeds, a few seconds of re-copying after a crash. |

All twelve live in `TransferTuning`, are injected into `TransferCoordinator`, and
are internal tuning values rather than user-facing settings.

### Why the byte-count trigger was removed

An earlier revision also released a snapshot every 8 MiB, on the theory that a
fast drive should report more often. Measured on this machine's internal SSD it
did the opposite of what was wanted: at roughly 2.4 GB/s of work bytes it
produced **250 snapshots per second**, one main-actor hop each. Making
`progressInterval` the only trigger dropped the same transfer to **9 snapshots
total** (about 10 per second, boundaries included) with no visible loss of
fidelity. Time is now the only trigger, which also makes the cap trivially
testable.

## Measurements

Reproduce with:

```bash
swift test -Xswiftc -DCARDVAULT_BENCHMARK --filter ProgressBenchmark
```

512 MiB across 16 files, Apple silicon internal SSD, Debug build. Both
destinations were directories on that same SSD.

| Run | Elapsed | Snapshots | Snapshots/s | Peak reported rate |
| --- | --- | --- | --- | --- |
| Single destination | 0.91 s | 9 | 9.9 | 2290 MB/s |
| Dual, `destinationConcurrency: 1` | 1.34–1.83 s | 12–14 | 7.7–8.9 | 2281 MB/s |
| Dual, `destinationConcurrency: 2` | 1.24–1.46 s | 12–13 | 8.9–9.7 | 2341 MB/s |

Bounded-concurrency verification is 7–20 percent faster here, but both
destinations shared one physical device, which is the case concurrency helps
least. That is why the default stays at 1: the gain is small, and overlapping
reads on one device is the shape most likely to hurt removable media.

### Still to measure on hardware

These require the physical devices and are not yet recorded:

- SwiftUI view invalidation counts from Instruments' SwiftUI instrument
  (`View Body` / `View Properties`), copy phase and verification phase, before
  and after this change.
- Sequential versus `destinationConcurrency: 2` on a representative SD card
  reader plus two *separate* external drives.
- Copy throughput from a real card reader, rather than a local source folder, to
  a local primary plus an NFS or SMB backup.
- Rate and estimate stability on a UHS-I card, where per-file overhead is a much
  larger share of elapsed time than on the SSD above.

Record results in this table when the runs happen; change
`TransferTuning.default` only alongside a row here that justifies it.

## Work per file in the copy phase

Each file used to be read from the card once to hash it and then once more for
every destination, and the manifest was saved to every destination before and
after each destination's copy. With a network backup, that made the server's
round trips, not the card, set the pace: one real transfer to an NFS share over
Wi-Fi spent as many RPCs on manifest creates, renames, locks and commits as on
photo data, and the card sat mostly idle.

The copy now reads each file once and writes every chunk to all destinations
before reading the next chunk. Like the hashing pass, that read computes a
digest, and a file whose second read disagrees with the first is failed at
every destination as `sourceChanged` instead of being caught later as a
verification mismatch. The hashing pass
itself stays separate, so the recorded source digest still comes from a read
independent of the one that produced the copies.

Each destination's failure is still its own: a destination that stops is closed,
its partial file removed, and its error recorded, while the others finish the
same file from the same read. Every copy is still flushed, sized, and read back
for verification.

Per file, with two destinations:

| | Before | After |
| --- | --- | --- |
| Reads of the source | 3 | 2 |
| Manifest saves, copy phase | 8 | 1 per batch on each record |
| Manifest saves, verification | 4 | 1 per batch on each record |
| Files written per manifest save | 3 (temp, `.atomic` temp, `.previous` copy) | 1 (`.previous` is a hard link) |

Before any byte of a file is written, every copy about to start is recorded as
`copying`, so recovery's rule — only a file the manifest records as in progress
may be removed and retried — holds for every destination at once. Each
destination's record is saved once per batch (64 files or 512 MiB locally, 16
files or 512 MiB on a network mount): before a batch's first copy it marks every
file of the batch as `copying`, and the results ride along with the next batch
or the phase's closing save. A record that is behind only claims less than is
true, and recovery resumes from the furthest-along one, so a crash mid-batch
costs re-copying that batch, never a claim made without a read. The contract is
in `manifest-schema-v1.md`. `FaultInjectionTests` pins the counts
(`sourceReadsPerFile`, `manifestSavesPerBatch`, `networkManifestSavesPerBatch`)
and the ordering (`localRecordLeadsEveryCopy`, `networkRecordLeadsEveryCopy`,
`terminationMidLocalBatch`, `terminationMidNetworkBatch`).

### Local destinations

Local records were saved per file until a real transfer showed what that cost.
A save encodes the whole manifest, and the manifest lists every file of the
transfer, so its price grows with the card, not with the file being recorded.
On a 128 GB card of 3,472 files (CR3 plus JPG) copied to a SanDisk Extreme SSD
at 10 Gb/s through a 5 Gb/s reader, the manifest was 1.7 MB and each save took
about 34 ms. Twice per file, that was as long as copying an average 15 MB file
from a card that reads at 225 MB/s. A 5-second `sample` of the running app put
51% of the copy task's time in `ManifestStore.save` (JSON encoding nearly all of
it), 31% in reading and hashing the card, and 18% in writing and flushing the
copy. The card delivered 108 MB/s against 225 MB/s raw, and the SSD wrote about
20 MB/s more than the card read, all of it manifest.

On that card a batch is about 34 files, capped by its 512 MiB, so the manifest
is saved about once every two seconds of copying instead of about fourteen
times a second.

### Measured against a network backup

`ProgressBenchmark/measureNetworkBackup` copies 64 raw-sized files (6 MiB each,
384 MiB) to a local primary and to a folder on a network share, then verifies
both. It is opt-in:

```bash
CARDVAULT_BENCH_NETWORK_DESTINATION=/Volumes/share/scratch swift test --disable-sandbox -Xswiftc -DCARDVAULT_BENCHMARK --filter ProgressBenchmark/measureNetworkBackup
```

NFSv3 share (`rsize`/`wsize` 32 KiB) on a ZFS NAS, reached over Wi-Fi 6E at a
1200 Mbps link rate, 3.8 ms round trip. A plain sequential read from the same
share measured 49 MB/s. Two interleaved runs each, Debug build:

| Build | Elapsed | Per file | Payload rate |
| --- | --- | --- | --- |
| Before (one read per destination, saves per file and destination) | 320–347 s | 5.0–5.4 s | 1.2–1.3 MB/s |
| Single read, saves per file | 154–181 s | 2.4–2.8 s | 2.2–2.6 MB/s |
| Single read, network record per batch, linked `.previous` | 31–36 s | 0.48–0.56 s | 11.2–13.0 MB/s |

The remaining gap to the share's sequential rate is per-file work that no batch
removes: each copy's flush is a commit on the server, dates are set and read back,
and the copy is read back in full for verification.

`ProgressBenchmark` before and after, three runs each on this machine's SSD:
snapshot rates are unchanged (5–11 per second), and elapsed times overlap
within run-to-run noise (dual-destination: 1.5–3.9 s before, 1.9–3.1 s after).
Both destinations of that benchmark sit on the same fast flash, which is the case
this change helps least; the network table above is where it shows.

## Verification reads the device, not the cache

A copy's pages stay in the unified buffer cache after it is written. If
verification finds them there, it is served from memory. That proves the kernel
holds the right bytes, but it says nothing about the disk, its controller, or
the cable. `VerificationCacheProbe` (opt-in, see the file for its variables)
measures this with `mincore` and read timing, on an M1 with 8 GB of RAM and a
UHS-I card in a USB-C reader:

| | Result |
| --- | --- |
| Fresh copy resident in memory, ordinary writes | 100% of every file |
| Resident when the separate verify phase reached it, 3 GB transfer | 0%, on the external and internal SSD alike |
| Resident at verification, 311 MB transfer | 0%, or the last 15% of the bytes in one of two runs |
| `F_NOCACHE` set on the *read* of a resident file | still read from memory, 6–7 GB/s |
| Fresh copy resident after an `F_NOCACHE` *write* | 0% |
| Copy rate from the card, ordinary vs `F_NOCACHE` writes | 168–221 vs 211–229 MB/s; the reader is the limit |
| Write rate to the external SSD, sources already in memory | 625 vs 450–540 MB/s |

So the separate verify phase was only reaching the disk because there was enough
other traffic in between to push the copies out of memory. The overlapped
read-back below reads each copy just after it is written, so without the hint
it would read memory every time.
`copyExclusive` now sets `F_NOCACHE` on each destination that `fstatfs` reports
as `MNT_LOCAL`. That removes the dependence on timing, and at card-reader
speeds the hint costs nothing. Its cost only appears once a source can feed a
destination faster than about 450 MB/s. Network mounts are left alone: reopening
the file is what reaches the server there, and `F_NOCACHE` is no bypass
([network-destinations.md](network-destinations.md)).

## Verification alongside the copy

Verification used to start only after the last file was copied, so with a
network backup each phase left the other's hardware idle: while copying, the
share waited on card reads; while verifying, the card sat idle and the read-back
from the share was the only work in flight.

Now file N is read back from every destination while file N+1 is copied, one
file deep. Each read-back runs on its own `LocalFileSystem` peer, since sharing
the copy's actor would serialise the two again. The results are held on the
coordinator and recorded in the verification phase's first save rather than as
they finish. A conflict pauses the transfer before verification, and a paused or
interrupted transfer then claims nothing verified, exactly as before. Nothing is
lost by holding them: a resume reads every `.copied` file back again anyway. It
also removes the per-file verification save for every overlapped file, which on a
network record is a run of round trips.

Copy and verification keep separate aggregators, so the two bars move together
and each is still capped at five snapshots per second. While the copy runs, the
header, the destination rows, and the estimate follow the copy; "Verifying" is
shown only once the last file is written. No verification snapshot reports its
phase complete before the copy's does (`ProgressTests/overlappedPhasesStayIndependent`).

Read-back of several destinations at once is still held to
`destinationConcurrency` (1) when the destinations might share hardware. When
every pair is provably apart — a local disk beside a network share, or two local
disks Disk Arbitration places on different whole devices — it uses
`separateDeviceConcurrency` (2) instead. A fallback identity never proves that,
and neither do two network mounts with different host names
(`VolumeIdentity.isOnSeparateHardware(from:)`).

`ProgressBenchmark/measureOverlap`, 512 MiB across 16 files, two destinations on
an M3 Pro's internal SSD, Debug build, nine interleaved runs each, measured with
`F_NOCACHE` writes (above) so every read-back reaches the disk:

| Run | Elapsed | Median |
| --- | --- | --- |
| Verification after copy | 1.34–4.75 s | 1.86 s |
| Verification alongside copy | 0.88–5.76 s | 2.57 s |

In that benchmark the source sits on the same SSD as both destinations, so the
copy's reads, its writes and the read-back all compete for one device. Once the
read-back stopped coming from memory, overlap there became slower at the median
and far more variable; an earlier measurement, taken before `F_NOCACHE`, showed
it winning (2.44–3.32 s against 1.77–2.22 s) only because its reads were served
from cache. No real transfer has that shape: the source is a card, and the card
is the slowest device in the chain. The real-hardware table below is the one the
default rests on.
The network case is the one the change is for; `measureNetworkBackup` now runs
both shapes back to back:

```bash
CARDVAULT_BENCH_NETWORK_DESTINATION=/Volumes/share/scratch swift test --disable-sandbox -Xswiftc -DCARDVAULT_BENCHMARK --filter ProgressBenchmark/measureNetworkBackup
```

Same 64 raw-sized files (384 MiB) to a local primary and a folder on an NFS
share (`files-fast` on the same ZFS NAS as the table above), two runs each,
Debug build, the two shapes interleaved within each run, with `F_NOCACHE` on the
local primary and the local record saved per batch:

| Run | Elapsed | Per file | Payload rate |
| --- | --- | --- | --- |
| Verification after copy, one destination at a time | 31.2–38.6 s | 0.49–0.60 s | 10.4–12.9 MB/s |
| Verification alongside copy, local and share together | 21.0–34.1 s | 0.33–0.53 s | 11.8–19.2 MB/s |

That is 12–33 percent less elapsed time on the case the change is for, and the
row that justifies `overlapVerification` and `separateDeviceConcurrency` as
defaults. Before `F_NOCACHE` the same benchmark measured 26.6–27.6 s against
18.1–21.8 s; the share's own timings vary from run to run more than either
change accounts for.

### Measured on real hardware

`ProgressBenchmark/measureRealHardware` copies from a real card with the
coordinator's own I/O path. Each run takes its own unread 0.9 GB slice of the
card, so no run reads source pages an earlier one left in memory, and the two
shapes alternate which goes first. M3 Pro, Debug build, a 128 GB card of Canon
R7 CR3 and JPG pairs in a SanDisk SDDR-C751 USB reader; the internal SSD, a 1 TB
SanDisk Extreme USB SSD (`photos_staging`), and the `files-fast` NFS share.
Three rounds per configuration, every run verified:

| Destinations | Verification after copy | Verification alongside copy | Faster |
| --- | --- | --- | --- |
| Internal + external SSD | 10.8–11.5 s (mean 11.1) | 8.3–9.3 s (mean 8.7) | 22% |
| Internal SSD + NFS | 40.9–43.6 s (mean 42.4) | 28.2–30.6 s (mean 29.7) | 30% |
| External SSD + NFS | 46.4–67.5 s (mean 55.0) | 30.1–40.8 s (mean 34.3) | 38% |
| External SSD alone | 9.4–10.5 s (mean 10.0) | 7.5–8.9 s (mean 8.1) | 19% |
| Internal SSD alone | 8.2–8.9 s (mean 8.6) | 7.2–8.2 s (mean 7.6) | 12% |
| NFS alone | 40.2–51.6 s (mean 45.7) | 32.8–38.7 s (mean 36.1) | 21% |

Overlap was faster in all eighteen paired runs, including a single destination,
where the copy and the read-back share one device. The card is the bottleneck:
while it delivers file N+1, reading file N back from an SSD or the share fits in
time the destination would otherwise spend idle. That is why
`overlapVerification` is on for every destination rather than only for
destinations on separate hardware. The pairs above that are provably apart also
read their destinations back two at a time (`separateDeviceConcurrency`).

```bash
CARDVAULT_BENCH_SOURCE=/Volumes/CARD CARDVAULT_BENCH_PRIMARY=/path/on/primary CARDVAULT_BENCH_BACKUP=/path/on/backup \
  CARDVAULT_BENCH_SLICE_BYTES=900000000 CARDVAULT_BENCH_ROUNDS=3 \
  swift test --disable-sandbox -Xswiftc -DCARDVAULT_BENCHMARK --filter ProgressBenchmark/measureRealHardware
```

`CARDVAULT_BENCH_SKIP_BYTES` starts each configuration further into the card, so
successive configurations also read unread photos. A destination folder must not
be under `/private`: the containment check resolves that prefix differently on its
two sides and refuses every copy.

## Hashing the next file during the write

Per file, the copy used to run strictly in turn: hash the file from the card,
then write it to every destination and flush, then set its dates, and only then
start hashing the next file. The card is the slowest device in the chain, and it
sat idle for every write, flush and date update. The rows above show it: copying
to the external SSD alone reached roughly half of what the reader delivers raw.

Now the hash of file N+1 starts, on its own `LocalFileSystem` peer, as soon as
file N's hash is in hand, and runs while file N is checked for conflicts,
written, flushed and dated. It is the same read as before — the independent
pass that produces the source digest — only earlier. File N's copy normally
reads its source from the pages its own hash just brought into memory, so the
card usually serves only the next file's hash, and at most one extra photo is
held in memory. Under memory pressure those pages can be evicted first, and then
file N's copy reads the card alongside that hash: slower, never wrong, since the
copy is still checked against file N's recorded digest.

A failure of that hash is held until file N+1's turn, so the transfer stops
where it always did: after file N has finished. A transfer that stops for any
other reason waits for the prefetched hash to end before it returns, so no read
of the card is still running once the transfer says it has stopped
(`FaultInjectionTests/nextHashOverlapsCopy`, `cancellationWaitsForPrefetch`).

Because the next file's hash and this file's copy now read the card at the same
time, the order of two reads is no longer fixed. Fault tests that place a card
disconnection therefore name the files that fail (`FaultFixture.cardGone(after:)`)
rather than counting reads.

`ProgressBenchmark/measureRealHardware` with `CARDVAULT_BENCH_COMPARE=prefetch`,
same M3 Pro, Debug build, card and reader as above, overlapped verification in
both shapes, 0.9 GB unread slices, three rounds per configuration, every run
verified:

| Destinations | Without prefetch | With prefetch | Faster |
| --- | --- | --- | --- |
| External SSD alone | 5.4–5.6 s (163–167 MB/s) | 3.8–4.1 s (222–236 MB/s) | 27% |
| Internal + external SSD | 5.7–5.8 s (160 MB/s) | 4.1–4.4 s (209–226 MB/s) | 25% |
| Internal SSD alone | 4.5–4.6 s (198–206 MB/s) | 3.8–4.0 s (230–235 MB/s) | 14% |

With the prefetch every configuration copies at about the reader's raw rate, so
the card, not the coordinator, is the limit again. Not yet measured: a network
destination, where the write side is slower and the card's idle share larger.

```bash
CARDVAULT_BENCH_COMPARE=prefetch CARDVAULT_BENCH_SOURCE=/Volumes/CARD CARDVAULT_BENCH_PRIMARY=/path/on/primary \
  CARDVAULT_BENCH_SLICE_BYTES=900000000 CARDVAULT_BENCH_ROUNDS=3 \
  swift test --disable-sandbox -Xswiftc -DCARDVAULT_BENCHMARK --filter ProgressBenchmark/measureRealHardware
```

The copy phase's closing snapshot is now published right after the last file's
copy, before that file's read-back starts. It used to be published after the
last read-back had been waited for, so with the right timing a verification
snapshot reported its phase complete before the copy's did — reproducible on
the earlier code by turning throttling off, which
`ProgressTests/overlappedPhasesStayIndependent` now does.

## What did not change

Copy at 100 percent is a phase boundary, never a result, and so is a
read-back that has caught up with it. `TransferProgress`
exposes `isPhaseComplete` for the phase only, the copy card says "Copy complete —
verification still in progress", and the only success indicator in the UI reads
from `TransferOutcome`. Checksums, flush and close ordering, the
existing-conflict rules, and whole-file resume are untouched: verification still
computes one SHA-256 per destination copy and compares it to the source digest,
and manifest updates are still applied in destination order even when the
hashing that produced them ran concurrently; they are persisted once per batch.
