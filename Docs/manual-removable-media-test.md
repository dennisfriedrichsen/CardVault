# Manual removable-media validation

The procedure for #8: run CardVault against real cards, drives and shares, and record what happened.
Everything the automated suites can pose with injected faults and temporary directories is covered
by `fault-injection-coverage.md`. This checklist covers the rest: real file systems, real devices
leaving, real sleep, and what the screen says while it happens.

Each run gets its own results file, copied from
[`removable-media-results/TEMPLATE.md`](removable-media-results/TEMPLATE.md) to
`removable-media-results/<date>-<machine>.md`. Every step below has an ID, and its row in the
template carries the same ID. A step that fails gets an issue, and the issue number goes in its row.

Use disposable cards. CardVault never writes to a source, but `Scripts/populate-test-card.sh`
does, and so does reformatting a card in the camera.

## What the run must show

These are #8's acceptance criteria, each with the steps that answer it:

| Criterion | Steps |
| --- | --- |
| Representative source and destination SHA-256 values are compared independently | B1–B8, D1 (`compare-trees.sh`) |
| Staging is never exposed as final before verification | B1, E1–E9 |
| Per-destination failures stay visible | C2, E2, E3 |
| Same-device backup warnings are confirmed | C3–C7 |
| Naming, atomicity and metadata behavior is documented per file system | B1–B8 |
| The UI never says safe to erase | F3, F4, and every finished screen in between |
| Results, hardware and OS versions, failures and follow-up issues are recorded | the results file |

## Known gaps going in

The run should record these, not be failed for them:

- **Disk images look independent.** Disk Arbitration reports each mounted disk image as its own
  external whole disk, so two images on the internal SSD produce no `same-device` warning. That's
  why the device rows (C) use real drives only. C7 records the behavior so it can become an issue.
- **A stalled NFS hard mount** blocks inside the kernel, and Stop can't interrupt it until the mount
  recovers (`network-destinations.md`, "Not covered"). E9 records what the screen shows.
- **SMB has seen less than NFS.** The `._` sidecar behavior and the `same-server` warning were
  measured on NFS. B8 and C5 settle them for SMB.
- **Network independence is a warning, never a block.** Two shares from one server get
  `same-server`, not `same-device`, because nothing on the client can see the disks behind them
  (#41).

## What you need

- **An exFAT SD card (SDXC, over 32 GB)** with real camera RAW, JPEG or HEIF, and video files.
- **A FAT32 SD card (SDHC, 32 GB or less)** with a few camera files. FAT32 is the format of every
  card this size, so it is the source in a large share of real ingests.
- **A card reader**, and the camera, for reformatting in A2.
- **Two external drives** you can reformat. One of them gets two partitions for C4.
- **A NAS with an NFS export and an SMB share**, and two exports from one server for C5. Two exports
  on separate pools of that server are better still, for C6.
- **The test volumes** from `Scripts/make-test-volumes.sh` (below), for the format rows.

## Setup

1. Build the app from this commit: `xcodebuild -project CardVault.xcodeproj -scheme CardVault
   -destination 'platform=macOS' build`, or Product › Run in Xcode.
2. Add the edge-case files to each card:

   ```sh
   Scripts/populate-test-card.sh /Volumes/EOS_DIGITAL --large
   Scripts/populate-test-card.sh /Volumes/FAT32CARD
   ```

   This adds a zero-byte file, decomposed-Unicode, CJK and emoji names, an XMP sidecar, a deeply
   nested folder outside `DCIM`, and a long name. `--large` adds a 4.3 GB video, which only an
   exFAT card can hold.
3. Make the format test volumes, and a case-sensitive source holding names no SD card can:

   ```sh
   Scripts/make-test-volumes.sh
   ```

   This mounts `CVT_APFS`, `CVT_HFS`, `CVT_EXFAT` and `CVT_FAT32` as destinations, and
   `CVT_CASESRC` with two source folders, `case-only` and `windows-names`.
   `Scripts/make-test-volumes.sh --detach` unmounts them afterwards.
4. Record the environment with every volume the run will use connected:

   ```sh
   Scripts/capture-test-environment.sh /Volumes/EOS_DIGITAL /Volumes/Drive1 /Volumes/Drive2 /Volumes/share
   ```

   Paste the output into the results file.

To check a finished transfer independently of CardVault's own verification, run this against the
finalised folder (the one holding `Originals/`):

```sh
Scripts/compare-trees.sh --preserve-card /Volumes/EOS_DIGITAL "/Volumes/Drive1/<transfer name>"
```

Leave out `--preserve-card` for a Media Only transfer, where files outside the media set are
expected to be missing. Each transfer's manifest is `.cardvault/transfer-manifest.json` inside the
same folder.

## A. Source

**A1. Detection.** Insert the exFAT card.
- Expect *Removable card detected*, and nothing read until the card is chosen.
- Choose it, scan, and confirm the counts match the card.
- Repeat by choosing the card's folder by hand instead.

**A2. Card identity.**
- Eject, then remount the card so it lands at `/Volumes/<NAME> 1`. Use a second volume with the same
  label, or remount while a stale mount point exists. CardVault should treat it as the same volume.
- Reformat the card in the camera, keeping the label. CardVault should treat it as a different
  volume: history must not offer the old transfer as this card's.

**A3. FAT32 source.** Run A1 and B1 with the FAT32 card.
- FAT32 stores modification times to 2 seconds, so the copy's dates come from 2-second source
  dates.
- Confirm every file's `timestamps.modificationDate` in the manifest is `applied`, not `failed`.

## B. Destination file systems

For each step: run a Preserve Card transfer from the exFAT card, then run `compare-trees.sh
--preserve-card`, then open the manifest. Record each step's result.

**B1. APFS, on a real drive.**
- While copying, the destination holds only `.<name>.cardvault-incomplete-<UUID>/`. It is hidden in
  Finder, and no folder with the transfer's name exists yet.
- Copy and verification show as separate phases.
- The named folder appears only after verification. Finalization is a same-volume rename.
- `compare-trees.sh` reports `mismatched=0 not_copied=0`.
- In the manifest, both dates are `applied` for every file.

**B2. HFS+** (`CVT_HFS`, or a real drive). Same checks as B1.

**B3. exFAT** (`CVT_EXFAT`, or a real drive). Same checks as B1. Record whether
`._` files appear beside the copies.

**B4. FAT32** (`CVT_FAT32`).
- Transfer the FAT32 card's own files. Every file verifies, and modification dates read back
  `applied`: FAT's 2-second granularity is within tolerance (`TimestampTolerance.fatGranularity`).
- Then choose the exFAT card populated with `--large`. Preflight blocks with `file-too-large`,
  naming `BIG_0001.MOV` and the FAT format, before anything is copied (#46).

**B5. Case-only names.** Choose `/Volumes/CVT_CASESRC/case-only` as the source, with `CVT_APFS`
(case-insensitive) as the destination.
- Preflight blocks with `case-collision`, naming `IMG_0001.JPG` and `img_0001.jpg`.
- Nothing is copied.

**B6. Names Windows will not open.** Choose `/Volumes/CVT_CASESRC/windows-names` as the source, with
`CVT_EXFAT` as the destination, then again with `CVT_FAT32`.
- Expect a `windows-name` warning, not a block (#45).
- The transfer proceeds, and `compare-trees.sh` matches every file byte for byte.
- With `CVT_APFS` as the destination there is no warning.

**B7. NFS share.**
- Preflight warns `network-destination`. With the share as the only destination it also warns
  `network-only`.
- The finished screen is *Transfer verified on network storage — Safe to eject*.
- In the manifest:
  - every file's `networkReadBack` is `server` or `serverAfterEviction`, never `clientMemory` (#111);
  - `timestamps.creationDate` is `unsupported`, with no warning, since NFS stores no birth time;
  - `modificationDate` is `applied`.
- Every copied file has a `._` sidecar beside it (`network-destinations.md`). `compare-trees.sh`
  ignores the sidecars.

**B8. SMB share.** Same checks as B7. Record whether `._` sidecars appear, and whether
`creationDate` is `applied` or `unsupported`. Neither has been measured on SMB.

## C. Destination topology

**C1. One destination.** Covered by B1.

**C2. Two independent physical drives,** as Primary and Backup.
- No independence warning.
- Both destinations verify, and each shows its own result.

**C3. Two folders on one drive.** Preflight warns `same-volume`.

**C4. Two partitions of one drive.** Preflight warns `same-device`.

**C5. Two exports from one NAS on the same pool,** once over NFS and once over SMB.
- Preflight warns `same-server`, naming the server. The transfer is not blocked.
- Record the exact wording.

**C6. Two exports from separate pools of one server.** Still `same-server`: CardVault can't see the
pools. Confirm the wording says only that one server answers for both, not that they share disks.

**C7. Two disk images on the internal SSD** (`CVT_APFS` and `CVT_HFS`). Record whether any
independence warning appears. The known gap above predicts none.

## D. Modes

**D1. Media Only,** from the exFAT card to a real drive.
- `CVTEST/` (outside `DCIM`) is not copied.
- `CVT_0001.XMP` is copied beside its RAW.
- The zero-byte `EMPTY001.JPG` is copied and verified.
- `compare-trees.sh` without `--preserve-card` reports only `CVTEST/` files as `NOT COPIED`.

## E. Interruptions

Run each step as its own transfer of the exFAT card to two real drives, unless the step says
otherwise. Before interrupting, note the inode of one already verified file
(`ls -i "<staging>/Originals/DCIM/…"`). After every step, check all of the following:

- The destination still holds the incomplete folder, and its manifest decodes.
- No folder with the transfer's name has appeared for a destination that did not verify.
- On relaunch, the recovery sheet offers the transfer with *Resume* and *Abandon…*.
- *Resume* continues from a file boundary, and the noted file keeps its inode: it is read back,
  not copied again.
- The resumed transfer verifies, and `compare-trees.sh` matches.

The steps:

- **E1. Pull the card** mid-copy.
- **E2. Pull the Primary** mid-copy. The Backup's result is reported separately.
- **E3. Pull the Backup** mid-copy. Expect *Primary verified — Backup incomplete*, never a plain
  success.
- **E4. Run out of space.** Make a small destination with `hdiutil create -size 1g -type SPARSE
  -fs APFS -volname CVT_SMALL ~/CardVaultTestVolumes/CVT_SMALL`.
  - Preflight blocks with `insufficient-space` while it knows there isn't room.
  - Then fill the destination after preflight but before copying (for example, copy a large file
    onto it from Finder after starting). Expect a clean failure naming the destination as full.
- **E5. Revoke access** mid-copy: `chmod a-w` the destination folder, then `chmod u+w` before
  resuming. Expect a permission failure that names the file.
- **E6. Sleep and wake** mid-copy (Apple menu › Sleep, wake after a minute). Expect the transfer to
  continue or stop cleanly, never to report verified files it did not read back.
- **E7. Quit between files** with ⌘Q during copying, then relaunch.
- **E8. Force-quit mid-file** (`kill -9 $(pgrep -x CardVault)`), then relaunch. The half-written
  file is recorded as in progress, and it's the only one removed and copied again.
- **E9. Lose the network share** mid-copy with a share as Backup: turn Wi-Fi off, or pull the NAS's
  cable. Record what the screen shows, whether Stop responds, and what happens when the network
  returns. This is the stalled hard mount from the known gaps above.

## F. Finishing

**F1. Show in Finder** after a verified transfer opens the finalised folder. With the destination
disconnected, the button is unavailable and says why.

**F2. SDelight handoff.**
- With SDelight not installed, *Open in SDelight* is unavailable and says it isn't installed.
- With it installed, it is offered only for a destination that is connected and fully verified.
  For a partially verified destination it states that reason instead.

**F3. Eject.**
- Eject only when the screen says *Safe to eject*.
- Afterwards the screen reads *Card ejected — ready for the next transfer*.
- Nowhere in this flow does any screen, alert or help text say the card is safe to erase. The
  phrase may appear only as a denial, as in VoiceOver's "Safe to eject does not mean safe to erase."

**F4. Busy card.** Open a Finder window or a Preview of a file on the card, then eject.
- The failure names the volume, says it is still mounted, and offers a recovery suggestion.
- Release the card, eject again, and expect it to succeed.

## G. Opt-in suites against the same hardware

Run these with the run's hardware attached, and record each as G1–G4, in order, in the same file:

```sh
CARDVAULT_DEVICE_VOLUME=/Volumes/EOS_DIGITAL swift test --disable-sandbox --filter DiskArbitrationManualTests
CARDVAULT_DEVICE_VOLUME=/Volumes/EOS_DIGITAL CARDVAULT_DEVICE_EJECT=1 swift test --disable-sandbox --filter DiskArbitrationManualTests
CARDVAULT_NETWORK_VOLUME=/Volumes/files-photos CARDVAULT_NETWORK_VOLUME_2=/Volumes/files-local swift test --disable-sandbox --filter NetworkVolumeManualTests
CARDVAULT_CACHE_PROBE_NETWORK_DEST=/Volumes/photos-fast swift test --disable-sandbox --filter NetworkVerificationCacheProbe/coordinatorRecordsReadBack
```

The second command really ejects the card. Run it last.
