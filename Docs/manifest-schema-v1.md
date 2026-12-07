# CardVault transfer manifest schema v1

The authoritative portable record is `.cardvault/transfer-manifest.json`. It is UTF-8 JSON,
pretty-printed with sorted keys. Dates use ISO 8601. Unknown keys may be ignored; a reader must
reject a `schemaVersion` newer than it supports rather than guessing.

Top-level fields record the schema and app versions, transfer UUID and name, dates, durable state,
mode, source identity, destinations, file records, warnings, and errors. Paths in file records are
relative. Mount paths and security-scoped bookmark bytes are deliberately excluded.

`applicationVersion` is the version and build of the app that created the transfer, such as
`"0.6.0 (5)"`; a resume leaves it unchanged. Manifests written through 0.5.0 say `"1.0"` whatever
the app was: that was a placeholder, not a version, so it identifies no build. `"unspecified"` means
whatever wrote the manifest did not give a version.

Each file records its source and destination relative paths, media classification, size, relevant
timestamps, source SHA-256, and an independent copy/verification result for every destination UUID.
A file is verified only when the SHA-256 calculated by rereading a closed destination file equals
the source SHA-256. The `verifiedAt` date is present only after required verification succeeds. The
reread has to be one the finishing run performed: a resumed transfer rereads every `copied` and every
`skipped` destination file it did not already read itself, so no destination is finalized on the
strength of a digest an earlier run recorded and this one never confirmed.

## Compatibility promise

Every manifest written to a drive is a document CardVault has to read for as long as the drive
exists. As of 1.0, v1 is frozen: a change to it may only add an optional field that an older
build can ignore, and every field already written keeps its name, type and meaning. Anything
else — removing or renaming a field, changing a value's meaning, or making an optional field
required — is schema v2, and a v2 build keeps reading v1.

`CardVaultTests/Fixtures/Manifests` holds the manifests each release actually wrote: 0.1 through
0.5.0, and the current shape, covering verified, partially successful, failed, interrupted,
cancelled, conflict-paused and abandoned transfers, Preserve Card and Media Only, and local and
network destinations. Each fixture is written by that release's own transfer coordinator, never by
hand. `ManifestFixtureTests` decodes every one and checks its state, mode, per-destination
outcomes and digests. It also checks that a manifest the current build saves back still carries
every key the original did, and that each additive field below appears in some fixtures and is
absent from others. Breaking the decoding of any shipped shape fails those tests.

Two shapes predate the rules above. Manifests through 0.5.0 record `applicationVersion` as `"1.0"`
(see above). 0.1 also offered a `customDestination` mode, removed in #53, which produced the same
tree and manifest as Preserve Card; such a manifest reads as `preserveCard`.

## Duplicate and conflict classification

A destination result may additionally carry a `conflict` value describing an existing file found at
the destination path: `verifiedByCurrentManifest`, `verifiedByCompatibleManifest`, `contentIdentical`,
`incompletePriorCopy`, `differentContent`, `unrelatedFile`, or `ambiguous`. The field is additive and
absent in manifests written before it existed, so `schemaVersion` remains 1.

A matching filename and byte count never justify a skip. `copyState` becomes `skipped` only after the
destination bytes were reread and hashed, and the resulting digest is stored in `destinationChecksum`
so the decision stays auditable against `sourceChecksum`. `copyState` becomes `conflicted` when
CardVault stopped rather than overwrite content it could not account for; a conflicted file is never
overwritten and never written under an invented filename, and the transfer holds at `needsAttention`
with one `warnings` entry per conflict until the user resolves it.

Only source checksums are compared across manifests, because they do not depend on which tree a copy
landed in. A record from another manifest is consulted only if that manifest's `schemaVersion` is one
this build supports, and it still has to agree with a fresh read of the bytes on disk.

## Source timestamps on destination copies

A destination result may additionally carry a `timestamps` value recording what became of the
source's dates on that copy: `creationDate` and `modificationDate`, each one of `pending`, `applied`,
`unrecorded`, `unsupported`, or `failed`, plus an `error` string when something was refused. The
field is additive and absent in manifests written before it existed, so `schemaVersion` remains 1.

The modification date is the one every other tool sorts by, and it can be written on every
destination format CardVault supports, including NFS. The creation date is best effort: whether the
destination stores one at all is measured once per destination, by writing a birth time to a probe
file and reading it back, so a mount that keeps no birth times records `unsupported` rather than
producing one notice per file. `unrecorded` means the source never carried that date.

Dates are metadata, not content, and are held to a weaker promise than the bytes. Applying them never
changes `verification`, never removes or rewrites a copy, and never fails a transfer: a file whose
SHA-256 matches the source is verified whether or not its dates could be written. A `failed` date is
summarised as one `warnings` entry per destination, counting the files affected. A read-back is
compared within the destination file system's own granularity, which is two seconds on FAT-family
volumes, so their expected truncation is not reported as a shortfall.

Timestamps are reapplied on resume for files an earlier run copied, because the manifest holds the
source dates regardless of which run wrote the file; without that, an interrupted transfer would
produce an archive where a file's date depended on which run copied it. Directory dates are out of
scope: they are not scanned, not recorded, and a destination directory carries its copy time.

Writing dates to a destination copy is not a source modification. The source is still never written
to, renamed, reorganised, or annotated.

## How a network read-back was served

A destination result on a network share may additionally carry `networkReadBack`. It records where
the read-back behind `destinationChecksum` was answered from:

| value | meaning |
| --- | --- |
| `server` | none of the copy was in this Mac's memory, so every byte came from the server |
| `serverAfterEviction` | some of it was; the cached pages were dropped and none remained before reading |
| `clientMemory` | pages were still resident after eviction, so part of the read-back came from memory |
| `unmeasured` | residency could not be measured; says nothing either way |

The field is absent for local destinations, for a file whose read-back produced no digest, and in
manifests written before it existed, so `schemaVersion` remains 1. It is replaced, never kept, each
time a copy is read back again.

`clientMemory` does not change `verification`. A matching digest is still `verified` and the
destination is still finalised, but the match only reaches what the client returned, not what the
server stored. Each destination with any such file gets one `warnings` entry counting them, and
`DestinationOutcome.readBackFromMemoryFiles` carries the same count to the UI
([network-destinations.md](network-destinations.md)).

## Relaunch recovery

An unfinished transfer is discovered by its staging directory, named
`.<transfer name>.cardvault-incomplete-<transfer UUID>`, which carries the transfer identity in the
name so a scan can recognise a CardVault artifact before reading anything. The manifest inside is the
only description of what happened; the UI state at the moment of the crash is not durable and is
never guessed at.

The manifest deliberately records no mount paths and no bookmark bytes, so recovery resolves the
source and each destination from security-scoped bookmarks stored per transfer, then confirms each
one against the recorded `VolumeIdentity`. Matching is by volume UUID, partition identifier, or — for
a share, which reports neither — the server and export the mount names: a card reinserted at a
different mount point still matches, a reformatted card reusing its old label does not, and a
different export on the server a transfer used is a mismatch rather than a shrug. A stale bookmark is
renewed rather than discarded, because a drive that moved is not a drive that was lost.

`networkOrigin` is additive and optional, so `schemaVersion` remains 1: a manifest written before it
existed decodes with the field absent, which is also what a local volume records.

`abandonedAt` is set when the user explicitly abandons a transfer. The manifest and every file it
describes stay on disk; the marker only stops recovery from offering the transfer again. It is
additive, so `schemaVersion` remains 1. Abandoning never removes a source file, a verified file, a
file awaiting a conflict decision, or anything CardVault did not write; only artifacts this manifest
recorded as `copying` or `failed` may be removed, and only when the user asks for that explicitly —
and only where the path it names resolves inside that transfer's own staging tree.

A manifest this build cannot decode, and one whose `schemaVersion` is newer than this build supports,
are both reported to the user and never restarted. So is one whose `schemaVersion` is below 1, and one
carrying a `relativeSourcePath` or `relativeDestinationPath` that is empty, absolute, holds a NUL, or
contains a `..` component. The manifest lives on removable media and is writable by anything with
access to the drive, while the paths in it are joined onto a destination root and then deleted from
and written to; a path that could leave the transfer's own tree makes the record untrustworthy as a
whole, so it is reported rather than acted on. Every site that turns one of those paths into a file
operation checks containment again, so the guarantee does not rest on decoding alone.

Updates are written to a sibling temporary file, which is then renamed over the current manifest, so
the manifest's name never goes missing. The preceding valid manifest is retained as
`transfer-manifest.json.previous` for recovery from a damaged update: a hard link to the replaced
file where the format supports one, and a copy where it does not (FAT-family). The rename never
writes into the replaced file, so the link keeps the previous update intact.

Every destination holds the same document, but not always the same revision of it. Each
destination's record is saved once per batch of files, because every save encodes the whole
document, which lists every file of the transfer: a local destination's batch is
`TransferTuning.localManifestBatchFiles` and `localManifestBatchBytes`, and a network destination's
is the smaller `networkManifestBatchFiles` and `networkManifestBatchBytes`, because each save there
is also a run of synchronous round trips to the server. Before a batch's first copy, the record
marks every file of the batch about to be copied as `copying`, so no byte reaches a destination
before its record names that file in progress. Only files still `pending`, at paths where nothing
exists yet, are marked ahead. The last batch's results reach the record with the phase's closing
save. A record that is behind therefore only
ever claims less than is true: a finished copy still marked `copying` is copied again, and an
unrecorded verification is read again. Recovery resumes from the destination whose record shows the
most progress, and `copying` counts for none.

## Incremental runs (decided for 1.1)

Adding new files from a card to a transfer folder that already exists (#99) is planned for 1.1. Its
on-disk shape is decided now (#126), before v1 is frozen at 1.0, so that 1.0 builds already do the
safe thing with a folder that 1.1 has added to.

**Decision: one manifest per run.** The folder's `.cardvault/transfer-manifest.json` stays the
record of the run that created it and is never rewritten by a later run. Each later run gets its
own folder inside the transfer folder, holding its own manifest and the staging for the files it
copies:

```
<transfer name>/
  Originals/…                                   every verified file, from every run
  .cardvault/transfer-manifest.json             the first run, as written by it
  .cardvault/runs/<run UUID>/run-manifest.json  one later run
  .cardvault/runs/<run UUID>/Originals/…        that run's staging, emptied as files move into place
```

`TransferLayout` holds these paths (`runsFolderRelativePath`, `runRoot(inTransfer:runID:)`,
`runManifestURL(inRun:)`), so the convention is spelled out in one place.

The rejected option was a single manifest gaining an ordered list of runs. Every save rewrites the
whole document, so each later run would rewrite every earlier run's verified records, and a damaged
update or a bug in a later run could take them with it. A 1.0 build that decoded such a manifest
would also drop the unknown `runs` key if it ever wrote the document back. One manifest per run
keeps each run's record auditable on its own, and no later run writes to an earlier run's record.

**What a run manifest holds.** A run manifest is a v1 document, decoded and validated like any
other. Its `transferID` is the run's own UUID, its `files` list only the files that run handled
(copied, or skipped after a reread), and paths stay relative to the transfer folder's own
`Originals`, so a run's paths read the same as the first run's. 1.1 adds one optional field,
`addsToTransfer`, naming the `transferID` of the folder's original manifest. That is an additive
v1 change, like `timestamps` or `networkOrigin`, so `schemaVersion` remains 1. A fixture of that
shape (`1.1-planned--incremental-run--run-manifest.json`, the one fixture not written by a
release) shows today's decoder reads it. A 1.1 reader shows a
folder as its original manifest followed by its run manifests in `createdAt` order. A run's
staging lives inside the transfer folder, so moving a verified file into `Originals` is a
same-volume rename, which never overwrites.

**What a 1.0 build does with a folder 1.1 has added to.** It never finds a run manifest:
duplicate lookup and history rebuild look only for `.cardvault/transfer-manifest.json` at a
transfer root, and recovery looks only for `.cardvault-incomplete-` folders at a destination root.
So it:

- shows the first run exactly as it was recorded, with that run's files and counts;
- never resumes, abandons, or cleans up a 1.1 run, including an interrupted one with files still
  staged, because those files live under `.cardvault/runs/`, not in a staging folder at the root;
- never rewrites the original manifest, which no build rewrites once its transfer is finished;
- still refuses a new transfer under the same name, as it does today.

It does not read the later runs, but it does say they exist. History detail counts the folders
under `.cardvault/runs/` that hold a `run-manifest.json`, on every reachable destination, and when
there are any it says that a newer version of CardVault added files to the folder in that many
runs, that only the original transfer is shown, and that nothing was changed. So a folder 1.1
added to never reads as a smaller transfer than it is. `IncrementalLayoutTests` pins all of the
above against the current code paths: a change that starts acting on anything under
`.cardvault/runs/`, or stops reporting it, fails a test.
