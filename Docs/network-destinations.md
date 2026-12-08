# Network destinations

CardVault accepts a mounted NFS or SMB share as any destination, Primary included. This is the
contract for what it can and cannot tell about one, and why the rules are drawn where they are.

Mounting is out of scope. The user mounts the share in Connect to Server; CardVault sees an ordinary
path under `/Volumes` and needs no additional entitlement to reach it.

## What a share reports about itself

Measured on a MacBook Pro against one NAS exporting three NFS datasets and one SMB share:

| fact | `/Volumes/files-photos` | `/Volumes/photos-fast` | `/` (APFS) |
| --- | --- | --- | --- |
| `DADiskGetBSDName` | **nil** | **nil** | `disk3s1s1` |
| `.volumeUUIDStringKey` | **nil** | **nil** | `D3DC36BE-…` |
| `.volumeIsLocalKey` | false | false | true |
| `statfs.f_fstypename` | `nfs` | `smbfs` | `apfs` |
| `statfs.f_mntfromname` | `mercury.local:/mnt/tank/files-photos` | `//denny@mercury.local/photos-fast` | `/dev/disk3s1s1` |
| `statfs.f_fsid` | `436207624,2` | `905969674,30` | `16777235,26` |

Two consequences run through everything below.

**Disk Arbitration never describes a share.** `DADiskCopyDescription` does return a dictionary — it
even sets `DAVolumeNetwork=1` — but `DADiskGetBSDName` returns nothing, because there is no device to
name. `DiskArbitrationTopologyProvider` guards on a non-empty BSD name and therefore always throws for
a share, so nothing Disk Arbitration knows about a network mount can ever reach a `VolumeTopologyNode`.
The node used to carry an `isNetwork` field for this; it was unreachable and has been removed rather
than left looking authoritative.

**`f_mntfromname` is the only fact that names the server.** It is public, needs no privilege, and is
read through `MountFacts` into `NetworkVolumeOrigin` (host, export path, filesystem type).
`f_fsid` distinguishes mounts and says nothing about shared origin — the three NFS mounts above have
three different ones — so it is not used.

## Identity, and the line it does not cross

`NetworkVolumeOrigin` is deliberately not a `physicalStoreIdentifier`. The existing rule that a
fallback-resolved identity may not claim two paths share a physical device is unchanged; this is a
different claim, about a machine rather than a disk.

`VolumeIdentity.relation(to:)` reads it as follows.

- **Same host, same export → `.sameVolume`.** One export mounted twice is one directory tree under
  two names. Nothing else notices this: the two mount points really are different folders on this
  Mac, so the destination-overlap check passes them.
- **Same host, different export → `.sameServer`.** One machine serves both. Not one volume, and not
  two independent copies either.
- **Different host → `.indeterminate`, never `.distinct`.** This compares the strings the mounts were
  given, and one server answers to several names. A shared host proves dependence; a differing host
  proves nothing.

Recovery and history treat `.sameServer` as a mismatch: a different export on the server a transfer
used is a different tree, so what stands there now is not the copy that was recorded.

## Same server warns, and never blocks

`same-server` is a warning. The case that settles it is a NAS with two pools:

```
mercury.local:/mnt/tank/files-local     avail 5190 GB
mercury.local:/mnt/tank/files-photos    avail 5190 GB
mercury.local:/mnt/tank001/files-fast   avail  843 GB
```

`files-local` + `files-photos` is one pool wearing two names. `files-photos` + `files-fast` is very
likely two independent disk sets, and is exactly what a user with a scratch pool and a bulk pool
would pick. A block would refuse the second pairing, so the severity has to fit the weaker of the two
facts CardVault can actually establish.

What varies instead is the wording, which reports the observations rather than asserting a conclusion:

- always: both destinations are on *host*.
- when the export paths share a parent (`/mnt/tank`): they are exported from the same path.
- when the two mounts report identical free space: they report the same free space.
- when both hold: "One pool exported twice looks exactly like that, and CardVault cannot see the
  server's disks to tell it apart from two separate pools."

Both signals are corroboration only. `/mnt/<pool>/<dataset>` is a naming convention the server chose
and the client cannot verify, and matching free bytes is collision-prone in principle. Root is
excluded from the prefix comparison, because every share named at the top level shares it — which is
why an SMB share and an NFS export on one host can only ever match on capacity.

## A network Primary is a warning, not a block

The rule that a Primary must be local was keyed on the destination's position in the list, so it also
fired for a single network destination with no local copy anywhere — the NAS-only archive, which is
the configuration a user with no spare local disk actually wants. It has been replaced by two
warnings keyed on the mount:

- `network-destination`, once per share: keep it mounted until copying and verification finish.
- `network-only`, once for the transfer, when no destination is local: every copy is verified, and
  none of them is on a disk attached to this Mac.

The claim CardVault makes is that a copy was verified, and verification over a share is real. Every
copy is closed and reopened before it is read back, and both NFS and SMB answer an `open` by
revalidating with the server. Measured on NFS: the first read after a close runs at wire rate
(46–52 MB/s) while a second read of the same open file comes from the client cache at over 1.2 GB/s.

That measurement also rules out one tempting mechanism. `fcntl(F_NOCACHE)` is **not** a cache bypass
on NFS — a read with it set was served from cache at 1232 MB/s — so nothing here may reach for it to
force a server round-trip.

**Repeated verification needs no special handling.** The concern is a second read of a file inside the
cache's lifetime, which would confirm nothing about the bytes on the server: re-verification of an
already-verified file, or a resume pass that re-reads destination files to decide what to keep.
`LocalFileSystem.checksum` opens the file afresh on every call and holds no digest between them, so
every read — first or hundredth — begins with the `open` that forces revalidation. The invariant to
protect is that opening fresh, not any flag, is what reaches the server; it is asserted by
`checksumRereadsTheShare` in the opt-in suite below.

`verifiedNetworkOnly` is the user-visible half of this. A NAS-only run really is verified and the card
really is safe to eject, so the state carries the success tone — but it says where the copies went,
because a green checkmark cannot, and the absence of a local copy is not discovered until the share is
not mounted.

## `._` sidecars on NFS

Every file and folder created on an NFSv3 share gets an AppleDouble `._<name>` companion beside it:
each copied original, the incomplete folder, `transfer-manifest.json`, `.previous`, and the
manifest's temporary files. CardVault cannot prevent this.

Measured on macOS 26 against the NFSv3 export above:

- **The attribute is `com.apple.provenance`.** macOS stamps it on every file a process creates — 11
  bytes recording which app wrote it — and NFSv3 has no extended attributes, so the client keeps it
  in a `._` file. CardVault sets no extended attributes of its own. On a share, `xattr -l <file>`
  reads the sidecar and lists what it holds.
- **It is written at creation.** Setting modification and creation dates, which is all
  `Timestamps.swift` does, does not create a sidecar on a file that lacks one, and neither does
  appending to it.
- **It cannot be removed.** `removexattr` returns success and the attribute is still listed
  afterwards, on NFS and on local APFS alike. No entitlement opts an app out.
- **Deleting the `._` file does stick**, and later writes do not bring it back. A rename carries the
  sidecar with it, so finalization keeps every one; deleting a file deletes its sidecar.

CardVault does not delete them. The sidecar is macOS's record of what wrote the file, kept there on
purpose; the only destination file CardVault removes is one its manifest records as in progress; and
by the time a copy is verified the sidecar's create and write have already been paid, so deleting it
would add a round trip per file and save none.

CardVault itself never trips over them. `FileManager` listings and enumerators omit AppleDouble
files on a volume that stores them, so conflict classification and recovery never mistake a sidecar
for unrelated content.

Avoiding them is a property of the share, not of the app. Neither of these has been measured here:

- An SMB share whose server stores named streams (Samba's `vfs_fruit` with `streams_xattr`, common on
  NAS setups) keeps extended attributes on the server and writes no `._` files.
- NFSv4 mounted with `namedattr` stores them only if the server supports NFSv4 named attributes,
  which Linux `nfsd` does not.

Removing them from an archive afterwards, for example with `dot_clean -m`, is the user's call to
make on their own copy.

## What a verified copy on a share proves

Every copy is verified the same way wherever it lands: the source's SHA-256 is
recorded as the card is read, the destination copy is closed and flushed, its
size is checked, and its SHA-256 is recomputed by reading it back. On a local
destination `F_NOCACHE` makes that read-back reach the device, so the digest
describes what the disk holds ([progress-performance.md](progress-performance.md)).

On a share it did not until #108. Measured with `NetworkVerificationCacheProbe`
against an NFSv3 export, the client answered the read-back from its own page cache
for most files — all or nothing per file, and which files varied by a factor of
three between runs of the same probe. The bytes were still confirmed to match the
source; what was not confirmed is that they came back from the server, so a
corruption in transit that left the client's pages intact would have been reported
as a match.

`copyExclusive` now sets `F_NOCACHE` on a network destination too, so nothing is
left resident for the read-back to hit and every byte comes back from the server.
It costs about 9% on an NFS transfer and about 32% on an SMB
one ([progress-performance.md](progress-performance.md)). SMB is the more
expensive because it was the more thoroughly wrong: there the read-back came
entirely from memory for every file, so the old speed was the speed of not
verifying.

### Checking that the read-back reached the server

The hint is advisory and the kernel never says whether it took, so a share whose
client ignored it would have verified against memory again with nothing to show for
it (#111). Every network read-back is therefore checked, on the descriptor it is
about to read from, after the size check and immediately before the first byte:

1. `mincore` over an untouched mapping of the copy. No resident page: the read
   reaches the server, recorded as `server`.
2. Otherwise `msync(MS_INVALIDATE)`, then measure again. Nothing left: recorded as
   `serverAfterEviction`.
3. Pages still resident: the read-back goes ahead, and a matching digest is
   recorded as `verified` with `clientMemory`.

Residency is trustworthy here because #109 checked it against the server's own
count: on NFS it matched `nfsstat -c`'s READ RPCs file for file in every run, and
on SMB it matched the read rate. Eviction forced every byte from the server on
both, which the coordinator now confirms end to end. With the hint withheld on
purpose, so eviction has to do the work, 12 files of 6 MiB per share:

| share | hint on | hint withheld |
| --- | --- | --- |
| NFS `files-local` | 12 `server` | 1 `server`, 11 `serverAfterEviction` |
| NFS `files-fast` | 12 `server` | 2 `server`, 10 `serverAfterEviction` |
| NFS `files-photos` | 12 `server` | 12 `serverAfterEviction` |
| SMB `photos-fast` | 12 `server` | 12 `serverAfterEviction` |

No file verified against memory in either column. The check is not free on a
share: `mincore` itself is local, but mapping a file costs about 3.5 ms on NFS and
SMB alike. It runs on the descriptor the read-back already holds, because a second
`open` would cost another 3 ms on NFS. At the rates above, a 6 MiB file takes
350–450 ms to copy and verify, so the check adds about 1%. Eviction re-reads
nothing. It only drops pages, and the read that follows is the one verification
was going to do anyway.

A `clientMemory` copy is still finalised. Its digest matched what the client
returned, and turning that into a failure would leave every transfer to such a
mount unfinishable. What it does not have is the claim above. The manifest records
it per file, the run gets one `warnings` line per destination, and the finished
screen says *Copies match, but not all were read back from the server* rather than
*fully verified*. `unmeasured` means residency could not be read at all. It qualifies
nothing and is recorded so the gap shows up in the manifest.

A limit remains even now that the read reaches the server. The server
has its own cache, and a ZFS export will answer a read of a file it just wrote
out of ARC. So a network read-back can confirm what the server *returns* for that
file, never what its disks hold. The `fsync` at the end of each copy is what makes
the server commit the bytes to its own storage; it is the strongest durability
statement available from this side of the wire, and it is the step that costs the
most per file on a slow pool.

What a verified copy on a share therefore means: the bytes left this machine
matching the card's digest, the server acknowledged a COMMIT of them, and the
digest the server returned for them afterwards matched. That is weaker than the same sentence about a
local disk, and it is the reason CardVault's promise is still only that a card is
safe to *eject*.

## Speed

CardVault does not change mounts. These are settings the user controls, and the first things to
check when a network backup runs well below the share's sequential rate.

**Mount block size.** macOS mounted the export above with `vers=3,rsize=32768,wsize=32768,readahead=16`,
which `nfsstat -m` reports. Every 32 KiB of copy or read-back is then a round trip to the server, so
larger blocks looked like the obvious first change on Wi-Fi. Measured, they are not worth making for
CardVault's transfer shape, and the reason is the overlap rather than the network.

The same export was mounted a second time, beside the default mount, asking for 1 MiB:

```sh
mount_nfs -o vers=3,tcp,noresvport,rsize=1048576,wsize=1048576,readahead=64 server:/export ~/mnt/share-1m
```

`nfsstat -m` showed the mount got `rsize=131072,wsize=131072,readahead=64`: 128 KiB, not 1 MiB.
Something capped the request, and `nfsstat` shows only the result, not which side imposed the limit.
Both mounts reach the same export, so both arms write to the same server directory on the same
pool and the mount is the only difference.

Measured 2026-12-02 on an M3 Pro over Wi-Fi 6E (about 4 ms round trip) to a ZFS export on the NAS's
fast pool, Debug build, Time Machine idle:

| | 32 KiB (default) | 128 KiB |
| --- | --- | --- |
| Raw write, 1 GiB uncached, two passes | 88, 101 MB/s | 89, 107 MB/s |
| Raw read, 1 GiB uncached, two passes | 62, 62 MB/s | 65, 66 MB/s |
| `measureNetworkBackup`, overlapped (ships), six rounds | median 18.9 s (18.6–41.4) | median 25.1 s (19.9–38.9) |
| `measureNetworkBackup`, verify after copy, six rounds | median 26.4 s (25.7–51.8) | median 25.7 s (22.4–42.8) |
| Real card into the share alone, overlapped, 0.9 GB | 30.1 MB/s | 30.8 MB/s |
| Real card, verify after copy: copy phase, verify phase | 26.4 s, 20.0 s | 26.5 s, 10.9 s |

Raw rates come from a C probe that writes 1 GiB in 1 MiB `write`s with `F_NOCACHE`, then `fsync`s and
closes, then reopens and reads it back with `F_NOCACHE`, the same as the copy path. The benchmark
rounds alternated mounts, one mount per process, with the order swapped every round. Within a round,
the overlapped shape was slower at 128 KiB in five of six rounds, and verify-after-copy was faster in
five of six. The real-card rows are one slice each, from parts of the card no earlier run had read,
so they agree with the synthetic rows without adding much weight of their own.

Larger blocks speed up a read-back that runs alone: the verify phase of a verify-after-copy run
halves. But CardVault reads each copy back while the next file writes, so the read-back is already
hidden behind the copy. What is left is the copy, and the copy did not get faster: the raw write
rate and the real card's copy phase are the same at either size. With reads and writes interleaved
on one mount, 128 KiB was no faster than the default and usually a little slower. What caused that
slowdown was not isolated.

So the default mount stays. On a server and link where `measureNetworkBackup` does show a gain,
setting `nfs.client.mount.options` in `/etc/nfs.conf` (see `nfs.conf(5)`) applies the options to
every NFS mount, including Connect to Server.

The larger blocks also leave the per-file commit where it was. #116 measured committing each copy
while the next file writes and did not ship it: it recovered 7–16 percent on synthetic NFS runs, but
nothing measurable with a real card, where the card and the share's write rate already set the pace
([progress-performance.md](progress-performance.md), "Committing each copy while the next file
writes").

To reproduce, mount the export a second time as above. Then run the benchmark against a folder on
each mount in turn, alternating which mount goes first:

```sh
swift build --build-tests --disable-sandbox -Xswiftc -DCARDVAULT_BENCHMARK
CARDVAULT_BENCH_NETWORK_DESTINATION=/Volumes/share/cardvault-bench swift test --skip-build --disable-sandbox --filter ProgressBenchmark/measureNetworkBackup
CARDVAULT_BENCH_NETWORK_DESTINATION=~/mnt/share-1m/cardvault-bench swift test --skip-build --disable-sandbox --filter ProgressBenchmark/measureNetworkBackup
```

**Wired versus Wi-Fi.** The measurements in `progress-performance.md` were taken over Wi-Fi 6E with a
3.8 ms round trip. A wired link shortens every one of those round trips, and the per-file work that
remains after batching — flush, dates, read-back — is made of them.

**Other traffic to the same NAS.** While diagnosing a slow NFS backup, a Time Machine backup over SMB
to the same NAS was uploading about 27 MB/s over the same Wi-Fi link. It competes for the link and
for the server's disks. Let it finish or skip it before a large transfer; `tmutil status` shows
whether one is running.

**Measuring a share.** `ProgressBenchmark/measureNetworkBackup` copies 64 raw-sized files to a local
primary and a folder on the share, verifies both, and prints the elapsed time and payload rate. Run
it before and after a change to the mount or the network:

```sh
CARDVAULT_BENCH_NETWORK_DESTINATION=/Volumes/share/scratch swift test --disable-sandbox -Xswiftc -DCARDVAULT_BENCHMARK --filter ProgressBenchmark/measureNetworkBackup
```

## Testing

Pure-function coverage is in `CardVaultTests/VolumeTopologyTests.swift` (`NetworkVolumeOriginTests`,
`NetworkPreflightTests`) and `CardVaultTests/CoreTests.swift`. None of it needs a mount.

`NetworkVolumeManualTests` is opt-in and runs against a real share:

```sh
CARDVAULT_NETWORK_VOLUME=/Volumes/files-photos \
CARDVAULT_NETWORK_VOLUME_2=/Volumes/files-local \
swift test --disable-sandbox --filter NetworkVolumeManualTests
```

`NetworkReadBackTests` covers each read-back outcome against a scripted page cache, with no mount
needed. `NetworkVerificationCacheProbe/coordinatorRecordsReadBack` runs real transfers to a share,
with the write hint on and with it withheld:

```sh
CARDVAULT_CACHE_PROBE_NETWORK_DEST=/Volumes/photos-fast \
swift test --disable-sandbox --filter NetworkVerificationCacheProbe/coordinatorRecordsReadBack
```

`CARDVAULT_NETWORK_VOLUME_2` should be another share on the *same server*; without it, the
independence test skips. The suite creates and removes one directory per test inside the share and
writes nothing else. It has been run against both an NFS export and an SMB share, including a
complete NAS-only transfer through the shipping coordinator.

## Not covered

Two things #41 raised are deliberately still open, because neither is what a network Primary was
blocked on.

**A stalled hard mount.** macOS mounts NFS `hard` by default, so a read, write, or `stat` against a
share whose server has gone away blocks in the kernel indefinitely rather than failing the way a
yanked USB drive does. `Task.checkCancellation()` is checked *between* chunks, so a thread parked
inside one `read` cannot see a Stop until the mount unwedges. Interrupting that call is still out of
reach; what CardVault now does is say so. Every blocking call against a destination — one open, one
chunk, one flush, one manifest save — is recorded in `FileActivity` while it runs, and a network
destination with a call outstanding for longer than `TransferTuning.stallThreshold` (15 s) is
reported as not responding (`destinationNotResponding`, "<share> is not responding"). It is reported
per destination: a destination waiting its turn behind a stalled one has no call of its own
outstanding, so a stalled backup never relabels a working primary. Stop says it lands once the share
responds or is unmounted. The file in flight is already recorded as `copying`, so it is retried on
resume and never taken as copied. When the share answers, the headline goes back to the phase the
transfer is in. Local destinations are not watched. The existence checks behind Reveal Manifest,
volume identity, preflight, and the scan for mounted volumes all run through `MountIO`, on a queue of
their own rather than the cooperative pool, so a stalled mount cannot turn into a beachball or starve
other tasks. A selection whose volume has not answered shows as being checked, no plan is made from
it, and after half a second the headline says the chosen volumes are being checked (`checkingVolumes`).

**Bookmarks across unmount and remount.** Whether an app-scoped security bookmark to a share resolves
after the share is unmounted and remounted, and after a reboot, is untested — as is whether resolving
one *blocks* when the share is absent. `SecurityScopedBookmarkStore.resolve` renews stale bookmarks
already, and relaunch recovery can now confirm a remounted share by its origin rather than shrugging,
but the resolution behaviour itself needs the manual procedure below.

What the code already does for an unmounted share: a transfer found through another destination (a
local Primary, say) lists the share as "share not mounted" and says to mount its export from its
server with Connect to Server, rather than to "reconnect" it. While the recovery sheet is open, a
mount rescans, so the transfer becomes resumable without a relaunch. What it cannot do is offer a
transfer whose *every* destination is an unmounted share: discovery starts from the destination
roots that bookmarks resolve to, so if none resolves, there is no staging folder to find and nothing
is listed. Whether that happens depends on what bookmark resolution does with an absent share, which
is what step R3 measures.

### Procedure: bookmarks to a share across remount and reboot (#125)

Run it on NFS and on SMB. For each, first with the share as **Backup** behind a local Primary, then
with the share as **Primary** and no Backup. Use a card or folder of at least 2 GB so a transfer can
be quit mid-copy.

| Step | Action | Record |
| --- | --- | --- |
| R1 | Start a transfer, and quit CardVault (⌘Q) while the copy is under way. Relaunch with the share still mounted. | Does recovery list it? Resume to the end and check it verifies. |
| R2 | Interrupt again. Quit, unmount the share in the Finder, remount it from Go > Connect to Server, and relaunch. | Does the bookmark resolve? Is it marked stale (the row says "connected at a new location")? Does resume work? |
| R3 | Interrupt again. Quit, unmount the share, and relaunch **without** remounting it. | Does relaunch hang, prompt, or remount the share by itself? What does the recovery sheet show for the share? With the share as the only destination, is the transfer listed at all? Then mount it with the sheet open: does the list update and resume work? |
| R4 | Interrupt again. Reboot the Mac. Relaunch before mounting the share. | Same questions as R3. |
| R5 | Repeat R4, but mount the share before relaunching. | Does the bookmark resolve, and does resume work? |

Record each cell as observed, plus macOS version, server OS, protocol version (`mount` output) and
whether the share was mounted through Finder or the command line. Any step where resume fails gets
its own issue. Once the table is filled in, it replaces the "Bookmarks across unmount and remount"
paragraph above.

| Step | NFS, Backup | NFS, Primary only | SMB, Backup | SMB, Primary only |
| --- | --- | --- | --- | --- |
| R1 | | | | |
| R2 | | | | |
| R3 | | | | |
| R4 | | | | |
| R5 | | | | |
