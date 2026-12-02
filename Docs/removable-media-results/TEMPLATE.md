# Removable-media run: <date>, <machine>

Copy this file to `<date>-<machine>.md` and fill it in while running
[`manual-removable-media-test.md`](../manual-removable-media-test.md). Result is **pass**, **fail**,
**noted** (behavior recorded, as for the known gaps) or **skipped** (say why). A failure gets an
issue, and its number goes in the last column.

<!-- Paste the output of Scripts/capture-test-environment.sh here. -->

## Results

| Step | What | Result | Evidence (counts, `compare-trees.sh` summary, wording, manifest values) | Notes / issue |
| --- | --- | --- | --- | --- |
| A1 | Card detection and scan counts | | | |
| A2 | Card identity: remounted path, reformatted card | | | |
| A3 | FAT32 source, modification dates applied | | | |
| B1 | APFS destination | | | |
| B2 | HFS+ destination | | | |
| B3 | exFAT destination, `._` files | | | |
| B4 | FAT32 destination, `file-too-large` | | | |
| B5 | Case-only names, `case-collision` | | | |
| B6 | Windows names, `windows-name` warning | | | |
| B7 | NFS share | | | |
| B8 | SMB share, sidecars and creation dates | | | |
| C1 | One destination | | | |
| C2 | Two independent drives | | | |
| C3 | Two folders on one drive, `same-volume` | | | |
| C4 | Two partitions of one drive, `same-device` | | | |
| C5 | Two exports from one NAS, `same-server` (NFS and SMB) | | | |
| C6 | Two exports from separate pools of one server | | | |
| C7 | Two disk images on the internal SSD | | | |
| D1 | Media Only | | | |
| E1 | Pull the card | | | |
| E2 | Pull the Primary | | | |
| E3 | Pull the Backup | | | |
| E4 | Out of space, preflight and mid-copy | | | |
| E5 | Revoked access | | | |
| E6 | Sleep and wake | | | |
| E7 | Quit between files | | | |
| E8 | Force-quit mid-file | | | |
| E9 | Network share lost | | | |
| F1 | Show in Finder | | | |
| F2 | SDelight handoff | | | |
| F3 | Eject, never "safe to erase" | | | |
| F4 | Busy card eject | | | |
| G1 | `DiskArbitrationManualTests` | | | |
| G2 | `DiskArbitrationManualTests` with eject | | | |
| G3 | `NetworkVolumeManualTests` | | | |
| G4 | `NetworkVerificationCacheProbe/coordinatorRecordsReadBack` | | | |

## Follow-up issues

-
