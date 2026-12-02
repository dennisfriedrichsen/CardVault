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

## Both dates in one request

`FileManager.setAttributes` takes one date per call and issues one request per
call, so carrying a source's creation and modification dates onto a copy cost
two round trips on a share. `LocalFileSystem.applyTimestamps` writes both in a
single `setattrlist(2)` where both are wanted, and falls back to the per-date
calls when the combined write is refused — `TimestampOutcome` records a
shortfall per date, and a combined refusal does not say which date caused it.

Measured against an SMB share on the same NAS (`smbfs`, same Wi-Fi link), 40
files per arm, three alternating rounds, each arm including the read-back that
confirms the dates afterwards:

| Date write | Per file |
| --- | --- |
| Two `setAttributes` calls | 18.9–20.0 ms |
| One `setattrlist` | 14.2–14.8 ms |

About 5 ms per file, and it retires an ordering hazard as well: the per-date
path writes the creation date first because a file system that touches the
modification time while setting a birth time would otherwise undo the date that
matters, and one operation cannot do that to itself.

NFS is unaffected, which the same measurement confirms: the export stores no
birth time, `supportsCreationDates` establishes that once per destination, and
only the modification date is ever written there — one request already.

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
destination faster than about 450 MB/s.

Network mounts are left alone, and the reason given here used to be that
reopening the file is what reaches the server there. That was asserted, never
measured. `NetworkVerificationCacheProbe` measures it, bracketing each read-back
with `nfsstat -c` so the server's own view decides: READ RPCs at the mount's
`rsize` are the bytes the server actually served. Against an NFSv3 share,
24 x 6 MiB per mode, four runs:

| Read-back of a freshly copied file | Bytes from the server, range over six runs |
| --- | --- |
| CardVault's order: copy, dates, read back | 21-50% |
| The same without the date write | 21-63% |
| `F_NOCACHE` on the read handle | 4-50% |
| `F_FLUSH_DATA` before the read | 13-38% |
| `msync(MS_INVALIDATE)` before the read | 100%, every file, every run |
| **`F_NOCACHE` on the *write* handle** | **100%, every file, every run** |

The outcome is all or nothing per file: a file is either read entirely from the
server at share speed (40-65 MB/s here) or entirely from memory at 400-1400 MB/s,
and `mincore` residency agrees with the RPC count exactly, so it does describe an
NFS file after all. Which files land which way is eviction luck, and it moves by
a factor of three between runs of the same probe. So on a network destination the
read-back currently proves an unpredictable fraction of each transfer.

`F_NOCACHE` on the read side is no bypass, exactly as on a local resident file,
and `F_FLUSH_DATA` does nothing either. Two things do work. `msync(MS_INVALIDATE)`
drops the cached pages before the read. Better, `F_NOCACHE` on the *write* handle
leaves nothing resident to begin with — the same hint `copyExclusive` already
sets for local destinations and skipped here, which the sentence above was wrong
to rule out: it was never the write side that was measured. The write-side hint
costs nothing on the copy (35.3 against 34.7 MB/s to the share), needs no mapping
of every verified file in the read-back path, and is a documented caching hint
rather than an advisory side effect of `msync` that could stop working silently.

So `copyExclusive` now sets the hint on every destination, and
`keepNetworkCopiesOutOfCache` exists only so this benchmark can still price the
difference. What it costs is not the copy but the
read-back, which stops being a 620 MB/s read of memory and becomes a 49 MB/s read
of the share — and most of that hides behind the next file's copy, so the
transfer pays far less than the read-back does. `measureNetworkCacheHint`
alternates the two settings and reports medians, because one pair of runs cannot
separate a change this size from the share's own drift:

| Network destination, 64 x 6 MiB, four rounds | Runs | Median | Per file |
| --- | --- | --- | --- |
| Cache hint on local destinations only (shipped) | 18.4, 18.7, 18.9, 18.5 s | 18.7 s | 0.29 s |
| Cache hint on the network destination too | 20.4, 20.2, 20.3, 21.4 s | 20.4 s | 0.32 s |

**+9.1%**, with 3% and 6% spread inside each setting and no overlap between them:
every run of one is slower than every run of the other. So honest verification on
a share costs about a tenth of the transfer, not the third or more that the
read-back's own slowdown would suggest. That is the price of the hint being on,
and it is paid for every network destination now.

On SMB it costs considerably more, and for a reason the probe explains. Against
an `smbfs` mount of the same server, 16 files per mode:

| Read-back mode | Resident | From the server | Read rate |
| --- | --- | --- | --- |
| What shipped before | 100% | 0%, all 16 files | 938 MB/s |
| The same without the date write | 100% | 0%, all 16 files | 1053 MB/s |
| `F_NOCACHE` on the read handle | 100% | — | 50 MB/s |
| `F_FLUSH_DATA` before the read | 100% | 0%, all 16 files | 1019 MB/s |
| `msync(MS_INVALIDATE)` before the read | 0% | 100%, all 16 files | 70 MB/s |
| `F_NOCACHE` on the *write* handle | 0% | 100%, all 16 files | 74 MB/s |

SMB was worse than NFS, not better: every byte of every file came from memory,
rather than the unpredictable fraction NFS gave. So the baseline was fast because
verification was not really happening, and making it honest costs the whole
read-back:

| SMB destination, 64 x 6 MiB, four rounds | Runs | Median | Per file |
| --- | --- | --- | --- |
| Hint on local destinations only | 16.1, 16.0, 16.0, 16.2 s | 16.1 s | 0.25 s |
| Hint on the network destination too | 21.0, 21.1, 22.2, 21.1 s | 21.1 s | 0.33 s |

**+31.6%**, with 1% and 6% spread and no overlap between the sets. The share where
the read-back proved least is the one where fixing it costs most, which is an
argument for the hint rather than against it: the alternative is to skip the fix
exactly where the gap was total.

Measured again on the same share once both dates went into one `setattrlist`
(#112) and the next file's hash began running during this file's write (#113),
in two sessions of four and three alternating rounds:

| SMB destination, 64 x 6 MiB, seven rounds | Runs | Median | Per file |
| --- | --- | --- | --- |
| Hint on local destinations only | 15.8, 14.9, 14.8, 14.9, 14.7, 14.5, 15.0 s | 14.9 s | 0.23 s |
| Hint on the network destination too (shipped) | 19.4, 19.6, 19.7, 19.9, 19.6, 20.3, 19.4 s | 19.6 s | 0.31 s |

**+31.5%**: the hint costs what it did, because neither change touches the
read-back that is its whole cost. Both settings got faster by about the same
1.2–1.5 s, roughly 20 ms per file. About 5 ms of that is the single date write;
the rest cannot be split between the prefetch and the share's drift from one
day to the next. Against the 16.1 s measured before the hint, an SMB transfer
now costs about 22% more rather than 31%. The benchmark's source is a local
temporary folder, not a card, so this says nothing about how much of a card's
idle time the prefetch recovers on a network destination.

`smbfs` exposes no per-operation client counters, so those rows are judged by
mincore residency and read rate. On NFS, where `nfsstat -c` does give the server's
view, residency agreed with the RPC count file for file in every mode, which is
what makes it usable on its own here.

Two mounts of one server are not every share. `fcntl` is advisory and its result
is unchecked, so a client that ignores the hint behaves exactly as it did before.
Note also that `F_NOCACHE` on the *read* handle does force a real read on SMB
while doing nothing on NFS — the claim that it is no bypass is specific to NFS,
not general.

An earlier pair of one-shot runs gave 17.2 s and 32.4 s for the same
configuration and looked like noise too large to measure against. Nothing in the
eight alternating runs above reproduced it; it was load from elsewhere on the
share. One-shot comparisons on a network destination are not worth making.

See [network-destinations.md](network-destinations.md) for what a verified copy on
a share can and cannot prove, and #108.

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
the card, not the coordinator, is the limit again.

```bash
CARDVAULT_BENCH_COMPARE=prefetch CARDVAULT_BENCH_SOURCE=/Volumes/CARD CARDVAULT_BENCH_PRIMARY=/path/on/primary \
  CARDVAULT_BENCH_SLICE_BYTES=900000000 CARDVAULT_BENCH_ROUNDS=3 \
  swift test --disable-sandbox -Xswiftc -DCARDVAULT_BENCHMARK --filter ProgressBenchmark/measureRealHardware
```

### With a network destination

The same benchmark against the NAS's `files-fast` NFSv3 export
(`rsize`/`wsize` 32 KiB) and its `photos-fast` SMB 3.1.1 share (signed, not
encrypted), over the same Wi-Fi 6E link at a 4 ms round trip, with `F_NOCACHE`
on network copies and both dates in one request. Same M3 Pro, Debug build, card and reader;
0.9 GB unread slices, three rounds per configuration (five for External SSD +
SMB, after one outlier), alternating which setting goes first, every run
verified.

What the devices allow on their own, measured with `F_NOCACHE` on 1 GiB: the card
reads 227 MB/s; the NFS export writes 80 MB/s and reads 59 MB/s; the SMB share
writes 49 MB/s and reads 66 MB/s. Every copy on a share is written and then read
back over the same link, so the share's ceiling for a verified copy is about
34 MB/s on NFS and 28 MB/s on SMB — well under the card.

| Destinations | Without prefetch, median (range) | With prefetch, median (range) | Prefetch faster |
| --- | --- | --- | --- |
| NFS alone | 27.4 MB/s (24.5–31.3) | 28.9 MB/s (27.4–32.7) | 3 of 3 rounds |
| SMB alone | 24.9 MB/s (24.6–25.9) | 26.1 MB/s (25.5–26.6) | 3 of 3 |
| Internal SSD + NFS | 31.0 MB/s (28.6–31.7) | 33.0 MB/s (31.5–33.6) | 3 of 3 |
| Internal SSD + SMB | 24.4 MB/s (23.9–25.4) | 25.5 MB/s (25.3–26.9) | 3 of 3 |
| External SSD + NFS | 26.7 MB/s (23.1–28.2) | 28.9 MB/s (26.5–30.4) | 3 of 3 |
| External SSD + SMB | 24.2 MB/s (22.5–26.6) | 24.0 MB/s (15.2–27.6) | 3 of 5 |

The prefetch still helps, by 4–8 percent in five of the six configurations, and
in the sixth the difference is inside the share's own run-to-run noise. The 15.2 MB/s run was the share, not the coordinator: two more
rounds on unread photos measured 23.9–25.5 MB/s. The gain is small because with a
share in the transfer the card is no longer the slowest device; every
configuration runs at 85–97 percent of the share's verified-copy ceiling, and a
local destination beside the share costs nothing measurable. What remains on a
network path is the mount and the link (`network-destinations.md`, "Speed"), not
the coordinator.

In the same session the local configurations repeated the table above: with the
prefetch 224–234 MB/s on every local destination and pair, against the card's
227 MB/s raw.

The copy phase's closing snapshot is now published right after the last file's
copy, before that file's read-back starts. It used to be published after the
last read-back had been waited for, so with the right timing a verification
snapshot reported its phase complete before the copy's did — reproducible on
the earlier code by turning throttling off, which
`ProgressTests/overlappedPhasesStayIndependent` now does.

## Committing each copy while the next file writes: measured, not shipped

On a share `close()` is the commit, and it runs at the end of `copyExclusive`, so
file N+1's copy waits for file N's commit. #88's standalone harness found that
handing the still-open write handle to the verification step, which commits and
closes it while the next file writes, ran about 1.5× faster on the NAS's slow
pool. #116 built that inside the coordinator and measured it there. The
prototype met all four of the issue's conditions:

- `copied` was recorded only once the commit landed.
- A refused commit was recorded as a copy failure.
- The per-file order stayed flush, dates, size check, read-back.
- No write handle outlived the transfer on success, a failed backup, a pulled
  card, or a stop.

It was not shipped, because the gain went away on real hardware.

Same M3 Pro, Debug build, Wi-Fi 6E at about 4 ms round trip. Synthetic runs used
32 files of 6 MiB generated on the internal SSD, so the source was already in
memory, alternating which setting went first, four rounds:

| Destinations | Inline commit, median | Deferred commit, median | Deferred faster |
| --- | --- | --- | --- |
| NFS `files-local` (slow pool) alone | 14.2 s | 11.9 s | 16%, 4 of 4 rounds |
| NFS `files-fast` alone | 10.0 s | 9.3 s | 7%, 4 of 4 |
| SMB `photos-fast` alone | 10.8 s | 10.7 s | none |
| Internal SSD + SMB `photos-fast` | 11.1 s | 10.3 s | 7%, 3 of 4 |
| Internal SSD alone, 64 files | 0.4 s | 0.3 s | inside the noise |

The fast pool gained where #88's harness had found nothing. The prototype also
moved the date write off the copy path along with the commit, which is the likely
difference.

Then a real card through `measureRealHardware`, with the internal SSD as Primary
and a share as Backup. Each run copied about 1 GB of photos no earlier run had read:

| Backup | Inline commit | Deferred commit |
| --- | --- | --- |
| NFS `files-local`, four rounds | 23.4, 22.8, 21.9, 24.5 MB/s | 26.4, 22.5, 24.0, 22.0 MB/s |
| SMB `photos-fast`, two rounds | 26.9, 26.8 MB/s | 28.8, 27.2 MB/s |

Over NFS the two settings are indistinguishable. In every round the faster run
was the one whose slice held fewer files, whichever setting it used. Over SMB the
difference is at most 1–7 percent from two rounds. With a card in the chain, the
card and the share's write rate already bound the transfer, and every
configuration runs near the share's verified-copy ceiling
([With a network destination](#with-a-network-destination)). So the commit wait the
handoff removes is not what the user waits on. It only shows when the source is
already in memory, which is never true of a real ingest.

Against that gain, the handoff would add the riskiest piece of the copy path: a
write handle owned in turn by two tasks, with every way out of the transfer
required to close it. It would also put each destination's record one file
further behind the disk. That is safe, since a record that is behind only ever
claims less, but it is real.

Two things the prototype turned up did ship:

- **The size check could answer from a cache.** `fileSize` read
  `URL.resourceValues`, which caches per URL instance. The prototype's
  verification step reused the copy's `URL`, which the conflict classifier had
  already asked about while a partial file was at that path, and the size check
  reported the partial file's size for a complete copy. The inline path only
  avoided this because it builds a fresh `URL` for verification.
  `LocalFileSystem.fileSize` now clears the cache before reading
  (`CommitTests/fileSizeIsNeverCached`).
- **Commit is now a fault point.** `FileSystemOperation.commit` covers the flush
  and close at the end of each copy, so a device that takes every write and then
  refuses to keep them can be posed. A refused commit is recorded as a copy
  failure, never as a mismatch (`CommitTests/commitFailureIsACopyFailure`).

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
